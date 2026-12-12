// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";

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
 *  The votes live in SeerNetVotes, which this contract creates (`votes`). The
 *  stake tree and the random panel are in SeerNetPanel, the money in
 *  SeerNetPayouts. Only `votes` can attest a network answer (attestNet), after
 *  its rounds:
 *   1. draw (a stake-weighted panel of 7 seats, drand beacon), 2. commitVote,
 *   3. revealVote, 4. finalize (5 of 7 seats revealed, 2/3 of revealed seats),
 *   5. settle here after NET_VETO, 6. claim on SeerNetPayouts.
 *
 *  IMD stays on top:
 *   - An IMD answer attested first blocks a network answer.
 *   - In the NET_VETO window anyone may commit an IMD request and relay its answer
 *     (V4 relayCommitted). It always replaces the network answer (rank 0).
 *   - A guardian veto of the network answer sends the market back to ACTIVE, and
 *     the IMD path goes on. A veto of an IMD answer is final, as in V4.
 *
 *  Challenge (net-4): in the NET_VETO window anyone may post a bond on `votes`
 *  (SeerNetVotes.challenge). `votes` then extends the veto window here
 *  (challengeNet) for one re-vote round plus one more NET_VETO window. A re-vote
 *  supermajority for another outcome replaces the network answer (reviseNet), with
 *  at least NET_VETO left for the new answer. In the whole extended window an IMD
 *  answer may still replace it: IMD is the last step.
 *
 *  IMD override: when an IMD answer replaces the network answer, OverrideFlagged
 *  is emitted. The market settles on it only after the IMD answer's veto window
 *  (vetoPeriod, at least SAFETY_PERIOD): this is the safety period, and the
 *  guardian may veto the IMD answer in it.
 */
contract SeerNetAdjudicator is SeerIMDAdjudicatorV4 {
    /// @notice Shortest IMD veto window (the safety period of an IMD override).
    uint64 public constant SAFETY_PERIOD = 1 hours;

    /// @notice Veto and challenge window of a network answer. In it, IMD may replace
    ///         the answer and anyone may challenge it. Use 2 hours or more on mainnet.
    uint64 public immutable NET_VETO;

    /// @dev netAnswerOf state values.
    uint8 internal constant NET_LIVE = 1; // the network answer is the attested one
    uint8 internal constant NET_REPLACED = 2; // an IMD answer replaced it
    uint8 internal constant NET_VETOED = 3; // the guardian vetoed it

    struct NetAnswer {
        uint8 state; // 0 none, NET_LIVE, NET_REPLACED, NET_VETOED
        uint8 outcome; // market outcome of the network answer (0 NO, 1 YES, 2 INVALID)
        bool overturned; // the IMD answer that replaced it has another outcome
    }

    /// @notice The vote book, created here.
    SeerNetVotes public immutable votes;
    /// @notice The shared stake registry.
    ISeerAgentRegistry public immutable registry;
    /// @notice The stake tree and the draw.
    ISeerNetPanel public immutable panel;
    /// @notice Tokens and registry locks (the registry slasher).
    ISeerNetPayouts public immutable payouts;

    /// @notice The network answer of a market. One per market at most.
    mapping(address => NetAnswer) public netAnswerOf;

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_,
        uint64 challengeWindow_,
        ISeerAgentRegistry registry_,
        ISeerNetPanel panel_,
        ISeerNetPayouts payouts_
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
        require(
            address(registry_) != address(0) && address(panel_) != address(0)
                && address(payouts_) != address(0) && challengeWindow_ != 0
                && vetoPeriod_ >= SAFETY_PERIOD,
            InvalidPolicy()
        );
        NET_VETO = challengeWindow_;
        registry = registry_;
        panel = panel_;
        payouts = payouts_;
        votes = new SeerNetVotes(registry_, panel_, payouts_);
    }

    // ─── Identity ──────────────────────────────────────────────────

    function adjudicatorType() external pure override returns (string memory) {
        return "seer-net";
    }

    function version() external pure override returns (uint8) {
        return 1;
    }

    /// @notice The code hash holds every setting. `votes` is created here, so its
    ///         code is fixed by this contract's code too. The panel and the payouts
    ///         are named by address.
    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_NET_PROFILE_V1",
                block.chainid,
                address(this),
                address(this).codehash,
                address(votes),
                address(registry),
                address(panel),
                address(payouts)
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

    /// @notice `votes` extends the veto window of a live network answer after a
    ///         challenge: `extra` (the re-vote round) plus NET_VETO from now. The new
    ///         end must leave SETTLE_MARGIN before the timeout. Settle waits for it,
    ///         and IMD commits stay open until it.
    function challengeNet(address market, uint64 extra) external {
        MarketState storage st = _liveNet(market);
        _requireAnswerable(market, extra + NET_VETO);
        st.vetoEndsAt = uint64(block.timestamp) + extra + NET_VETO;
    }

    /// @notice `votes` replaces the network answer with the re-vote's answer. The
    ///         veto window keeps its end, but the new answer always gets at least
    ///         NET_VETO, so the guardian and IMD may still act on it, whenever
    ///         finalize comes. The longer window must fit before the timeout.
    function reviseNet(address market, uint8 outcome, bytes32 digest) external {
        MarketState storage st = _liveNet(market);
        require(outcome <= OUTCOME_INVALID, ISeerNet.WrongPhase());
        netAnswerOf[market].outcome = outcome;
        uint64 window = st.vetoEndsAt - uint64(block.timestamp);
        if (window < NET_VETO) {
            _requireAnswerable(market, NET_VETO);
            window = NET_VETO;
        }
        ITruthMarket(market).veto();
        _attest(market, outcome, digest, window);
    }

    /// @dev Only `votes`; the network answer is attested and in its veto window.
    function _liveNet(address market) internal view returns (MarketState storage st) {
        require(msg.sender == address(votes), ISeerNet.NotNetVotes());
        st = _markets[market];
        require(
            netAnswerOf[market].state == NET_LIVE && st.phase == ATTESTED
                && block.timestamp < st.vetoEndsAt,
            ISeerNet.NotChallengeable()
        );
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
            || (netAnswerOf[market].state == NET_LIVE
                && st.phase == ATTESTED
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

    /// @dev The IMD answer that replaced the network answer: note if it differs, and
    ///      flag the override. It applies when its veto window ends (settle).
    function _recordAnswer(address market, uint256 answer) internal override {
        NetAnswer storage a = netAnswerOf[market];
        if (a.state == NET_REPLACED) {
            uint8 o = _outcomeOf(answer);
            a.overturned = o != a.outcome;
            emit ISeerNet.OverrideFlagged(
                market, a.outcome, o, uint64(block.timestamp) + uint64(vetoPeriod)
            );
        }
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
