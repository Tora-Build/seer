// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {KolIMDAdjudicatorV3} from "src/adjudicators/KolIMDAdjudicatorV3.sol";
import {KolIMDAdjudicatorV3_1} from "src/adjudicators/KolIMDAdjudicatorV3_1.sol";
import {DeployAuditAdjudicators} from "../../../script/DeployAuditAdjudicators.s.sol";
import {DeployKolIMDAdjudicatorV3_1} from "../../../script/DeployKolIMDAdjudicatorV3_1.s.sol";
import {MockTruthMarket} from "./MockTruthMarket.sol";

/// @notice KolIMDAdjudicatorV3_1 (KOL markets with Two sides) against a mock core market.
///         This test contract is the market factory. IMD's key is a test key.
contract KolTwoSidesTest is Test {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    string internal constant SQF_TWO =
        unicode"§question US view vs Iranian view: Will the strait reopen?\n§rule\nTWO SIDES: US view and Iranian view.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant BUF = 7 days;
    uint64 internal constant FROM = 23_000_000;
    address internal constant CREATOR = address(0xE80B);
    address internal constant GUARD = address(0x6A4D);
    address internal constant OP = address(0x09E7);
    address internal constant OP_OLD = address(0x01D0);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57;

    uint64 internal DEADLINE;
    DeployKolIMDAdjudicatorV3_1 internal script;
    KolIMDAdjudicatorV3_1 internal kol;

    /// The deploy script reads the factory's invalidation buffer; this test is the factory.
    uint64 public invalidationBuffer = BUF;

    function setUp() public {
        vm.warp(1_800_000_000);
        DEADLINE = uint64(block.timestamp) + 3 days;
        script = new DeployKolIMDAdjudicatorV3_1();
        kol = script.deploy(_cfg(OP, address(0)));
    }

    // ─── helpers ───────────────────────────────────────────────────

    function _cfg(address op, address old) internal view returns (DeployAuditAdjudicators.Config memory) {
        return script.config(address(this), vm.addr(PK), GUARD, FEES, op, old, VETO, 86400, false);
    }

    function _market(string memory sqf) internal returns (address m) {
        m = address(new MockTruthMarket(address(this), address(kol), CREATOR, sqf, DEADLINE, BUF));
        kol.configureMarket(m, abi.encode(OP, DEADLINE, abi.encode(sqf, uint64(1), FROM, FROM, uint16(5), uint16(3))));
    }

    function _proof(address m, bytes32 id, uint256 answer, uint64 issuedAt) internal view returns (bytes memory) {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = kol.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = FROM;
        c.toBlock = FROM;
        c.blockHash = bytes32(uint256(1));
        c.panelJobId = id;
        c.panelSize = panel;
        c.quorum = quorum;
        c.agreed = quorum;
        c.issuedAt = issuedAt;
        c.expiresAt = issuedAt + 86000;
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(kol)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    function _commit(address m, address who, bytes32 id) internal {
        vm.prank(who);
        kol.commitRequest(m, id);
    }

    function _settle(address m) internal returns (uint8) {
        vm.warp(kol.getMarketState(m).vetoEndsAt);
        vm.prank(STRANGER);
        kol.settle(m);
        return MockTruthMarket(m).winningOutcome();
    }

    /// Commit as the operator after the deadline, relay `answer`, settle.
    function _answer(string memory sqf, uint256 answer) internal returns (address m, uint8 outcome) {
        m = _market(sqf);
        vm.warp(DEADLINE + 60);
        _commit(m, OP, "op-1");
        vm.warp(DEADLINE + 600);
        kol.relayCommitted(m, _proof(m, "op-1", answer, DEADLINE + 300));
        outcome = _settle(m);
    }

    // ─── profile ───────────────────────────────────────────────────

    function test_profile() public view {
        assertEq(kol.adjudicatorType(), "imd-sqf-commit-kol");
        assertEq(kol.version(), 3);
        assertEq(kol.minorVersion(), 1);
        assertEq(kol.operator(), OP);
        assertEq(
            kol.profileHash(),
            keccak256(abi.encode("SEER_KOL_IMD_COMMIT_PROFILE_V3_1", block.chainid, address(kol), address(kol).codehash))
        );
        // Its own outcomes text, not the default YES/NO text.
        assertTrue(keccak256(bytes(kol.outcomesText())) != keccak256(bytes(IMDSemanticBinding.OUTCOMES)));
        assertEq(kol.timingText(), IMDSemanticBinding.TIMING);
    }

    // ─── the KOL rules, unchanged from V3 ──────────────────────────

    function test_kolRules() public {
        MockTruthMarket bad = new MockTruthMarket(address(this), address(kol), CREATOR, SQF, DEADLINE, BUF);
        // Panel fixed at 5/3.
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        kol.configureMarket(address(bad), abi.encode(OP, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(9), uint16(5))));
        // The resolver must be the operator, not the creator.
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        kol.configureMarket(address(bad), abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3))));
        // No bell, on a one-side or a two-sides market.
        address m = _market(SQF);
        address t = _market(SQF_TWO);
        assertFalse(kol.bellOn(m));
        assertFalse(kol.bellOn(t));
        vm.expectRevert(SeerIMDAdjudicatorV4.BellClosed.selector);
        kol.ringBell(t, "b-1");
        // The operator may not be the guardian.
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidPolicy.selector);
        new KolIMDAdjudicatorV3_1(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, GUARD);
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidPolicy.selector);
        new KolIMDAdjudicatorV3_1(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, address(0));
    }

    function test_operatorWindowThenPublic() public {
        address m = _market(SQF_TWO);
        assertEq(kol.resolverOf(m), OP);
        vm.warp(DEADLINE);
        vm.prank(CREATOR);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        kol.commitRequest(m, "k-1");
        vm.warp(DEADLINE + 1 hours - 1);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        kol.commitRequest(m, "s-1");
        _commit(m, OP, "op-1");
        vm.warp(DEADLINE + 1 hours);
        _commit(m, STRANGER, "s-1");
    }

    // ─── envelopes ─────────────────────────────────────────────────

    function test_envelopeUsesTheCombinedOutcomesText() public {
        address m = _market(SQF);
        address t = _market(SQF_TWO);
        (bytes32 qm,,,,,) = kol.semanticBindings(m);
        (bytes32 qt,,,,,) = kol.semanticBindings(t);
        assertEq(qm, IMDEnvelope.questionHash(SQF, 1, FROM, FROM, kol.outcomesText(), IMDSemanticBinding.TIMING));
        assertEq(qt, IMDEnvelope.questionHash(SQF_TWO, 1, FROM, FROM, kol.outcomesText(), IMDSemanticBinding.TIMING));
        // Not V3's envelope: a request made for KolIMDAdjudicatorV3 does not fit here.
        assertTrue(qm != IMDSemanticBinding.questionHash(SQF, 1, FROM, FROM));
        assertEq(kol.bellQuestionHashOf(t), bytes32(0));
    }

    // ─── answers ───────────────────────────────────────────────────

    function test_bothSidesConfirmIsYes() public {
        (address m, uint8 outcome) = _answer(SQF_TWO, 1);
        assertEq(outcome, 1);
        assertEq(kol.reasonOf(m), kol.REASON_NONE());
    }

    function test_neitherSideConfirmsIsNo() public {
        (address m, uint8 outcome) = _answer(SQF_TWO, 0);
        assertEq(outcome, 0);
        assertEq(kol.reasonOf(m), kol.REASON_NONE());
    }

    function test_splitIsInvalidWithReason() public {
        (address m, uint8 outcome) = _answer(SQF_TWO, 3);
        assertEq(outcome, 2);
        assertEq(kol.reasonOf(m), kol.REASON_SPLIT());
    }

    function test_invalidHasNoReason() public {
        (address m, uint8 outcome) = _answer(SQF_TWO, 2);
        assertEq(outcome, 2);
        assertEq(kol.reasonOf(m), kol.REASON_NONE());
    }

    /// The contract does not read the SQF: answer 3 on a one-side market ends INVALID,
    /// the same ending as answer 2.
    function test_oneSideMarketAnswersAsBefore() public {
        (, uint8 yes) = _answer(SQF, 1);
        assertEq(yes, 1);
        (, uint8 no) = _answer(SQF, 0);
        assertEq(no, 0);
        (, uint8 three) = _answer(SQF, 3);
        assertEq(three, 2);
    }

    function test_answerAboveThreeRefused() public {
        address m = _market(SQF_TWO);
        vm.warp(DEADLINE + 60);
        _commit(m, OP, "op-1");
        vm.warp(DEADLINE + 600);
        bytes memory p = _proof(m, "op-1", 4, DEADLINE + 300);
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidCertificate.selector);
        kol.relayCommitted(m, p);
    }

    function test_earlierCommitReplacesSplitAndClearsReason() public {
        address m = _market(SQF_TWO);
        vm.warp(DEADLINE + 60);
        _commit(m, OP, "op-1");
        _commit(m, OP, "op-2");
        vm.warp(DEADLINE + 600);
        kol.relayCommitted(m, _proof(m, "op-2", 3, DEADLINE + 300));
        assertEq(kol.reasonOf(m), kol.REASON_SPLIT());
        kol.relayCommitted(m, _proof(m, "op-1", 1, DEADLINE + 400));
        assertEq(kol.reasonOf(m), kol.REASON_NONE());
        assertEq(_settle(m), 1);
    }

    function test_vetoOfSplitClearsReason() public {
        address m = _market(SQF_TWO);
        vm.warp(DEADLINE + 60);
        _commit(m, OP, "op-1");
        vm.warp(DEADLINE + 600);
        kol.relayCommitted(m, _proof(m, "op-1", 3, DEADLINE + 300));
        assertEq(kol.reasonOf(m), kol.REASON_SPLIT());
        vm.prank(GUARD);
        kol.dispute(m);
        assertEq(kol.reasonOf(m), kol.REASON_NONE());
    }

    // ─── deploy script ─────────────────────────────────────────────

    function test_deployScriptChecks() public {
        // A fresh operator passes.
        script.check(_cfg(OP, address(0)));
        // The operator of an older KOL adjudicator is refused (F-48).
        KolIMDAdjudicatorV3 old = new KolIMDAdjudicatorV3(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, OP_OLD);
        script.check(_cfg(OP, address(old)));
        // Build each config first: _cfg is an external call, and expectRevert takes the next call.
        DeployAuditAdjudicators.Config memory reused = _cfg(OP_OLD, address(old));
        DeployAuditAdjudicators.Config memory guard = _cfg(GUARD, address(0));
        DeployAuditAdjudicators.Config memory fees = _cfg(FEES, address(0));
        vm.expectRevert(bytes("KOL_OPERATOR is the old operator: use a fresh key (F-48)"));
        script.check(reused);
        // The operator may not be the guardian or the fee recipient.
        vm.expectRevert(bytes("KOL_OPERATOR must be its own wallet"));
        script.check(guard);
        vm.expectRevert(bytes("KOL_OPERATOR must be its own wallet"));
        script.check(fees);
    }
}
