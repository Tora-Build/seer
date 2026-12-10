// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "./NodeAFork.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {KolIMDAdjudicator} from "src/adjudicators/KolIMDAdjudicator.sol";
import {DeployKolIMDAdjudicator} from "../../script/DeployKolIMDAdjudicator.s.sol";
import {DeployIMDAdjudicator} from "../../script/DeployIMDAdjudicator.s.sol";

/// @notice KOL markets on node A (a 46630 fork), deployed by our script: the
///         operator commits first, then anyone; the panel is 5/3; the creator has
///         no role. IMD's key is a test key here.
contract KolIMDAdjudicatorTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint64 internal DEADLINE; // three days after the fork block
    uint48 internal constant VETO = 3600;
    uint64 internal constant FROM = 23_000_000;
    address internal constant KOL = address(0xC011); // the post's author: the market's creator
    address internal constant OP = address(0x09E7); // the independent operator
    address internal constant GUARD = address(0x6A4D); // the guardian
    address internal constant FEES = address(0xFEE5); // the resolution recipient
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57; // stands in for IMD's oracle key

    KolIMDAdjudicator internal adj;
    uint64 internal WINDOW;

    function setUp() public override {
        super.setUp();
        DEADLINE = uint64(block.timestamp) + 3 days;
        adj = new DeployKolIMDAdjudicator().deploy(
            DeployKolIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400, OP)
        );
        WINDOW = adj.OPERATOR_WINDOW();
        _admit(address(adj), KOL);
        stable.mint(KOL, 10_000e6);
        vm.prank(KOL);
        stable.approve(address(mf), type(uint256).max);
    }

    // ─── helpers ───────────────────────────────────────────────────

    function _config(address resolver, uint16 panel, uint16 quorum) internal view returns (bytes memory) {
        return abi.encode(resolver, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, panel, quorum, true));
    }

    function _params(address adjudicator, bytes32 profile, bytes memory config)
        internal
        view
        returns (IMarketFactory.MarketParams memory p)
    {
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = DEADLINE;
        p.adjudicator = adjudicator;
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.5e18;
        p.adjudicatorConfig = config;
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = profile;
    }

    /// A KOL market: created by the KOL, resolved by the operator, panel 5/3.
    function _create() internal returns (address market) {
        IMarketFactory.MarketParams memory p = _params(address(adj), adj.profileHash(), _config(OP, 5, 3));
        vm.prank(KOL);
        (market,) = mf.createMarket(p);
    }

    function _cert(SeerIMDAdjudicator on, address market, bytes32 reqId, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (IMDAttestation.Certificate memory c)
    {
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = on.semanticBindings(market);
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
    }

    /// IMD's signature over the certificate, with `on` as the verifying contract.
    function _proof(SeerIMDAdjudicator on, IMDAttestation.Certificate memory c) internal view returns (bytes memory) {
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(on)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    function _proof(address market, bytes32 reqId, uint256 answer, uint64 issuedAt) internal view returns (bytes memory) {
        return _proof(adj, _cert(adj, market, reqId, answer, issuedAt));
    }

    function _settle(SeerIMDAdjudicator on, address m) internal returns (uint8) {
        vm.warp(block.timestamp + VETO);
        vm.prank(STRANGER);
        on.settle(m);
        return ITruthMarket(m).winningOutcome();
    }

    function test_kolHasNoBellAndKeepsTheOldEnvelope() public {
        address m = _create();
        vm.expectRevert(SeerIMDAdjudicator.BellClosed.selector);
        adj.ringBell(m, "bell-1");
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.BellClosed.selector);
        adj.ringBell(m, "bell-1");
        (bytes32 qh,,,,,) = adj.semanticBindings(m);
        assertEq(qh, IMDSemanticBinding.questionHash(SQF, 1, FROM, FROM), "the KOL envelope is IMDSemanticBinding's");
    }

    // ─── profile ───────────────────────────────────────────────────

    function test_profile() public view {
        assertEq(adj.adjudicatorType(), "imd-sqf-commit-kol");
        assertTrue(adj.profileFrozen());
        assertEq(adj.operator(), OP);
        assertEq(adj.guardian(), GUARD);
        assertEq(adj.resolutionRecipient(), FEES);
        assertEq(adj.attester(), vm.addr(PK));
        assertEq(adj.OPERATOR_WINDOW(), 1 hours);
        assertEq(adj.PANEL_SIZE(), 5);
        assertEq(adj.QUORUM(), 3);
        assertEq(adj.MAX_COMMITS(), 2);
        assertEq(adj.RETRY_DELAY(), 1 days);
        assertEq(adj.profileHash(), mf.admittedProfileHash(address(adj)));
        assertLe(address(adj).code.length, 24_576, "EIP-170: the runtime code must fit one contract");
    }

    function test_profileHashCommitsToTheOperator() public {
        DeployKolIMDAdjudicator s = new DeployKolIMDAdjudicator();
        KolIMDAdjudicator other = s.deploy(DeployKolIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400, STRANGER));
        // Another operator is other code (an immutable), so another profile.
        assertTrue(address(other).codehash != address(adj).codehash);
        assertTrue(other.profileHash() != adj.profileHash());
        // The legacy profile at the same settings is another profile too.
        SeerIMDAdjudicator legacy = new DeployIMDAdjudicator().deploy(
            DeployIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400)
        );
        assertTrue(legacy.profileHash() != adj.profileHash());
        assertEq(legacy.adjudicatorType(), "imd-sqf-commit");
    }

    function test_constructorNeedsAnOperatorThatIsNotTheGuardian() public {
        vm.expectRevert(SeerIMDAdjudicator.InvalidPolicy.selector);
        new KolIMDAdjudicator(address(mf), VETO, GUARD, FEES, vm.addr(PK), 86400, address(0));
        vm.expectRevert(SeerIMDAdjudicator.InvalidPolicy.selector);
        new KolIMDAdjudicator(address(mf), VETO, GUARD, FEES, vm.addr(PK), 86400, GUARD);
        // The base checks still hold.
        vm.expectRevert(SeerIMDAdjudicator.InvalidPolicy.selector);
        new KolIMDAdjudicator(address(mf), VETO, GUARD, address(0), vm.addr(PK), 86400, OP);
        // No guardian is allowed, as on SeerIMDAdjudicator.
        KolIMDAdjudicator none = new KolIMDAdjudicator(address(mf), VETO, address(0), FEES, vm.addr(PK), 86400, OP);
        assertFalse(none.isGuardian(address(0)));
    }

    // ─── the creator has no role ───────────────────────────────────

    function test_theCreatorIsNotTheResolver() public {
        // A KOL market naming its creator as resolver is refused.
        IMarketFactory.MarketParams memory p = _params(address(adj), adj.profileHash(), _config(KOL, 5, 3));
        vm.prank(KOL);
        vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
        mf.createMarket(p);
        address m = _create();
        assertEq(adj.resolverOf(m), OP);
        assertEq(adj.getMarketState(m).resolver, OP);
        // In the operator window the creator is any other wallet: it cannot commit.
        vm.warp(DEADLINE + 60);
        vm.prank(KOL);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "req-kol");
        // Nor veto or allow a retry.
        vm.prank(KOL);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.allowRetry(m);
    }

    function test_theResolverMustBeTheOperator() public {
        // The config's resolver must be the operator: a stranger is refused too.
        IMarketFactory.MarketParams memory p = _params(address(adj), adj.profileHash(), _config(STRANGER, 5, 3));
        vm.prank(KOL);
        vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
        mf.createMarket(p);
    }

    // ─── the operator window, then the public fallback ─────────────

    function test_theOperatorCommitsInItsWindow() public {
        address m = _create();
        vm.prank(OP);
        vm.expectRevert(SeerIMDAdjudicator.ResolutionTooEarly.selector);
        adj.commitRequest(m, "req-1"); // before the deadline
        vm.warp(DEADLINE + 60);
        vm.prank(OP);
        adj.commitRequest(m, "req-1");
        (bytes32 id, uint64 at, uint8 n,) = adj.commitments(m);
        assertEq(id, bytes32("req-1"));
        assertEq(at, DEADLINE + 60);
        assertEq(n, 1);
        // Once committed, no one replaces it in the public phase either.
        vm.warp(DEADLINE + WINDOW);
        vm.prank(STRANGER);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-2");
        // Anyone relays the operator's committed request.
        bytes memory proof = _proof(m, "req-1", 1, DEADLINE + 120);
        vm.prank(STRANGER);
        adj.relayCommitted(m, proof);
        assertEq(_settle(adj, m), 1);
    }

    function test_thePublicIsBlockedInTheWindowAndAllowedAtItsEnd() public {
        address m = _create();
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "req-p"); // before the deadline
        vm.warp(DEADLINE);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "req-p");
        vm.warp(DEADLINE + WINDOW - 1); // the last second of the operator's window
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "req-p");
        vm.warp(DEADLINE + WINDOW); // the boundary: public from here
        vm.prank(STRANGER);
        adj.commitRequest(m, "req-p");
        (bytes32 id, uint64 at,,) = adj.commitments(m);
        assertEq(id, bytes32("req-p"));
        assertEq(at, DEADLINE + WINDOW);
        bytes memory proof = _proof(m, "req-p", 0, DEADLINE + WINDOW + 60);
        vm.warp(DEADLINE + WINDOW + 120);
        adj.relayCommitted(m, proof);
        assertEq(_settle(adj, m), 0);
    }

    function test_theCreatorCommitsOnlyAsThePublic() public {
        address m = _create();
        vm.warp(DEADLINE + WINDOW);
        vm.prank(KOL);
        adj.commitRequest(m, "req-k"); // like any wallet, after the window
        assertEq(adj.resolverOf(m), OP, "committing does not make it the resolver");
    }

    function test_theOperatorMayStillCommitAfterItsWindow() public {
        address m = _create();
        vm.warp(DEADLINE + WINDOW + 600);
        vm.prank(OP);
        adj.commitRequest(m, "req-late");
        (, , uint8 n,) = adj.commitments(m);
        assertEq(n, 1);
    }

    function test_aPublicCommitCannotTakeAnAnswerAlreadySigned() public {
        // A public committer saw IMD sign req-1, then commits req-1: refused.
        address m = _create();
        bytes memory early = _proof(m, "req-1", 1, DEADLINE + WINDOW - 10);
        vm.warp(DEADLINE + WINDOW + 5);
        vm.prank(STRANGER);
        adj.commitRequest(m, "req-1");
        vm.expectRevert(SeerIMDAdjudicator.AnsweredBeforeCommit.selector);
        adj.relayCommitted(m, early);
        // And another request's answer never settles the market.
        bytes memory other = _proof(m, "req-2", 0, DEADLINE + WINDOW + 10);
        vm.expectRevert(SeerIMDAdjudicator.WrongRequest.selector);
        adj.relayCommitted(m, other);
    }

    // ─── the retry and the veto, unchanged ─────────────────────────

    function test_theGuardiansRetryIsPublic() public {
        address m = _create();
        vm.warp(DEADLINE + 60);
        vm.prank(OP);
        adj.commitRequest(m, "req-1");
        vm.warp(DEADLINE + 60 + 1 days - 1);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.RetryTooEarly.selector);
        adj.allowRetry(m);
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(STRANGER);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-2"); // no retry before the guardian allows it
        vm.prank(GUARD);
        adj.allowRetry(m);
        vm.prank(STRANGER);
        adj.commitRequest(m, "req-2");
        vm.prank(OP);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-3"); // never a third
        // The first request stays valid: its late answer can still be relayed.
        bytes memory p1 = _proof(m, "req-1", 1, DEADLINE + 1 days + 100);
        vm.warp(DEADLINE + 1 days + 200);
        adj.relayCommitted(m, p1);
        assertEq(_settle(adj, m), 1);
    }

    function test_aVetoIsFinal() public {
        address m = _create();
        vm.warp(DEADLINE + 60);
        vm.prank(OP);
        adj.commitRequest(m, "req-1");
        bytes memory p = _proof(m, "req-1", 0, DEADLINE + 120);
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, p);
        vm.prank(OP);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.dispute(m);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5);
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(STRANGER);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.commitRequest(m, "req-2");
        vm.warp(DEADLINE + BUF);
        ITruthMarket(m).invalidate();
        assertEq(ITruthMarket(m).winningOutcome(), 2);
    }

    // ─── signed relay ──────────────────────────────────────────────

    function test_theRelayChecksTheSignatureAndTheMarketsPanel() public {
        address m = _create();
        vm.warp(DEADLINE + 60);
        vm.prank(OP);
        adj.commitRequest(m, "req-1");
        vm.warp(DEADLINE + 200);
        IMDAttestation.Certificate memory c = _cert(adj, m, "req-1", 1, DEADLINE + 120);
        // Signed by another key.
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c))));
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(m, abi.encode(c, abi.encodePacked(r, s, v)));
        // Signed by IMD for another contract (the legacy adjudicator's domain).
        SeerIMDAdjudicator legacy = new DeployIMDAdjudicator().deploy(
            DeployIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400)
        );
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(m, _proof(legacy, c));
        // IMD's signature on another panel.
        for (uint256 i; i < 3; ++i) {
            IMDAttestation.Certificate memory w = _cert(adj, m, "req-1", 1, DEADLINE + 120);
            if (i == 0) (w.panelSize, w.quorum, w.agreed) = (7, 5, 5);
            if (i == 1) (w.quorum, w.agreed) = (2, 2);
            if (i == 2) w.agreed = 2;
            vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
            adj.relayCommitted(m, _proof(adj, w));
        }
        adj.relayCommitted(m, _proof(adj, c));
        assertEq(adj.getPhase(m), 3);
        assertFalse(adj.canSettle(m));
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        vm.prank(KOL);
        vm.expectRevert(SeerIMDAdjudicator.UseRelayCommitted.selector);
        adj.resolve(m, 0, bytes32(0));
        assertEq(_settle(adj, m), 1);
    }

    // ─── the panel is 5 agents, quorum 3 ───────────────────────────

    function test_onlyPanelFiveQuorumThree() public {
        uint16[2][6] memory bad = [
            [uint16(5), uint16(2)], [uint16(5), uint16(4)], [uint16(5), uint16(5)],
            [uint16(7), uint16(3)], [uint16(3), uint16(3)], [uint16(100), uint16(51)]
        ];
        for (uint256 i; i < bad.length; ++i) {
            IMarketFactory.MarketParams memory p = _params(address(adj), adj.profileHash(), _config(OP, bad[i][0], bad[i][1]));
            vm.prank(KOL);
            vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
            mf.createMarket(p);
        }
        (,,,, uint16 ps, uint16 q) = adj.semanticBindings(_create());
        assertEq(ps, 5);
        assertEq(q, 3);
    }

    // ─── the legacy profile is unchanged ───────────────────────────

    function test_theLegacyProfileStillWorks() public {
        SeerIMDAdjudicator legacy = new DeployIMDAdjudicator().deploy(
            DeployIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400)
        );
        _admit(address(legacy), KOL);
        // Its creator is its resolver, any panel IMD accepts, and the operator rule is not there.
        IMarketFactory.MarketParams memory p = _params(address(legacy), legacy.profileHash(), _config(OP, 5, 3));
        vm.prank(KOL);
        vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
        mf.createMarket(p);
        p = _params(address(legacy), legacy.profileHash(), _config(KOL, 9, 7));
        vm.prank(KOL);
        (address m,) = mf.createMarket(p);
        assertEq(legacy.resolverOf(m), KOL);
        vm.warp(DEADLINE + WINDOW + 1);
        // After an hour a stranger still cannot commit a legacy market.
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        legacy.commitRequest(m, "req-1");
        vm.prank(OP);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        legacy.commitRequest(m, "req-1");
        vm.prank(KOL);
        legacy.commitRequest(m, "req-1");
        IMDAttestation.Certificate memory c = _cert(legacy, m, "req-1", 1, DEADLINE + WINDOW + 60);
        vm.warp(DEADLINE + WINDOW + 120);
        vm.prank(STRANGER);
        legacy.relayCommitted(m, _proof(legacy, c));
        assertEq(_settle(legacy, m), 1);
    }

    function test_aKolMarketCannotUseTheLegacyProfileHash() public {
        SeerIMDAdjudicator legacy = new DeployIMDAdjudicator().deploy(
            DeployIMDAdjudicator.Config(address(mf), FEES, GUARD, vm.addr(PK), VETO, 86400)
        );
        _admit(address(legacy), KOL);
        // The factory pins the profile the page read: the legacy hash does not open a KOL market.
        IMarketFactory.MarketParams memory p = _params(address(adj), legacy.profileHash(), _config(OP, 5, 3));
        vm.prank(KOL);
        vm.expectRevert();
        mf.createMarket(p);
    }
}
