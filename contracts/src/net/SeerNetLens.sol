// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetVotes, INetAdjudicator} from "src/net/SeerNetVotes.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";

/**
 * @title SeerNetLens
 * @notice Read-only views of one SeerNetVotes for other apps: UMA CTF adapter,
 *         Reality.eth and ERC-8033 shapes, and the panel draws. It holds no state
 *         and no money. It is a separate contract so that SeerNetVotes stays under
 *         24,576 bytes. Counts are seats.
 */
contract SeerNetLens {
    SeerNetVotes public immutable votes;
    INetAdjudicator public immutable adjudicator;
    SeerNetPanel public immutable panel;
    SeerNetPayouts public immutable payouts;

    /// @notice ERC-8033 style summary of a market, and its current round.
    struct Resolution {
        bool finalized;
        bytes32 result;
        uint8 state;
        uint8 round;
        uint8 netOutcome;
        uint16 revealed; // revealed seats in the current round
        uint16[5] tally; // seats per Outcome in the current round
        uint8 k;
        uint8 filled;
        uint8 agentsDrawn;
        uint8 revealers;
        uint64 drawAt;
        uint64 drawnAt;
    }

    /// @dev The panel and the payouts come from `votes`, so they always match.
    constructor(SeerNetVotes votes_) {
        votes = votes_;
        adjudicator = votes_.adjudicator();
        panel = SeerNetPanel(address(votes_.panel()));
        payouts = SeerNetPayouts(address(votes_.payouts()));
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
            payouts.moneyOf(market).bounty
        );
    }

    /// @notice Seats that won: each owner whose result is a win (its latest reveal
    ///         is the final outcome, and it is not an attested-majority owner that
    ///         the final outcome reversed), with the seats of that vote. It does
    ///         not depend on the claims. 0 if the adjudicator did not settle the
    ///         market (not final, or a timeout), or a round is still open.
    function agreeing(address market) public view returns (uint256 seats) {
        (seats,) = _agreeing(market);
    }

    /// @notice Distinct owners that won (see agreeing). One owner can hold many
    ///         seats, so read this to know how many agents agree.
    function agreeingOwners(address market) external view returns (uint256 owners) {
        (, owners) = _agreeing(market);
    }

    function _agreeing(address market)
        internal
        view
        returns (uint256 seats, uint256 owners)
    {
        if (adjudicator.getMarketState(market).phase != 4) return (0, 0);
        address[] memory vs = votes.votersOf(market);
        uint8 win = 1; // SeerNetVotes C_WIN
        for (uint256 i; i < vs.length; ++i) {
            try votes.resultOf(market, vs[i]) returns (uint8, uint8 r) {
                if (r == win) {
                    seats += votes.voteOf(market, vs[i]).seats;
                    ++owners;
                }
            } catch {
                return (0, 0);
            }
        }
    }

    /// @notice Reality.eth getFinalAnswerIfMatches shape. Reverts unless final, the
    ///         question matches, and at least minQuorum winning SEATS (with at
    ///         least minStakeLocked locked in all: seats * LOCK) revealed the final
    ///         outcome. minQuorum counts seats, not agents: one owner can hold
    ///         several seats. Read agreeingOwners for the number of agents.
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

    /// @notice ERC-8033 style summary (the shape only; no claim of compliance),
    ///         with the panel of the current round.
    function getResolution(address market) external view returns (Resolution memory r) {
        r.finalized = adjudicator.isFinalized(market);
        if (r.finalized) r.result = adjudicator.resultFor(market);
        ISeerNet.NetMarket memory n = votes.netMarket(market);
        r.state = netState(market);
        r.round = n.round;
        r.netOutcome = n.netOutcome;
        r.revealed = n.revealed;
        r.tally = n.tally;
        r.k = n.k;
        r.filled = n.filled;
        r.agentsDrawn = n.agentsDrawn;
        r.revealers = n.revealers;
        r.drawAt = n.drawAt;
        r.drawnAt = n.drawnAt;
    }

    /// @notice The panel of one round: members, their seats and the draw record.
    function panelOf(address market, uint8 round)
        external
        view
        returns (
            address[] memory members,
            uint8[] memory seats,
            ISeerNetPanel.DrawRec memory d
        )
    {
        return panel.panelOf(address(votes), market, round);
    }

    /// @notice The draw of the current round: its slot, beacon round and time, the
    ///         end of the draw window, whether it is drawn, and whether the
    ///         registry is frozen now.
    function drawStatus(address market)
        external
        view
        returns (
            uint64 slot,
            uint64 beaconRound,
            uint256 beaconTime,
            uint256 windowEnds,
            bool drawn,
            bool frozenNow
        )
    {
        ISeerNet.NetMarket memory n = votes.netMarket(market);
        slot = n.drawAt;
        if (slot != 0) {
            beaconRound = panel.beaconRoundOf(slot);
            beaconTime = panel.beaconTime(beaconRound);
            windowEnds = uint256(slot) + panel.DRAW_WINDOW();
        }
        drawn = n.drawnAt != 0;
        frozenNow = panel.frozen();
    }

    /// @notice ERC-8033 style: every owner drawn, with its last commit and the
    ///         seats of that commit.
    function getCommits(address market)
        external
        view
        returns (
            address[] memory agents,
            bytes32[] memory hashes,
            uint8[] memory rounds,
            uint8[] memory seats
        )
    {
        agents = votes.votersOf(market);
        hashes = new bytes32[](agents.length);
        rounds = new uint8[](agents.length);
        seats = new uint8[](agents.length);
        for (uint256 i; i < agents.length; ++i) {
            ISeerNet.Vote memory v = votes.voteOf(market, agents[i]);
            hashes[i] = v.commitHash;
            rounds[i] = v.round;
            seats[i] = v.seats;
        }
    }

    /// @notice ERC-8033 style: the reveals of the current round (flag 4 = revealed),
    ///         with their seats.
    function getReveals(address market)
        external
        view
        returns (address[] memory agents, uint8[] memory outcomes, uint8[] memory seats)
    {
        address[] memory all = votes.votersOf(market);
        uint8 round = votes.netMarket(market).round;
        uint256 k;
        agents = new address[](all.length);
        outcomes = new uint8[](all.length);
        seats = new uint8[](all.length);
        for (uint256 i; i < all.length; ++i) {
            ISeerNet.Vote memory v = votes.voteOf(market, all[i]);
            if (v.flags & 4 != 0 && v.round == round) {
                agents[k] = all[i];
                seats[k] = v.seats;
                outcomes[k++] = v.outcome;
            }
        }
        assembly ("memory-safe") {
            mstore(agents, k)
            mstore(outcomes, k)
            mstore(seats, k)
        }
    }
}
