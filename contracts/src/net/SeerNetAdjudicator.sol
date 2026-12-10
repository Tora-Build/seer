// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";

/**
 * @title SeerNetAdjudicator
 * @notice SeerIMDAdjudicatorV4 with a network of staked agents in front of it.
 *         Profile "seer-net". The V4 IMD path is the same code, and it is the
 *         backup and the override.
 *
 *  A market on this adjudicator is a V4 market with no bell. Its creator may open
 *  the network path before the deadline (SeerNetVotes.openNet), with an optional
 *  bounty. A market that is not opened acts as V4.
 *
 *  The votes live in SeerNetVotes, which this contract creates (`votes`). Only
 *  `votes` can attest a network answer (attestNet), after its rounds:
 *   1. commitVote, 2. revealVote, 3. finalize (quorum 3, 2/3 supermajority),
 *   4. settle here after NET_VETO, 5. claim on `votes`.
 *
 *  IMD stays on top:
 *   - An IMD answer attested first blocks a network answer.
 *   - In the NET_VETO window anyone may commit an IMD request and relay its answer
 *     (V4 relayCommitted). It always replaces the network answer (rank 0).
 *   - A guardian veto of the network answer sends the market back to ACTIVE, and
 *     the IMD path goes on. A veto of an IMD answer is final, as in V4.
 *
 *  Not here yet (net-4): the bonded challenge and re-vote, the flagged IMD override
 *  with a safety period, slashing of an overturned majority, reputation writes.
 */
contract SeerNetAdjudicator is SeerIMDAdjudicatorV4 {
    /// @notice Veto window of a network answer. IMD may replace it in this window.
    uint64 public constant NET_VETO = 24 hours;

    /// @dev netAnswerOf state values.
    uint8 internal constant NET_LIVE = 1; // the network answer is the attested one
    uint8 internal constant NET_REPLACED = 2; // an IMD answer replaced it
    uint8 internal constant NET_VETOED = 3; // the guardian vetoed it

    struct NetAnswer {
        uint8 state; // 0 none, NET_LIVE, NET_REPLACED, NET_VETOED
        uint8 outcome; // market outcome of the network answer (0 NO, 1 YES, 2 INVALID)
        bool overturned; // the IMD answer that replaced it has another outcome
    }

    /// @notice The vote book, created here. A slasher of the registry.
    SeerNetVotes public immutable votes;
    /// @notice The shared stake registry.
    ISeerAgentRegistry public immutable registry;

    /// @notice The network answer of a market. One per market at most.
    mapping(address => NetAnswer) public netAnswerOf;

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_,
        ISeerAgentRegistry registry_
    )
        SeerIMDAdjudicatorV4(
            marketFactory_,
            vetoPeriod_,
            guardian_,
            resolutionRecipient_,
            attester_,
            maxValidity_
        )
    {
        require(address(registry_) != address(0), InvalidPolicy());
        registry = registry_;
        votes = new SeerNetVotes(registry_);
    }

    // ─── Identity ──────────────────────────────────────────────────

    function adjudicatorType() external pure override returns (string memory) {
        return "seer-net";
    }

    function version() external pure override returns (uint8) {
        return 1;
    }

    /// @notice The code hash holds every setting. `votes` is created here, so its
    ///         code is fixed by this contract's code too.
    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_NET_PROFILE_V1",
                block.chainid,
                address(this),
                address(this).codehash,
                address(votes),
                address(registry)
            )
        );
    }

    /// @dev No bell: the network path starts at the deadline.
    function _bellMode() internal pure override returns (uint8) {
        return BELL_OFF;
    }

    // ─── Network answer ────────────────────────────────────────────

    /// @notice `votes` attests the network answer: rank 0 and a NET_VETO window.
    ///         The market must be ACTIVE (no IMD answer yet), with no network answer
    ///         before, and the window must end SETTLE_MARGIN before the timeout.
    function attestNet(address market, uint8 outcome, bytes32 digest) external {
        require(msg.sender == address(votes), ISeerNet.NotNetVotes());
        MarketState storage st = _markets[market];
        require(st.phase == ACTIVE, InvalidPhase(ACTIVE, st.phase));
        NetAnswer storage a = netAnswerOf[market];
        require(a.state == 0 && outcome <= OUTCOME_INVALID, ISeerNet.WrongPhase());
        _requireAnswerable(market, NET_VETO);
        a.state = NET_LIVE;
        a.outcome = outcome;
        // Rank 0: any committed IMD answer can replace it in its window.
        answerRankOf[market] = 0;
        bellAnswerOf[market] = bytes32(0);
        _attest(market, outcome, digest, NET_VETO);
    }

    /// @notice Last time (exclusive) a network answer can be attested.
    function netLimit(address market) external view returns (uint256) {
        return _limit(market, NET_VETO);
    }

    // ─── V4 hooks ──────────────────────────────────────────────────

    /// @dev Also open in the veto window of the network answer: an IMD answer can
    ///      replace it with no bond.
    function _commitOpen(address market) internal view override returns (bool) {
        MarketState storage st = _markets[market];
        return super._commitOpen(market)
            || (netAnswerOf[market].state == NET_LIVE && st.phase == ATTESTED
                && block.timestamp < st.vetoEndsAt);
    }

    /// @dev A veto of the network answer sends the market back to ACTIVE.
    function _softVeto(address market) internal view override returns (bool) {
        return super._softVeto(market) || netAnswerOf[market].state == NET_LIVE;
    }

    /// @dev The network answer leaves: replaced by IMD (phase still ATTESTED) or
    ///      vetoed (_dispute moved the phase first).
    function _clearAnswer(address market) internal override {
        NetAnswer storage a = netAnswerOf[market];
        if (a.state == NET_LIVE) {
            a.state = _markets[market].phase == ATTESTED ? NET_REPLACED : NET_VETOED;
            emit ISeerNet.NetCleared(market, a.state);
        }
    }

    /// @dev The IMD answer that replaced the network answer: note if it differs.
    function _recordAnswer(address market, uint256 answer) internal override {
        NetAnswer storage a = netAnswerOf[market];
        if (a.state == NET_REPLACED) a.overturned = _outcomeOf(answer) != a.outcome;
    }

    // ─── Reads (net-3) ─────────────────────────────────────────────
    // More reads (ERC-8033 shape, getFinalAnswerIfMatches, payouts) are on `votes`.

    /// @notice The result is final: the market is settled. It never changes after.
    function isFinalized(address market) public view returns (bool) {
        return _markets[market].phase != 0 && ITruthMarket(market).isSettled();
    }

    /// @notice Reality.eth style result: YES 0x..01, NO 0x..00, INVALID 0xff..ff.
    ///         Reverts until final.
    function resultFor(address market) external view returns (bytes32) {
        require(isFinalized(market), ISeerNet.NotFinal());
        uint8 w = ITruthMarket(market).winningOutcome();
        if (w == 1) return bytes32(uint256(1));
        if (w == 0) return bytes32(0);
        return bytes32(type(uint256).max);
    }
}
