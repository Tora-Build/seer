// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test, Vm} from "forge-std/Test.sol";
import {MockTruthMarket} from "./MockTruthMarket.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";

/// @notice A V4 subclass that uses the two hooks. Each hook adds its case only when
///         its switch is on. With both switches off it must act as V4.
contract V4HooksHarness is SeerIMDAdjudicatorV4 {
    bool public openInVeto;
    bool public softAll;

    constructor(address f, uint48 veto, address g, address r, address a, uint64 mv)
        SeerIMDAdjudicatorV4(f, veto, g, r, a, mv)
    {}

    function setSwitches(bool open_, bool soft_) external {
        openInVeto = open_;
        softAll = soft_;
    }

    /// @dev Also open while any answer is attested and its veto window is open.
    function _commitOpen(address market) internal view override returns (bool) {
        MarketState storage st = _markets[market];
        return super._commitOpen(market)
            || (openInVeto && st.phase == ATTESTED && block.timestamp < st.vetoEndsAt);
    }

    /// @dev Also send a committed (non-bell) answer back to ACTIVE on a veto.
    function _softVeto(address market) internal view override returns (bool) {
        return softAll || super._softVeto(market);
    }
}

/// @notice net-0: the V4 hooks _commitOpen and _softVeto. V4 itself does not change
///         (the audit suite proves that). A subclass can use the hooks.
contract V4HooksTest is Test {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant BUF = 7 days;
    uint64 internal constant FROM = 23_000_000;
    address internal constant CREATOR = address(0xE80B);
    address internal constant GUARD = address(0x6A4D);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57;

    uint64 internal DEADLINE;
    SeerIMDAdjudicatorV4 internal base;
    V4HooksHarness internal h;

    function setUp() public {
        vm.warp(1_800_000_000);
        DEADLINE = uint64(block.timestamp) + 3 days;
        base = new SeerIMDAdjudicatorV4(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400);
        h = new V4HooksHarness(address(this), VETO, GUARD, FEES, vm.addr(PK), 86400);
    }

    // ─── helpers ───────────────────────────────────────────────────

    function _market(SeerIMDAdjudicatorV4 on, bool bell) internal returns (address m) {
        m = address(new MockTruthMarket(address(this), address(on), CREATOR, SQF, DEADLINE, BUF));
        on.configureMarket(
            m, abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), bell))
        );
    }

    function _proof(SeerIMDAdjudicatorV4 on, address m, bytes32 id, uint256 answer, uint64 issuedAt, bool bell)
        internal
        view
        returns (bytes memory)
    {
        IMDAttestation.Certificate memory c;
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
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(on)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    /// A non-bell market with a committed answer attested, in its veto window.
    function _attested(SeerIMDAdjudicatorV4 on) internal returns (address m) {
        m = _market(on, false);
        vm.warp(DEADLINE + 60);
        vm.prank(CREATOR);
        on.commitRequest(m, "c-1");
        vm.warp(DEADLINE + 600);
        on.relayCommitted(m, _proof(on, m, "c-1", 1, DEADLINE + 300, false));
        assertEq(on.getPhase(m), 3);
        assertLt(block.timestamp, on.getMarketState(m).vetoEndsAt);
    }

    function _countBellVetoed(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        bytes32 topic = keccak256("BellAnswerVetoed(address)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic) ++n;
        }
    }

    // ─── _commitOpen ───────────────────────────────────────────────

    /// Switch off: the harness refuses a commit in a committed answer's veto window,
    /// like V4.
    function test_commitOpen_defaultMatchesV4() public {
        address mb = _attested(base);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        base.commitRequest(mb, "c-2");
        assertFalse(base.mayCommit(mb, CREATOR));

        address mh = _attested(h);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        h.commitRequest(mh, "c-2");
        assertFalse(h.mayCommit(mh, CREATOR));
    }

    /// Switch on: the same commit is accepted, and mayCommit agrees.
    function test_commitOpen_overrideAcceptsCommitInVetoWindow() public {
        address m = _attested(h);
        h.setSwitches(true, false);
        assertTrue(h.mayCommit(m, CREATOR));
        vm.prank(CREATOR);
        h.commitRequest(m, "c-2");
        assertEq(h.commitRank(m, "c-2"), 2);
        assertEq(h.committerOf(m, "c-2"), CREATOR);
        // After the veto window, closed again.
        vm.warp(h.getMarketState(m).vetoEndsAt);
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        h.commitRequest(m, "c-3");
    }

    // ─── _softVeto ─────────────────────────────────────────────────

    /// Switch off: a veto of a committed answer is final (DISPUTED), like V4.
    function test_softVeto_defaultMatchesV4() public {
        address mb = _attested(base);
        bytes32 db = base.getMarketState(mb).dataHash;
        vm.prank(GUARD);
        base.disputeAnswer(mb, db);
        assertEq(base.getPhase(mb), 5);

        address mh = _attested(h);
        bytes32 dh = h.getMarketState(mh).dataHash;
        vm.prank(GUARD);
        h.disputeAnswer(mh, dh);
        assertEq(h.getPhase(mh), 5);
        assertEq(h.getMarketState(mh).dataHash, dh, "a final veto keeps the record");
    }

    /// Switch on: a veto of a non-bell answer sends the market back to ACTIVE. No bell
    /// event. A new commit then settles the market.
    function test_softVeto_overrideSendsCommittedAnswerBack() public {
        address m = _attested(h);
        h.setSwitches(false, true);
        bytes32 d = h.getMarketState(m).dataHash;
        vm.recordLogs();
        vm.prank(GUARD);
        h.disputeAnswer(m, d);
        assertEq(_countBellVetoed(vm.getRecordedLogs()), 0, "no bell event for a non-bell answer");
        SeerIMDAdjudicatorV4.MarketState memory st = h.getMarketState(m);
        assertEq(st.phase, 1, "back to ACTIVE");
        assertEq(st.outcome, 0);
        assertEq(st.dataHash, bytes32(0));
        assertEq(st.vetoEndsAt, 0);
        assertEq(MockTruthMarket(m).vetoes(), 1);

        // The IMD path goes on: a new commit and its answer settle the market.
        vm.warp(DEADLINE + 12 hours);
        vm.prank(STRANGER);
        h.commitRequest(m, "s-1");
        vm.warp(DEADLINE + 12 hours + 600);
        h.relayCommitted(m, _proof(h, m, "s-1", 0, DEADLINE + 12 hours + 300, false));
        vm.warp(h.getMarketState(m).vetoEndsAt);
        h.settle(m);
        assertEq(MockTruthMarket(m).winningOutcome(), 0);
    }

    /// A bell veto still clears bellAnswerOf and emits BellAnswerVetoed, in V4 and in
    /// the harness with both switches on.
    function test_bellVetoUnchanged() public {
        SeerIMDAdjudicatorV4[2] memory ons = [base, SeerIMDAdjudicatorV4(address(h))];
        h.setSwitches(true, true);
        for (uint256 i; i < 2; ++i) {
            SeerIMDAdjudicatorV4 on = ons[i];
            vm.warp(1_800_000_000);
            address m = _market(on, true);
            on.ringBell(m, "b-1");
            vm.warp(DEADLINE - 600);
            on.relayCommitted(m, _proof(on, m, "b-1", 1, DEADLINE - 700, true));
            assertTrue(on.bellAnswerOf(m) != bytes32(0));
            vm.recordLogs();
            vm.prank(GUARD);
            on.dispute(m);
            assertEq(_countBellVetoed(vm.getRecordedLogs()), 1);
            assertEq(on.bellAnswerOf(m), bytes32(0));
            assertEq(on.getPhase(m), 1);
        }
    }
}
