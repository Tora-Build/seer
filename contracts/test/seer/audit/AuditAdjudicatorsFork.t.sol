// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "../NodeAFork.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {DeployAuditAdjudicators} from "../../../script/DeployAuditAdjudicators.s.sol";

/// @notice The audit-fix adjudicators (SeerIMDAdjudicatorV4, KolIMDAdjudicatorV3, TwoSidesIMDAdjudicatorV3) on node A's real core (a 46630 fork), deployed
///         by our script: a market opens, a committed answer replaces a bell answer and
///         a later answer (veto, then resolve again on the core), and it settles.
contract AuditAdjudicatorsForkTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint48 internal constant VETO = 3600;
    uint64 internal constant FROM = 23_000_000;
    address internal constant CREATOR = address(0xE80B);
    address internal constant OP = address(0x09E7);
    address internal constant GUARD = address(0x6A4D);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57;

    uint64 internal DEADLINE;
    DeployAuditAdjudicators.Deployed internal d;

    function setUp() public override {
        super.setUp();
        DEADLINE = uint64(block.timestamp) + 3 days;
        d = new DeployAuditAdjudicators().deploy(DeployAuditAdjudicators.Config({
            marketFactory: address(mf), attester: vm.addr(PK), guardian: GUARD, seerRecipient: FEES,
            kolRecipient: FEES, kolOperator: OP, kolOld: address(0), vetoSeconds: VETO,
            maxValidity: 86400, seer: true, twoSides: true, kol: true, allowNoGuardian: false
        }));
        _admit(address(d.seer), CREATOR);
        _admit(address(d.twoSides), CREATOR);
        _admit(address(d.kol), CREATOR);
        stable.mint(CREATOR, 10_000e6);
        vm.prank(CREATOR);
        stable.approve(address(mf), type(uint256).max);
    }

    function _create(SeerIMDAdjudicatorV4 on, bytes memory config) internal returns (address market) {
        IMarketFactory.MarketParams memory p;
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = DEADLINE;
        p.adjudicator = address(on);
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.5e18;
        p.adjudicatorConfig = config;
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = on.profileHash();
        vm.prank(CREATOR);
        (market,) = mf.createMarket(p);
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

    /// Bell YES before the deadline; after it, a later commit's NO replaces it, then the
    /// first commit's YES replaces that. Each replacement is a veto and a new proposal
    /// on the real core.
    function test_fork_seerReplacementsSettle() public {
        SeerIMDAdjudicatorV4 a = d.seer;
        address m = _create(a, abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), true)));
        vm.prank(STRANGER);
        a.ringBell(m, "b-1");
        vm.warp(DEADLINE - 600);
        a.relayCommitted(m, _proof(a, m, "b-1", 1, DEADLINE - 700, true));
        vm.warp(DEADLINE + 60);
        vm.prank(CREATOR);
        a.commitRequest(m, "first");
        vm.warp(DEADLINE + 12 hours);
        vm.prank(STRANGER);
        a.commitRequest(m, "second");
        vm.warp(DEADLINE + 12 hours + 600);
        a.relayCommitted(m, _proof(a, m, "second", 0, DEADLINE + 12 hours + 300, false));
        vm.warp(DEADLINE + 12 hours + 1200);
        a.relayCommitted(m, _proof(a, m, "first", 1, DEADLINE + 12 hours + 900, false));
        vm.warp(a.getMarketState(m).vetoEndsAt);
        a.settle(m);
        assertTrue(ITruthMarket(m).isSettled());
        assertEq(ITruthMarket(m).winningOutcome(), 1);
    }

    /// KOL: junk public commits use up nothing; the operator's later request settles.
    function test_fork_kolJunkCommitsDoNotBlock() public {
        address m = _create(d.kol, abi.encode(OP, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3))));
        vm.warp(DEADLINE + 1 hours);
        vm.startPrank(STRANGER);
        d.kol.commitRequest(m, "junk-1");
        d.kol.commitRequest(m, "junk-2");
        vm.stopPrank();
        vm.warp(DEADLINE + 2 days);
        vm.prank(OP);
        d.kol.commitRequest(m, "op-real");
        vm.warp(DEADLINE + 2 days + 600);
        d.kol.relayCommitted(m, _proof(d.kol, m, "op-real", 0, DEADLINE + 2 days + 300, false));
        vm.warp(d.kol.getMarketState(m).vetoEndsAt);
        d.kol.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), 0);
    }

    /// Two sides: a split answer settles INVALID with the split reason.
    function test_fork_twoSidesSplit() public {
        address m = _create(d.twoSides, abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(9), uint16(5))));
        vm.warp(DEADLINE + 60);
        vm.prank(CREATOR);
        d.twoSides.commitRequest(m, "c-1");
        vm.warp(DEADLINE + 600);
        d.twoSides.relayCommitted(m, _proof(d.twoSides, m, "c-1", 3, DEADLINE + 300, false));
        vm.warp(d.twoSides.getMarketState(m).vetoEndsAt);
        d.twoSides.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), 2);
        assertEq(d.twoSides.reasonOf(m), 1);
    }
}
