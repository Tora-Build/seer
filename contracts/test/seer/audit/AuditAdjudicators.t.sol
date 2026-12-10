// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {MockTruthMarket} from "./MockTruthMarket.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {KolIMDAdjudicatorV3} from "src/adjudicators/KolIMDAdjudicatorV3.sol";
import {TwoSidesIMDAdjudicatorV3} from "src/adjudicators/TwoSidesIMDAdjudicatorV3.sol";
import {KolIMDAdjudicator} from "src/adjudicators/KolIMDAdjudicator.sol";
import {DeployAuditAdjudicators} from "../../../script/DeployAuditAdjudicators.s.sol";

/// @notice The audit-fix adjudicators (SeerIMDAdjudicatorV4, KolIMDAdjudicatorV3, TwoSidesIMDAdjudicatorV3) against a mock core market (no chain reads).
///         This test contract is the market factory. IMD's key is a test key.
contract AuditAdjudicatorsTest is Test {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant BUF = 7 days; // node A's invalidation buffer
    uint64 internal constant FROM = 23_000_000;
    address internal constant CREATOR = address(0xE80B);
    address internal constant GUARD = address(0x6A4D);
    address internal constant OP = address(0x09E7);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    address internal constant TRADER = address(0x7EAD);
    uint256 internal constant PK = 0xA77E57; // stands in for IMD's oracle key

    uint64 internal DEADLINE;
    DeployAuditAdjudicators.Deployed internal d;
    SeerIMDAdjudicatorV4 internal adj;

    function setUp() public {
        vm.warp(1_800_000_000);
        DEADLINE = uint64(block.timestamp) + 3 days;
        d = new DeployAuditAdjudicators().deploy(_cfg(address(0)));
        adj = d.seer;
    }

    /// The deploy script reads the factory's invalidation buffer; this test is the factory.
    uint64 public invalidationBuffer = BUF;

    // ─── helpers ───────────────────────────────────────────────────

    function _cfg(address kolOld) internal view returns (DeployAuditAdjudicators.Config memory) {
        return DeployAuditAdjudicators.Config({
            marketFactory: address(this),
            attester: vm.addr(PK),
            guardian: GUARD,
            seerRecipient: FEES,
            kolRecipient: FEES,
            kolOperator: OP,
            kolOld: kolOld,
            vetoSeconds: VETO,
            maxValidity: 86400,
            seer: true,
            twoSides: true,
            kol: true,
            allowNoGuardian: false
        });
    }

    /// A market on `on`, configured as the factory would.
    function _market(SeerIMDAdjudicatorV4 on, address resolver, uint16 panel, uint16 quorum, bool bell, bool chosen)
        internal
        returns (address m)
    {
        m = address(new MockTruthMarket(address(this), address(on), CREATOR, SQF, DEADLINE, BUF));
        bytes memory typeConfig = chosen
            ? abi.encode(SQF, uint64(1), FROM, FROM, panel, quorum, bell)
            : abi.encode(SQF, uint64(1), FROM, FROM, panel, quorum);
        on.configureMarket(m, abi.encode(resolver, DEADLINE, typeConfig));
    }

    function _seer(bool bell) internal returns (address) {
        return _market(adj, CREATOR, 5, 3, bell, true);
    }

    function _kol() internal returns (address) {
        return _market(d.kol, OP, 5, 3, false, false);
    }

    function _two() internal returns (address) {
        return _market(d.twoSides, CREATOR, 5, 3, true, false);
    }

    function _cert(SeerIMDAdjudicatorV4 on, address m, bytes32 id, uint256 answer, uint64 issuedAt, bool bell)
        internal
        view
        returns (IMDAttestation.Certificate memory c)
    {
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = on.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = bell ? on.bellQuestionHashOf(m) : qh;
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
    }

    function _sign(SeerIMDAdjudicatorV4 on, IMDAttestation.Certificate memory c) internal view returns (bytes memory) {
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(on)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    /// A signed committed-request answer (no-early envelope).
    function _proof(SeerIMDAdjudicatorV4 on, address m, bytes32 id, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (bytes memory)
    {
        return _sign(on, _cert(on, m, id, answer, issuedAt, false));
    }

    /// A signed bell answer (bell envelope).
    function _bellProof(SeerIMDAdjudicatorV4 on, address m, bytes32 id, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (bytes memory)
    {
        return _sign(on, _cert(on, m, id, answer, issuedAt, true));
    }

    function _commit(SeerIMDAdjudicatorV4 on, address m, address who, bytes32 id) internal {
        vm.prank(who);
        on.commitRequest(m, id);
    }

    function _settle(SeerIMDAdjudicatorV4 on, address m) internal returns (uint8) {
        vm.warp(on.getMarketState(m).vetoEndsAt);
        vm.prank(STRANGER);
        on.settle(m);
        return MockTruthMarket(m).winningOutcome();
    }

    // ─── profile ───────────────────────────────────────────────────

    function test_profile() public view {
        assertEq(adj.version(), 4);
        assertEq(d.kol.version(), 3);
        assertEq(d.twoSides.version(), 3);
        assertEq(adj.adjudicatorType(), "imd-sqf-commit");
        assertEq(d.kol.adjudicatorType(), "imd-sqf-commit-kol");
        assertEq(d.twoSides.adjudicatorType(), "imd-sqf-commit-two-sides");
        assertEq(adj.CREATOR_WINDOW(), 12 hours);
        assertEq(adj.SETTLE_MARGIN(), 1 days);
        assertEq(d.kol.OPERATOR_WINDOW(), 1 hours);
        assertTrue(adj.profileHash() != d.twoSides.profileHash());
        assertLe(address(adj).code.length, 24_576, "EIP-170");
        assertLe(address(d.kol).code.length, 24_576, "EIP-170");
        assertLe(address(d.twoSides).code.length, 24_576, "EIP-170");
    }

    // ─── F-4, F-119: the panel rule ────────────────────────────────

    function test_panelMinimumAndMajority() public {
        uint16[2][6] memory bad = [[uint16(2), 2], [uint16(4), 3], [uint16(5), 2], [uint16(6), 3], [uint16(100), 50], [uint16(101), 60]];
        for (uint256 i; i < bad.length; ++i) {
            address m = address(new MockTruthMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, BUF));
            bytes memory cfg = abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, bad[i][0], bad[i][1], false));
            vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
            adj.configureMarket(m, cfg);
        }
        uint16[2][4] memory good = [[uint16(5), 3], [uint16(9), 5], [uint16(7), 7], [uint16(100), 51]];
        for (uint256 i; i < good.length; ++i) {
            _market(adj, CREATOR, good[i][0], good[i][1], false, true);
        }
    }

    // ─── F-14, F-110, F-1, F-136: creator window, then anyone ──────

    function test_creatorWindowThenPublicCommit() public {
        address m = _seer(false);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.ResolutionTooEarly.selector);
        adj.commitRequest(m, "c-1");
        assertEq(adj.publicCommitAt(m), DEADLINE + 12 hours);

        vm.warp(DEADLINE);
        assertTrue(adj.mayCommit(m, CREATOR));
        assertFalse(adj.mayCommit(m, STRANGER));
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "s-1");

        vm.warp(DEADLINE + 12 hours - 1);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "s-1");

        vm.warp(DEADLINE + 12 hours);
        assertTrue(adj.mayCommit(m, STRANGER));
        _commit(adj, m, STRANGER, "s-1");
        assertEq(adj.committerOf(m, "s-1"), STRANGER);
        assertEq(adj.commitRank(m, "s-1"), 1);
        // The creator may still commit after its window.
        _commit(adj, m, CREATOR, "c-1");
        assertEq(adj.commitRank(m, "c-1"), 2);
    }

    /// The creator stays silent; a trader commits and pays its own IMD request.
    function test_silentCreatorCannotForceInvalid() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 12 hours);
        _commit(adj, m, TRADER, "t-1");
        vm.warp(DEADLINE + 12 hours + 600);
        vm.prank(STRANGER);
        adj.relayCommitted(m, _proof(adj, m, "t-1", 0, DEADLINE + 12 hours + 300));
        assertEq(_settle(adj, m), 0);
    }

    /// Junk ids (never answered by IMD) use up nothing: a real request still settles.
    function test_junkCommitsUseUpNothing() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "junk-c1");
        _commit(adj, m, CREATOR, "junk-c2");
        vm.warp(DEADLINE + 12 hours);
        for (uint256 i; i < 10; ++i) {
            _commit(adj, m, STRANGER, keccak256(abi.encode("junk", i)));
        }
        _commit(adj, m, TRADER, "real");
        assertEq(adj.commitCount(m), 13);
        vm.warp(DEADLINE + 13 hours);
        adj.relayCommitted(m, _proof(adj, m, "real", 1, DEADLINE + 12 hours + 60));
        assertEq(adj.answerRankOf(m), 13);
        assertEq(_settle(adj, m), 1);
    }

    function test_sameIdTwiceAndZeroIdRefused() public {
        address m = _seer(false);
        vm.warp(DEADLINE);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.WrongRequest.selector);
        adj.commitRequest(m, bytes32(0));
        _commit(adj, m, CREATOR, "c-1");
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "c-1");
    }

    // ─── earliest commit wins ──────────────────────────────────────

    function test_earlierCommitReplacesLaterAnswer() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "first");
        vm.warp(DEADLINE + 12 hours);
        _commit(adj, m, STRANGER, "second");
        // The later request is answered first.
        vm.warp(DEADLINE + 12 hours + 600);
        adj.relayCommitted(m, _proof(adj, m, "second", 0, DEADLINE + 12 hours + 300));
        assertEq(adj.answerRankOf(m), 2);
        // A later commit's answer cannot replace it.
        // No new commit while a committed answer is attested.
        vm.prank(TRADER);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        adj.commitRequest(m, "fourth");
        // The first commit's answer arrives in the veto window and replaces it.
        vm.warp(DEADLINE + 12 hours + 1200);
        adj.relayCommitted(m, _proof(adj, m, "first", 1, DEADLINE + 12 hours + 900));
        assertEq(adj.answerRankOf(m), 1);
        assertEq(MockTruthMarket(m).vetoes(), 1);
        // Spent answers do not come back.
        {
            bytes memory p_ = _proof(adj, m, "second", 0, DEADLINE + 12 hours + 300);
            vm.expectRevert(SeerIMDAdjudicatorV4.RequestSpent.selector);
            adj.relayCommitted(m, p_);
        }
        assertEq(_settle(adj, m), 1);
    }

    function test_laterAnswerCannotReplaceEarlier() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "first");
        _commit(adj, m, CREATOR, "second");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "first", 1, DEADLINE + 300));
        {
            bytes memory p_ = _proof(adj, m, "second", 0, DEADLINE + 400);
            vm.expectRevert(SeerIMDAdjudicatorV4.NotBetterAnswer.selector);
            adj.relayCommitted(m, p_);
        }
    }

    function test_replaceOnlyInVetoWindow() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "first");
        _commit(adj, m, CREATOR, "second");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "second", 0, DEADLINE + 300));
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        {
            bytes memory p_ = _proof(adj, m, "first", 1, DEADLINE + 400);
            vm.expectRevert(IAdjudicator.VetoWindowClosed.selector);
            adj.relayCommitted(m, p_);
        }
        assertEq(_settle(adj, m), 0);
    }

    function test_answerSignedBeforeCommitRefused() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 300);
        bytes memory p = _proof(adj, m, "c-1", 1, DEADLINE + 120);
        _commit(adj, m, CREATOR, "c-1");
        vm.expectRevert(SeerIMDAdjudicatorV4.AnsweredBeforeCommit.selector);
        adj.relayCommitted(m, p);
        {
            bytes memory p_ = _proof(adj, m, "c-1", 1, DEADLINE + 300);
            vm.expectRevert(SeerIMDAdjudicatorV4.AnsweredBeforeCommit.selector);
            adj.relayCommitted(m, p_);
        }
    }

    // ─── F-2: timing text when the bell is off ─────────────────────

    function test_noBellUsesNoEarlyAnswerTiming() public {
        address m = _seer(false);
        (bytes32 qh,,,,,) = adj.semanticBindings(m);
        assertEq(qh, IMDSemanticBinding.questionHash(SQF, 1, FROM, FROM), "IMDSemanticBinding's envelope");
        assertEq(
            qh,
            IMDEnvelope.questionHash(SQF, 1, FROM, FROM, IMDSemanticBinding.OUTCOMES, IMDSemanticBinding.TIMING)
        );
        assertEq(adj.timingText(), IMDSemanticBinding.TIMING);
        assertFalse(adj.bellOn(m));
        assertEq(adj.bellQuestionHashOf(m), bytes32(0));
        vm.expectRevert(SeerIMDAdjudicatorV4.BellClosed.selector);
        adj.ringBell(m, "b-1");
        // A request built with the bell text does not count on this market.
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        IMDAttestation.Certificate memory c = _cert(adj, m, "c-1", 0, DEADLINE + 120, false);
        c.questionHash = IMDEnvelope.questionHash(SQF, 1, FROM, FROM, IMDSemanticBinding.OUTCOMES, adj.bellTimingText());
        vm.warp(DEADLINE + 200);
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidCertificate.selector);
        adj.relayCommitted(m, _sign(adj, c));
    }

    function test_bellMarketCommitsUseNoEarlyTiming() public {
        address m = _seer(true);
        (bytes32 qh,,,,,) = adj.semanticBindings(m);
        assertEq(qh, IMDSemanticBinding.questionHash(SQF, 1, FROM, FROM), "a commit never uses the bell text");
        assertEq(
            adj.bellQuestionHashOf(m),
            IMDEnvelope.questionHash(SQF, 1, FROM, FROM, IMDSemanticBinding.OUTCOMES, adj.bellTimingText())
        );
        // A bell envelope answer for a committed (not rung) request is refused.
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        vm.warp(DEADLINE + 200);
        {
            bytes memory p_ = _bellProof(adj, m, "c-1", 1, DEADLINE + 120);
            vm.expectRevert(SeerIMDAdjudicatorV4.WrongRequest.selector);
            adj.relayCommitted(m, p_);
        }
    }

    // ─── F-111, F-112, F-5: early answer rules ─────────────────────

    function test_bellAnswerMustBeSignedBeforeDeadline() public {
        address m = _seer(true);
        vm.prank(TRADER);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE + 60);
        {
            bytes memory p_ = _bellProof(adj, m, "b-1", 1, DEADLINE);
            vm.expectRevert(SeerIMDAdjudicatorV4.BellAnsweredLate.selector);
            adj.relayCommitted(m, p_);
        }
        // Signed one second before the deadline: it counts, even when relayed after.
        adj.relayCommitted(m, _bellProof(adj, m, "b-1", 1, DEADLINE - 1));
        assertEq(adj.bellAnswerOf(m), bytes32("b-1"));
        assertEq(_settle(adj, m), 1);
        (address ringer, bytes32 id) = adj.bellWinner(m);
        assertEq(ringer, TRADER);
        assertEq(id, bytes32("b-1"));
    }

    function test_bellRingClosesAtDeadlineAndNeedsYes() public {
        address m = _seer(true);
        adj.ringBell(m, "b-1");
        vm.expectRevert(SeerIMDAdjudicatorV4.RequestAlreadyCommitted.selector);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE - 100);
        {
            bytes memory p_ = _bellProof(adj, m, "b-1", 0, DEADLINE - 200);
            vm.expectRevert(SeerIMDAdjudicatorV4.BellNeedsYes.selector);
            adj.relayCommitted(m, p_);
        }
        vm.warp(DEADLINE);
        vm.expectRevert(SeerIMDAdjudicatorV4.BellClosed.selector);
        adj.ringBell(m, "b-2");
    }

    /// A bell YES no longer blocks the honest commit; the committed answer replaces it.
    function test_commitWhileBellAttestedReplacesIt() public {
        address m = _seer(true);
        vm.warp(DEADLINE - 3600);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE - 60);
        adj.relayCommitted(m, _bellProof(adj, m, "b-1", 1, DEADLINE - 120));
        assertEq(adj.getPhase(m), 3);
        // After the deadline, while the bell answer is attested, the creator commits.
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-1", 0, DEADLINE + 300));
        assertEq(adj.bellAnswerOf(m), bytes32(0));
        assertEq(adj.answerRankOf(m), 1);
        assertEq(adj.getMarketState(m).vetoEndsAt, DEADLINE + 600 + VETO);
        assertEq(_settle(adj, m), 0);
        (address ringer,) = adj.bellWinner(m);
        assertEq(ringer, address(0));
    }

    function test_bellVetoThenCommittedAnswerSettles() public {
        address m = _seer(true);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE - 600);
        adj.relayCommitted(m, _bellProof(adj, m, "b-1", 1, DEADLINE - 700));
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 1, "a bell veto goes back to ACTIVE");
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-1", 1, DEADLINE + 300));
        assertEq(_settle(adj, m), 1);
    }

    function test_committedVetoIsFinal() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        _commit(adj, m, CREATOR, "c-2");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-2", 1, DEADLINE + 300));
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.dispute(m);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        adj.commitRequest(m, "c-3");
        {
            bytes memory p_ = _proof(adj, m, "c-1", 1, DEADLINE + 400);
            vm.expectRevert(abi.encodeWithSelector(IAdjudicator.InvalidPhase.selector, 1, 5));
            adj.relayCommitted(m, p_);
        }
    }

    // ─── F-3: settle margin ────────────────────────────────────────

    function test_settleMargin() public {
        address m = _seer(false);
        uint256 limit = uint256(DEADLINE) + BUF - VETO - 1 days;
        assertEq(adj.answerableUntil(m), limit);
        vm.warp(limit - 2);
        _commit(adj, m, CREATOR, "c-1");
        _commit(adj, m, CREATOR, "c-2");
        vm.warp(limit - 1);
        // The last second: accepted, and the veto window ends a day before the timeout.
        adj.relayCommitted(m, _proof(adj, m, "c-2", 1, uint64(limit - 1)));
        uint64 ends = adj.getMarketState(m).vetoEndsAt;
        assertEq(uint256(ends) + 1 days + 1, uint256(DEADLINE) + BUF);
        assertTrue(adj.canSettle(m) == false);
        // At the limit a better answer is refused: too late to settle safely.
        vm.warp(limit);
        {
            bytes memory p_ = _proof(adj, m, "c-1", 0, uint64(limit));
            vm.expectRevert(IAdjudicator.DeadlinePassed.selector);
            adj.relayCommitted(m, p_);
        }
        vm.warp(ends);
        assertTrue(adj.canSettle(m));
        adj.settle(m);
        assertEq(MockTruthMarket(m).winningOutcome(), 1);
    }

    function test_bellRelayTooLateForSettleMargin() public {
        address m = _seer(true);
        adj.ringBell(m, "b-1");
        bytes memory p = _bellProof(adj, m, "b-1", 1, DEADLINE - 60);
        vm.warp(uint256(DEADLINE) + BUF - 2 days);
        vm.expectRevert(IAdjudicator.DeadlinePassed.selector);
        adj.relayCommitted(m, p);
    }

    function test_settleMarginForCommitOnFreshMarket() public {
        address m = _seer(false);
        vm.warp(adj.answerableUntil(m));
        vm.prank(CREATOR);
        vm.expectRevert(IAdjudicator.DeadlinePassed.selector);
        adj.commitRequest(m, "c-1");
    }

    // ─── F-6: signatures ───────────────────────────────────────────

    function testFuzz_randomSignatureRefused(bytes memory sig) public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        IMDAttestation.Certificate memory c = _cert(adj, m, "c-1", 1, DEADLINE + 120);
        vm.warp(DEADLINE + 200);
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidCertificate.selector);
        adj.relayCommitted(m, abi.encode(c, sig));
    }

    function _cert(SeerIMDAdjudicatorV4 on, address m, bytes32 id, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (IMDAttestation.Certificate memory)
    {
        return _cert(on, m, id, answer, issuedAt, false);
    }

    function test_resolveAndAttestDisabled() public {
        vm.expectRevert(SeerIMDAdjudicatorV4.UseRelayCommitted.selector);
        adj.resolve(address(1), 1, bytes32(0));
        vm.expectRevert(SeerIMDAdjudicatorV4.UseRelayCommitted.selector);
        adj.attest(address(1), "");
    }

    // ─── KOL: F-0, F-137, F-113 ────────────────────────────────────

    function test_kolOperatorWindow() public {
        address m = _kol();
        assertEq(d.kol.resolverOf(m), OP);
        vm.warp(DEADLINE);
        vm.prank(CREATOR);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        d.kol.commitRequest(m, "k-1");
        vm.warp(DEADLINE + 1 hours - 1);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        d.kol.commitRequest(m, "s-1");
        _commit(d.kol, m, OP, "op-1");
        vm.warp(DEADLINE + 1 hours);
        _commit(d.kol, m, STRANGER, "s-1");
    }

    /// The attack on the live contract: the operator is late, a NO holder commits a junk
    /// id, then takes the retry with another junk id. Here both use up nothing.
    function test_kolJunkPublicCommitsDoNotBlock() public {
        address m = _kol();
        vm.warp(DEADLINE + 1 hours);
        _commit(d.kol, m, STRANGER, "junk-1");
        vm.warp(DEADLINE + 1 days + 1 hours);
        _commit(d.kol, m, STRANGER, "junk-2");
        _commit(d.kol, m, STRANGER, "junk-3");
        // The operator comes back and commits a real request; it settles.
        vm.warp(DEADLINE + 2 days);
        _commit(d.kol, m, OP, "op-real");
        vm.warp(DEADLINE + 2 days + 600);
        d.kol.relayCommitted(m, _proof(d.kol, m, "op-real", 1, DEADLINE + 2 days + 300));
        assertEq(_settle(d.kol, m), 1);
    }

    function test_kolRules() public {
        // Panel fixed at 5/3; the resolver must be the operator; no bell.
        MockTruthMarket bad = new MockTruthMarket(address(this), address(d.kol), CREATOR, SQF, DEADLINE, BUF);
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        d.kol.configureMarket(address(bad), abi.encode(OP, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(9), uint16(5))));
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        d.kol.configureMarket(address(bad), abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3))));
        address m = _kol();
        (bytes32 qh,,,,,) = d.kol.semanticBindings(m);
        assertEq(qh, IMDSemanticBinding.questionHash(SQF, 1, FROM, FROM));
        assertFalse(d.kol.bellOn(m));
        vm.expectRevert(SeerIMDAdjudicatorV4.BellClosed.selector);
        d.kol.ringBell(m, "b-1");
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidPolicy.selector);
        new KolIMDAdjudicatorV3(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, GUARD);
    }

    // ─── Two sides ─────────────────────────────────────────────────

    function test_twoSidesEnvelopesAndSplit() public {
        address m = _two();
        TwoSidesIMDAdjudicatorV3 t = d.twoSides;
        (bytes32 qh,,,,,) = t.semanticBindings(m);
        assertTrue(t.bellOn(m));
        assertEq(qh, IMDEnvelope.questionHash(SQF, 1, FROM, FROM, t.outcomesText(), IMDSemanticBinding.TIMING));
        assertEq(t.bellQuestionHashOf(m), IMDEnvelope.questionHash(SQF, 1, FROM, FROM, t.outcomesText(), t.bellTimingText()));
        vm.warp(DEADLINE + 60);
        _commit(t, m, CREATOR, "c-1");
        _commit(t, m, CREATOR, "c-2");
        vm.warp(DEADLINE + 600);
        t.relayCommitted(m, _proof(t, m, "c-2", 3, DEADLINE + 300));
        assertEq(t.reasonOf(m), t.REASON_SPLIT());
        // The earlier commit's answer replaces it and clears the reason.
        t.relayCommitted(m, _proof(t, m, "c-1", 1, DEADLINE + 400));
        assertEq(t.reasonOf(m), t.REASON_NONE());
        assertEq(_settle(t, m), 1);
    }

    function test_twoSidesBellYesBeforeDeadline() public {
        address m = _two();
        TwoSidesIMDAdjudicatorV3 t = d.twoSides;
        t.ringBell(m, "b-1");
        vm.warp(DEADLINE - 3 hours);
        t.relayCommitted(m, _bellProof(t, m, "b-1", 1, DEADLINE - 4 hours));
        assertEq(_settle(t, m), 1);
    }

    // ─── Deploy script: F-48 ───────────────────────────────────────

    function test_deployScriptChecks() public {
        DeployAuditAdjudicators s = new DeployAuditAdjudicators();
        KolIMDAdjudicator old = new KolIMDAdjudicator(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400, OP);
        vm.expectRevert(bytes("KOL_OPERATOR is the old operator: use a fresh key (F-48)"));
        s.check(_cfg(address(old)));
        DeployAuditAdjudicators.Config memory c = _cfg(address(0));
        c.kolOperator = GUARD;
        vm.expectRevert(bytes("KOL_OPERATOR must be its own wallet"));
        s.check(c);
        c.kolOperator = FEES;
        vm.expectRevert(bytes("KOL_OPERATOR must be its own wallet"));
        s.check(c);
        c = _cfg(address(0));
        c.marketFactory = address(0xDEAD);
        vm.expectRevert(bytes("SEER_MARKET_FACTORY has no code"));
        s.check(c);
        c = _cfg(address(old));
        c.kolOperator = address(0x0E2);
        s.check(c);
        DeployAuditAdjudicators.Deployed memory out = s.deploy(c);
        assertEq(out.kol.operator(), address(0x0E2));
        assertEq(out.seer.guardian(), GUARD);
        assertEq(out.twoSides.attester(), vm.addr(PK));
        assertEq(out.kol.resolutionRecipient(), FEES);
    }

    /// Without KOL, the KOL settings may be unset (zero): check() needs none of them.
    function test_deployScriptWithoutKol() public {
        DeployAuditAdjudicators s = new DeployAuditAdjudicators();
        DeployAuditAdjudicators.Config memory c = _cfg(address(0));
        c.kol = false;
        c.kolRecipient = address(0);
        c.kolOperator = address(0);
        s.check(c);
        DeployAuditAdjudicators.Deployed memory out = s.deploy(c);
        assertEq(address(out.kol), address(0));
        assertEq(out.seer.version(), 4);
        assertEq(out.twoSides.version(), 3);
        c.kol = true;
        vm.expectRevert(bytes("KOL_FEE_RECIPIENT is zero"));
        s.check(c);
    }

    // ─── Review fixes (2026-12-08) ─────────────────────────────────

    /// mayCommit says yes only when commitRequest would pass, so the web never asks a
    /// user to pay IMD for a commit that the contract refuses.
    function test_mayCommitMatchesCommitRequest() public {
        address m = _seer(true);
        assertFalse(adj.mayCommit(m, CREATOR), "before the deadline");
        // A bell answer is attested; its veto window ends at DEADLINE - 600 + 1 day.
        vm.warp(DEADLINE - 700);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE - 600);
        adj.relayCommitted(m, _bellProof(adj, m, "b-1", 1, DEADLINE - 650));
        uint64 bellEnd = adj.getMarketState(m).vetoEndsAt;
        vm.warp(DEADLINE + 60);
        assertTrue(adj.mayCommit(m, CREATOR), "bell window open");
        vm.warp(bellEnd);
        assertFalse(adj.mayCommit(m, CREATOR), "bell window closed");
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        adj.commitRequest(m, "c-1");

        // Past answerableUntil.
        address m2 = _seer(false);
        vm.warp(adj.answerableUntil(m2) - 1);
        assertTrue(adj.mayCommit(m2, STRANGER));
        vm.warp(adj.answerableUntil(m2));
        assertFalse(adj.mayCommit(m2, STRANGER));
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.DeadlinePassed.selector);
        adj.commitRequest(m2, "s-1");
    }

    function test_mayCommitFalseAfterCommittedAnswerOrVeto() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-1", 1, DEADLINE + 300));
        assertFalse(adj.mayCommit(m, CREATOR), "a committed answer is attested");
        vm.prank(GUARD);
        adj.dispute(m);
        assertFalse(adj.mayCommit(m, CREATOR), "a final veto");
        vm.warp(adj.publicCommitAt(m));
        assertFalse(adj.mayCommit(m, STRANGER), "a final veto, public time");
    }

    /// A market whose timeout leaves the public less than MIN_PUBLIC_TIME to commit is
    /// refused: else only the creator could commit, and silence forces INVALID (F-14).
    function test_shortBufferLeavesNoPublicFallbackRefused() public {
        // timeout - veto - margin must be >= deadline + window + 1 day.
        uint64 need = uint64(12 hours + VETO + 1 days + 1 days);
        address m = address(new MockTruthMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, need - 1));
        bytes memory cfg = abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), false));
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        adj.configureMarket(m, cfg);
        m = address(new MockTruthMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, need));
        adj.configureMarket(m, cfg);
        assertEq(adj.answerableUntil(m), adj.publicCommitAt(m) + 1 days);
        // KOL: a 1 h operator window needs less.
        uint64 kolNeed = uint64(1 hours + VETO + 1 days + 1 days);
        m = address(new MockTruthMarket(address(this), address(d.kol), CREATOR, SQF, DEADLINE, kolNeed - 1));
        bytes memory kcfg = abi.encode(OP, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)));
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidBinding.selector);
        d.kol.configureMarket(m, kcfg);
    }

    /// The guardian checks answer A and vetoes it. Someone relays an earlier committed
    /// answer B first. disputeAnswer(A) then fails, so the veto does not hit B.
    function test_disputeAnswerRefusesAReplacedAnswer() public {
        address m = _seer(false);
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        _commit(adj, m, CREATOR, "c-2");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-2", 0, DEADLINE + 300));
        bytes32 checked = adj.getMarketState(m).dataHash;
        // Front-run: the earlier commit's answer replaces it.
        adj.relayCommitted(m, _proof(adj, m, "c-1", 1, DEADLINE + 400));
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicatorV4.AnswerChanged.selector);
        adj.disputeAnswer(m, checked);
        assertEq(adj.getPhase(m), 3);
        // The guardian can still veto the answer it names.
        bytes32 now_ = adj.getMarketState(m).dataHash;
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.disputeAnswer(m, now_);
        vm.prank(GUARD);
        adj.disputeAnswer(m, now_);
        assertEq(adj.getPhase(m), 5);
    }

    /// The same race on a bell answer: a committed answer replaces it before the veto.
    function test_disputeAnswerBellRace() public {
        address m = _seer(true);
        vm.warp(DEADLINE - 700);
        adj.ringBell(m, "b-1");
        vm.warp(DEADLINE - 600);
        adj.relayCommitted(m, _bellProof(adj, m, "b-1", 1, DEADLINE - 650));
        bytes32 bellDigest = adj.getMarketState(m).dataHash;
        vm.warp(DEADLINE + 60);
        _commit(adj, m, CREATOR, "c-1");
        vm.warp(DEADLINE + 600);
        adj.relayCommitted(m, _proof(adj, m, "c-1", 0, DEADLINE + 300));
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicatorV4.AnswerChanged.selector);
        adj.disputeAnswer(m, bellDigest);
        assertEq(_settle(adj, m), 0);
    }

    function test_deployScriptGuardianAndBuffer() public {
        DeployAuditAdjudicators s = new DeployAuditAdjudicators();
        DeployAuditAdjudicators.Config memory c = _cfg(address(0));
        c.guardian = address(0);
        vm.expectRevert(bytes("SEER_GUARDIAN is zero: set SEER_ALLOW_NO_GUARDIAN=1 to deploy with no guardian"));
        s.check(c);
        c.allowNoGuardian = true;
        s.check(c);
        c = _cfg(address(0));
        c.vetoSeconds = uint48(BUF - 12 hours - 2 days + 1);
        vm.expectRevert(bytes("the factory's invalidation buffer is too short for SEER_VETO_SECONDS"));
        s.check(c);
        c.vetoSeconds = uint48(BUF - 12 hours - 2 days);
        s.check(c);
        // The script's copies of the constants match the contract.
        assertEq(adj.CREATOR_WINDOW(), 12 hours);
        assertEq(adj.SETTLE_MARGIN(), 1 days);
        assertEq(adj.MIN_PUBLIC_TIME(), 1 days);
    }
}
