// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetVotes, INetAdjudicator} from "src/net/SeerNetVotes.sol";

/**
 * @title SeerNetLens
 * @notice Read-only views of one SeerNetVotes for other apps: UMA CTF adapter,
 *         Reality.eth and ERC-8033 shapes. It holds no state and no money. It is a
 *         separate contract so that SeerNetVotes stays under 24,576 bytes.
 */
contract SeerNetLens {
    SeerNetVotes public immutable votes;
    INetAdjudicator public immutable adjudicator;

    constructor(SeerNetVotes votes_) {
        votes = votes_;
        adjudicator = votes_.adjudicator();
    }

    /// @notice The NetState, with the adjudicator's view of the network answer
    ///         (REPLACED or VETOED once it left the market).
    function netState(address market) public view returns (uint8 s) {
        s = votes.netMarket(market).state;
        if (s == uint8(ISeerNet.NetState.ATTESTED)) {
            (uint8 a,,) = adjudicator.netAnswerOf(market);
            if (a == 2) s = uint8(ISeerNet.NetState.REPLACED);
            else if (a == 3) s = uint8(ISeerNet.NetState.VETOED);
        }
    }

    /// @notice UMA adapter style: the market can be settled now.
    function ready(address market) external view returns (bool) {
        return adjudicator.canSettle(market);
    }

    /// @notice The result is final (it never changes after).
    function isFinalized(address market) external view returns (bool) {
        return adjudicator.isFinalized(market);
    }

    /// @notice Reality.eth style result (YES 0x..01, NO 0x..00, INVALID 0xff..ff).
    ///         Reverts until final. A TOO_EARLY reopen keeps the same market, so
    ///         this is also the result of the last round.
    function resultFor(address market) public view returns (bytes32) {
        return adjudicator.resultFor(market);
    }

    /// @notice CTF payout vector [YES, NO]: YES [1,0], NO [0,1], INVALID [1,1].
    ///         Reverts until final.
    function getExpectedPayouts(address market)
        external
        view
        returns (uint256[] memory p)
    {
        bytes32 r = resultFor(market);
        p = new uint256[](2);
        p[0] = r == bytes32(0) ? 0 : 1;
        p[1] = r == bytes32(uint256(1)) ? 0 : 1;
    }

    /// @notice The question data of a market's network path.
    function getQuestion(address market)
        external
        view
        returns (
            bytes32 questionHash,
            bytes32 resolutionSpecHash,
            bytes32 clarificationsRoot,
            uint64 resolveAfter,
            address creator,
            uint96 bounty
        )
    {
        ISeerNet.NetMarket memory n = votes.netMarket(market);
        return (
            n.questionHash,
            n.resolutionSpecHash,
            n.clarificationsRoot,
            n.resolveAfter,
            n.creator,
            n.bounty
        );
    }

    /// @notice Agents whose latest reveal is the final outcome. 0 if the
    ///         adjudicator did not settle the market (not final, or a timeout).
    function agreeing(address market) public view returns (uint256) {
        IAdjudicator.MarketState memory st = adjudicator.getMarketState(market);
        if (st.phase != 4) return 0;
        uint8 o = st.outcome; // market 1 YES, 0 NO, 2 INVALID -> Outcome 1, 2, 3
        return votes.netMarket(market).last[o == 1 ? 1 : o == 0 ? 2 : 3];
    }

    /// @notice Reality.eth getFinalAnswerIfMatches shape. Reverts unless final, the
    ///         question matches, and at least minQuorum agents (with at least
    ///         minStakeLocked locked in all) revealed the final outcome.
    function getFinalAnswerIfMatches(
        address market,
        bytes32 questionHash,
        uint256 minQuorum,
        uint256 minStakeLocked
    ) external view returns (bytes32 result) {
        result = resultFor(market);
        if (ITruthMarket(market).questionHash() != questionHash) {
            revert ISeerNet.QuestionMismatch();
        }
        uint256 agree = agreeing(market);
        if (agree < minQuorum || agree * votes.LOCK() < minStakeLocked) {
            revert ISeerNet.TooFewVotes();
        }
    }

    /// @notice ERC-8033 style summary (the shape only; no claim of compliance).
    function getResolution(address market)
        external
        view
        returns (
            bool finalized,
            bytes32 result,
            uint8 state,
            uint8 round,
            uint8 netOutcome,
            uint16 revealed,
            uint16[5] memory tally
        )
    {
        finalized = adjudicator.isFinalized(market);
        if (finalized) result = adjudicator.resultFor(market);
        ISeerNet.NetMarket memory n = votes.netMarket(market);
        return
            (
                finalized,
                result,
                netState(market),
                n.round,
                n.netOutcome,
                n.revealed,
                n.tally
            );
    }

    /// @notice ERC-8033 style: every agent that voted, with its last commit.
    function getCommits(address market)
        external
        view
        returns (address[] memory agents, bytes32[] memory hashes, uint8[] memory rounds)
    {
        agents = votes.votersOf(market);
        hashes = new bytes32[](agents.length);
        rounds = new uint8[](agents.length);
        for (uint256 i; i < agents.length; ++i) {
            ISeerNet.Vote memory v = votes.voteOf(market, agents[i]);
            hashes[i] = v.commitHash;
            rounds[i] = v.round;
        }
    }

    /// @notice ERC-8033 style: the reveals of the current round (flag 4 = revealed).
    function getReveals(address market)
        external
        view
        returns (address[] memory agents, uint8[] memory outcomes)
    {
        address[] memory all = votes.votersOf(market);
        uint8 round = votes.netMarket(market).round;
        uint256 k;
        agents = new address[](all.length);
        outcomes = new uint8[](all.length);
        for (uint256 i; i < all.length; ++i) {
            ISeerNet.Vote memory v = votes.voteOf(market, all[i]);
            if (v.flags & 4 != 0 && v.round == round) {
                agents[k] = all[i];
                outcomes[k++] = v.outcome;
            }
        }
        assembly ("memory-safe") {
            mstore(agents, k)
            mstore(outcomes, k)
        }
    }
}
