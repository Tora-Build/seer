// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "./NodeAFork.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {TwoSidesIMDAdjudicator} from "src/adjudicators/TwoSidesIMDAdjudicator.sol";
import {DeployTwoSidesIMDAdjudicator} from "../../script/DeployTwoSidesIMDAdjudicator.s.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";

/// @notice Two-sides markets on node A (a 46630 fork), deployed by our script: the bell
///         (an early YES), the split ending and the two kinds of veto. IMD's key is a
///         test key here.
contract TwoSidesIMDAdjudicatorTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Two sides: Will X happen?\n§rule YES if both sides confirm X; SPLIT if one does; NO if neither.\n§deadline 2026-10-20T21:30:00Z";
    uint64 internal DEADLINE; // ten days after the fork block
    uint48 internal constant VETO = 3600;
    uint64 internal constant FROM = 23_000_000;
    address internal constant RES = address(0xE80B); // the market creator, so its resolver
    address internal constant GUARD = address(0x6A4D); // the guardian (admin)
    address internal constant STRANGER = address(0x5757);
    address internal constant RINGER = address(0xB311);
    uint256 internal constant PK = 0xA77E57; // stands in for IMD's oracle key

    TwoSidesIMDAdjudicator internal adj;

    function setUp() public override {
        super.setUp();
        DEADLINE = uint64(block.timestamp) + 10 days;
        DeployTwoSidesIMDAdjudicator s = new DeployTwoSidesIMDAdjudicator();
        adj = s.deploy(
            DeployTwoSidesIMDAdjudicator.Config(address(mf), RES, GUARD, vm.addr(PK), VETO, 86400)
        );
        _admit(address(adj), RES);
        stable.mint(RES, 10_000e6);
        vm.prank(RES);
        stable.approve(address(mf), type(uint256).max);
    }

    // ─── helpers ───────────────────────────────────────────────────

    function _create() internal returns (address market) {
        IMarketFactory.MarketParams memory p;
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = DEADLINE;
        p.adjudicator = address(adj);
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.5e18;
        p.adjudicatorConfig =
            abi.encode(RES, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)));
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = adj.profileHash();
        vm.prank(RES);
        (market,) = mf.createMarket(p);
    }

    function _proof(address market, bytes32 reqId, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (bytes memory)
    {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = adj.semanticBindings(market);
        c.requestId = reqId;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = FROM;
        c.toBlock = FROM;
        c.blockHash = bytes32(uint256(1));
        c.panelJobId = reqId;
        c.panelSize = panel;
        c.quorum = quorum;
        c.agreed = quorum;
        c.issuedAt = issuedAt;
        c.expiresAt = issuedAt + 86000;
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        bytes32 digest =
            keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    /// A market whose bell was rung with `reqId` by RINGER, now.
    function _rung(bytes32 reqId) internal returns (address m) {
        m = _create();
        vm.prank(RINGER);
        adj.ringBell(m, reqId);
    }

    function _relay(address m, bytes32 reqId, uint256 answer) internal {
        bytes memory p = _proof(m, reqId, answer, uint64(block.timestamp) + 60);
        vm.warp(block.timestamp + 120);
        vm.prank(STRANGER);
        adj.relayCommitted(m, p);
    }

    /// After the deadline: the creator commits `reqId`, and its answer is relayed.
    function _final(address m, bytes32 reqId, uint256 answer) internal {
        if (block.timestamp < DEADLINE + 60) vm.warp(DEADLINE + 60);
        vm.prank(RES);
        adj.commitRequest(m, reqId);
        _relay(m, reqId, answer);
    }

    /// After the market's veto window: an hour for a committed answer, a day for a bell answer.
    function _settle(address m) internal returns (uint8) {
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        adj.settle(m);
        return ITruthMarket(m).winningOutcome();
    }

    // ─── profile ───────────────────────────────────────────────────

    function test_profile() public view {
        assertEq(adj.adjudicatorType(), "imd-sqf-commit-two-sides");
        assertTrue(adj.profileFrozen());
        assertEq(adj.BELL_VETO_PERIOD(), 1 days);
        assertEq(adj.ANSWER_SPLIT(), 3);
        assertLe(address(adj).code.length, 24_576, "EIP-170: the runtime code must fit one contract");
    }

    // ─── the envelope ──────────────────────────────────────────────

    /// The app builds the same envelope (packages/core: questionHash with TWO_SIDES_ENVELOPE).
    function test_questionHashMatchesTheApp() public {
        address m = _create();
        (bytes32 qh,,,,,) = adj.semanticBindings(m);
        assertEq(qh, 0xfe415a6e446c72bcc7c28bcf703c930038cc26e809a907a6353cfd94b2ae3399);
    }

    /// With IMDSemanticBinding's texts, IMDEnvelope is IMDSemanticBinding.
    function test_envelopeWithTheBaseTextsIsTheBaseEnvelope() public pure {
        assertEq(
            IMDEnvelope.envelope(
                SQF, 1, FROM, FROM, IMDSemanticBinding.OUTCOMES, IMDSemanticBinding.TIMING
            ),
            IMDSemanticBinding.envelope(SQF, 1, FROM, FROM)
        );
    }

    // ─── the bell: an early YES ────────────────────────────────────

    function test_bellYesSettlesBeforeTheDeadline() public {
        address m = _rung("bell-1");
        _relay(m, "bell-1", 1);
        assertEq(adj.getPhase(m), 3);
        assertFalse(ITruthMarket(m).isTradingOpen(), "trading stops in the veto window");
        assertEq(_settle(m), 1);
        assertTrue(ITruthMarket(m).isSettled());
        assertLt(block.timestamp, DEADLINE, "settled before the deadline");
        assertEq(adj.reasonOf(m), 0);
    }

    function test_bellOtherAnswersAreRefusedAndTheMarketStaysOpen() public {
        address m = _rung("bell-1");
        for (uint256 a; a < 4; ++a) {
            if (a == 1) continue;
            bytes memory p = _proof(m, "bell-1", a, uint64(block.timestamp) + 60);
            vm.warp(block.timestamp + 120);
            vm.expectRevert(SeerIMDAdjudicator.BellNeedsYes.selector);
            adj.relayCommitted(m, p);
        }
        assertEq(adj.getPhase(m), 1);
        assertTrue(ITruthMarket(m).isTradingOpen());
        assertFalse(ITruthMarket(m).resolutionAttempted(), "a refused answer leaves no trace on the market");
    }

    function test_bellYesMayBeRelayedAfterTheDeadline() public {
        address m = _create();
        vm.warp(DEADLINE - 100);
        vm.prank(RINGER);
        adj.ringBell(m, "bell-1");
        vm.warp(DEADLINE + 10);
        _relay(m, "bell-1", 1);
        assertEq(_settle(m), 1);
    }

    function test_anAnswerSeenBeforeTheRingIsRefused() public {
        address m = _create();
        bytes memory p = _proof(m, "bell-1", 1, uint64(block.timestamp));
        vm.prank(RINGER);
        adj.ringBell(m, "bell-1");
        vm.expectRevert(SeerIMDAdjudicator.AnsweredBeforeCommit.selector);
        adj.relayCommitted(m, p);
    }

    function test_aRequestCanBeRungOnce() public {
        address m = _rung("bell-1");
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.ringBell(m, "bell-1");
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.WrongRequest.selector);
        adj.ringBell(m, bytes32(0));
    }

    // ─── the bell: who may ring, and when ──────────────────────────

    function test_everyTwoSidesMarketHasTheBellAndAnyoneRingsAtAnyTime() public {
        address m = _rung("bell-1");
        assertTrue(adj.bellOn(m));
        vm.prank(STRANGER);
        adj.ringBell(m, "bell-2");
        vm.prank(GUARD);
        adj.ringBell(m, "admin-1");
        vm.prank(RINGER);
        adj.ringBell(m, "bell-3");
        _relay(m, "admin-1", 1);
        assertEq(_settle(m), 1);
    }

    function test_noRingAtOrAfterTheDeadline() public {
        address m = _create();
        vm.warp(DEADLINE);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.BellClosed.selector);
        adj.ringBell(m, "bell-1");
    }

    function test_noRingWhileAnAnswerIsAttested() public {
        address m = _rung("bell-1");
        _relay(m, "bell-1", 1);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.ringBell(m, "bell-2");
    }

    function test_theCreatorStillCannotCommitBeforeTheDeadline() public {
        address m = _create();
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.ResolutionTooEarly.selector);
        adj.commitRequest(m, "req-1");
    }

    // ─── after the deadline: the three endings ─────────────────────

    function test_splitEndsInvalidWithTheReason() public {
        address m = _create();
        _final(m, "req-1", 3);
        assertEq(adj.reasonOf(m), adj.REASON_SPLIT());
        assertEq(_settle(m), 2);
        assertEq(ITruthMarket(m).getRedemptionValue(1), ITruthMarket(m).getRedemptionValue(0));
        assertEq(ITruthMarket(m).getRedemptionValue(1), 0.5e18, "every share pays half");
    }

    function test_neitherEndsNoAndBothEndsYes() public {
        address m = _create();
        address m2 = _create();
        _final(m, "req-1", 0);
        assertEq(_settle(m), 0);
        assertEq(adj.reasonOf(m), 0);
        _final(m2, "req-1", 1);
        assertEq(_settle(m2), 1);
    }

    function test_noAnswerIsInvalidWithoutAReason() public {
        address m = _create();
        _final(m, "req-1", 2);
        assertEq(adj.reasonOf(m), 0);
        assertEq(_settle(m), 2);
    }

    function test_answerFourIsRefused() public {
        address m = _create();
        vm.warp(DEADLINE + 60);
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
        bytes memory p = _proof(m, "req-1", 4, uint64(block.timestamp) + 60);
        vm.warp(block.timestamp + 120);
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(m, p);
    }

    // ─── veto ──────────────────────────────────────────────────────

    function test_aVetoedBellAnswerOpensTheMarketAgain() public {
        address m = _rung("bell-1");
        bytes memory p = _proof(m, "bell-1", 1, uint64(block.timestamp) + 60);
        vm.warp(block.timestamp + 120);
        adj.relayCommitted(m, p);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 1, "ACTIVE again");
        assertTrue(ITruthMarket(m).isTradingOpen(), "trading opens again");
        assertFalse(ITruthMarket(m).isLiquidityOpen(), "the core keeps liquidity closed after a resolve attempt");
        // The same answer cannot come back.
        vm.expectRevert(SeerIMDAdjudicator.RequestSpent.selector);
        adj.relayCommitted(m, p);
        // The bell rings again the next day, and a real YES settles.
        vm.warp(block.timestamp + 1 days);
        vm.prank(RINGER);
        adj.ringBell(m, "bell-2");
        _relay(m, "bell-2", 1);
        assertEq(_settle(m), 1);
    }

    function test_afterAVetoedBellAnswerTheDeadlineFlowStillWorks() public {
        address m = _rung("bell-1");
        _relay(m, "bell-1", 1);
        vm.prank(GUARD);
        adj.dispute(m);
        _final(m, "req-1", 3);
        assertEq(adj.reasonOf(m), adj.REASON_SPLIT());
        assertEq(_settle(m), 2);
    }

    function test_aVetoOfTheFinalAnswerIsFinal() public {
        address m = _create();
        _final(m, "req-1", 0);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5, "DISPUTED");
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.allowRetry(m);
    }

    function test_onlyTheGuardianVetoes() public {
        address m = _rung("bell-1");
        _relay(m, "bell-1", 1);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.dispute(m);
    }

    // ─── the bell winner ────────────────────

    function test_bellWinnerIsTheRingerOfTheSettlingBell() public {
        address m = _rung("bell-1");
        assertEq(adj.ringerOf(m, "bell-1"), RINGER);
        _relay(m, "bell-1", 1);
        assertEq(adj.bellAnswerOf(m), bytes32("bell-1"));
        (address who,) = adj.bellWinner(m);
        assertEq(who, address(0), "no winner in the veto window");
        _settle(m);
        (address ringer, bytes32 req) = adj.bellWinner(m);
        assertEq(ringer, RINGER);
        assertEq(req, bytes32("bell-1"));
    }

    function test_aVetoClearsTheBellAnswerAndTheNextBellWins() public {
        address m = _rung("bell-1");
        _relay(m, "bell-1", 1);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.bellAnswerOf(m), bytes32(0));
        vm.warp(block.timestamp + 1 days);
        vm.prank(STRANGER);
        adj.ringBell(m, "bell-2");
        _relay(m, "bell-2", 1);
        _settle(m);
        (address ringer, bytes32 req) = adj.bellWinner(m);
        assertEq(ringer, STRANGER);
        assertEq(req, bytes32("bell-2"));
    }

    function test_noBellWinnerForAFinalAnswer() public {
        address m = _rung("bell-1");
        _final(m, "req-1", 1);
        assertEq(adj.bellAnswerOf(m), bytes32(0));
        assertEq(_settle(m), 1);
        (address ringer, bytes32 req) = adj.bellWinner(m);
        assertEq(ringer, address(0));
        assertEq(req, bytes32(0));
    }

    function test_theGuardianRingIsRecorded() public {
        address m = _create();
        vm.prank(GUARD);
        adj.ringBell(m, "bell-g");
        _relay(m, "bell-g", 1);
        _settle(m);
        (address ringer,) = adj.bellWinner(m);
        assertEq(ringer, GUARD, "the guardian ring is recorded as rung");
    }
}
