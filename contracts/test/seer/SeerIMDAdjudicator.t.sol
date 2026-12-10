// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "./NodeAFork.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {DeployIMDAdjudicator} from "../../script/DeployIMDAdjudicator.s.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

/// OpenZeppelin's EIP-712 with IMD's domain, to check the contract's own digest code.
contract OzImdDomain is EIP712("IdentityMD Oracle", "2") {
    function digest(bytes32 structHash) external view returns (bytes32) {
        return _hashTypedDataV4(structHash);
    }
}

/// @notice One committed IMD request per market, on node A (a 46630 fork), deployed
///         by our script. IMD's key is a test key here.
contract SeerIMDAdjudicatorTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint64 internal DEADLINE; // three days after the fork block
    uint48 internal constant VETO = 3600;
    uint64 internal constant FROM = 23_000_000;
    address internal constant RES = address(0xE80B); // a market creator, so its resolver
    address internal constant OTHER = address(0x0E7E); // another creator
    address internal constant GUARD = address(0x6A4D); // the guardian
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57; // stands in for IMD's oracle key

    SeerIMDAdjudicator internal adj;

    function setUp() public override {
        super.setUp();
        DEADLINE = uint64(block.timestamp) + 3 days;
        DeployIMDAdjudicator s = new DeployIMDAdjudicator();
        adj = s.deploy(DeployIMDAdjudicator.Config(address(mf), RES, GUARD, vm.addr(PK), VETO, 86400));
        _admit(address(adj), RES);
        _admit(address(adj), OTHER);
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? RES : OTHER;
            stable.mint(who, 10_000e6);
            vm.prank(who);
            stable.approve(address(mf), type(uint256).max);
        }
    }

    // ─── helpers ───────────────────────────────────────────────────

    function _create() internal returns (address market) {
        return _create(_config(5, 3));
    }

    /// adjudicatorConfig with this market's IMD panel size and quorum.
    function _config(uint16 panel, uint16 quorum) internal view returns (bytes memory) {
        return _config(panel, quorum, true);
    }

    /// The market's bell choice is the last field of its type config.
    function _config(uint16 panel, uint16 quorum, bool bell) internal view returns (bytes memory) {
        return abi.encode(RES, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, panel, quorum, bell));
    }

    function _create(bytes memory config) internal returns (address market) {
        return _createAs(RES, config);
    }

    function _createAs(address creator, bytes memory config) internal returns (address market) {
        IMarketFactory.MarketParams memory p = _params(config);
        vm.prank(creator);
        (market,) = mf.createMarket(p);
    }

    function _params(bytes memory config) internal view returns (IMarketFactory.MarketParams memory p) {
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = DEADLINE;
        p.adjudicator = address(adj);
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.5e18;
        p.adjudicatorConfig = config;
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = adj.profileHash();
    }

    function _cert(address market, bytes32 reqId, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (IMDAttestation.Certificate memory c)
    {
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
    }

    /// IMD's EIP-712 digest, with this adjudicator as the verifying contract.
    function _digest(IMDAttestation.Certificate memory c) internal view returns (bytes32) {
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        return keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
    }

    function _proof(IMDAttestation.Certificate memory c) internal view returns (bytes memory proof, bytes32 digest) {
        digest = _digest(c);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        proof = abi.encode(c, abi.encodePacked(r, s, v));
    }

    /// Deadline passed, request "req-1" committed at DEADLINE + 60.
    function _committed() internal returns (address m) {
        m = _create();
        vm.warp(DEADLINE + 60);
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
    }

    /// After the market's veto window: an hour for a committed answer, a day for a bell answer.
    function _settle(address m) internal returns (uint8) {
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        adj.settle(m);
        return ITruthMarket(m).winningOutcome();
    }

    // ─── profile ───────────────────────────────────────────────────

    function test_profile() public view {
        assertEq(adj.adjudicatorType(), "imd-sqf-commit");
        assertTrue(adj.profileFrozen());
        assertTrue(adj.isGuardian(GUARD));
        assertFalse(adj.isGuardian(RES));
        assertEq(adj.MAX_COMMITS(), 2);
        assertEq(adj.RETRY_DELAY(), 1 days);
        assertLe(address(adj).code.length, 24_576, "EIP-170: the runtime code must fit one contract");
    }

    // ─── the committed request settles; nothing else does ─────────

    function test_anyoneRelaysTheCommittedAnswer() public {
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 1, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        vm.prank(STRANGER);
        adj.relayCommitted(m, p);
        assertEq(adj.getPhase(m), 3);
        assertEq(_settle(m), 1);
    }

    function test_baseResolveIsDisabled() public {
        address m = _committed();
        (, bytes32 d) = _proof(_cert(m, "req-1", 0, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.UseRelayCommitted.selector);
        adj.resolve(m, 0, d);
        (bytes memory p,) = _proof(_cert(m, "req-1", 0, DEADLINE + 120));
        vm.expectRevert(SeerIMDAdjudicator.UseRelayCommitted.selector);
        adj.attest(m, p);
    }
    function test_answerShoppingIsRefused() public {
        address m = _committed();
        // The resolver paid a second request and likes its answer better.
        (bytes memory p2,) = _proof(_cert(m, "req-2", 1, DEADLINE + 130));
        vm.warp(DEADLINE + 200);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.WrongRequest.selector);
        adj.relayCommitted(m, p2);
    }
    function test_noCommitNoSettlement() public {
        address m = _create();
        vm.warp(DEADLINE + 200);
        (bytes memory p,) = _proof(_cert(m, "req-1", 1, DEADLINE + 120));
        vm.expectRevert(SeerIMDAdjudicator.WrongRequest.selector);
        adj.relayCommitted(m, p);
    }
    function test_anAnswerSeenBeforeTheCommitIsRefused() public {
        address m = _create();
        vm.warp(DEADLINE + 300);
        // IMD signed at +120; the resolver saw it and only then committed that request.
        (bytes memory p,) = _proof(_cert(m, "req-1", 1, DEADLINE + 120));
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
        vm.expectRevert(SeerIMDAdjudicator.AnsweredBeforeCommit.selector);
        adj.relayCommitted(m, p);
        // Same second as the commit: refused too (strictly after).
        (bytes memory p0,) = _proof(_cert(m, "req-1", 1, DEADLINE + 300));
        vm.expectRevert(SeerIMDAdjudicator.AnsweredBeforeCommit.selector);
        adj.relayCommitted(m, p0);
    }

    function test_relayTakesTheCertificatesOutcome_invalid() public {
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 2, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, p);
        assertEq(_settle(m), 2);
    }

    function test_answerAboveTwoIsRefused() public {
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 7, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(m, p);
    }

    function test_forgedSignatureIsRefused() public {
        address m = _committed();
        IMDAttestation.Certificate memory c = _cert(m, "req-1", 1, DEADLINE + 120);
        bytes32 d = _digest(c);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, d);
        vm.warp(DEADLINE + 200);
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(m, abi.encode(c, abi.encodePacked(r, s, v)));
    }

    // ─── who may commit, and when ──────────────────────────────────

    function test_commitRules() public {
        address m = _create();
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.ResolutionTooEarly.selector);
        adj.commitRequest(m, "req-1");
        vm.warp(DEADLINE + 60);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "req-1");
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.WrongRequest.selector);
        adj.commitRequest(m, bytes32(0));
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-2");
        (bytes32 id, uint64 at, uint8 n, bool retry) = adj.commitments(m);
        assertEq(id, bytes32("req-1"));
        assertEq(at, DEADLINE + 60);
        assertEq(n, 1);
        assertFalse(retry);
    }

    // ─── one retry, allowed by the guardian ────────────────────────

    function test_oneRetryAfterTheGuardianAllowsIt() public {
        address m = _committed();
        vm.warp(DEADLINE + 60 + 1 days - 1); // IMD returned "disagreed" for req-1: nothing signed
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.RetryTooEarly.selector);
        adj.allowRetry(m);
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(RES);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.allowRetry(m);
        vm.prank(GUARD);
        adj.allowRetry(m);
        vm.prank(RES);
        adj.commitRequest(m, "req-2");
        (bytes memory p2,) = _proof(_cert(m, "req-2", 1, DEADLINE + 1 days + 100));
        vm.warp(DEADLINE + 1 days + 200);
        adj.relayCommitted(m, p2);
        assertEq(_settle(m), 1);
    }

    function test_aRetryCannotCancelTheFirstAnswer() public {
        // Review M-1: commit req-1, retry at once, then out-race the relay of req-1's answer.
        address m = _committed();
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.RetryTooEarly.selector);
        adj.allowRetry(m); // no immediate retry
        // Even after a retry, req-1's answer, if it comes, can still be relayed by anyone.
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(GUARD);
        adj.allowRetry(m);
        vm.prank(RES);
        adj.commitRequest(m, "req-2");
        (bytes memory p1,) = _proof(_cert(m, "req-1", 0, DEADLINE + 1 days + 70));
        vm.warp(DEADLINE + 1 days + 100);
        vm.prank(STRANGER);
        adj.relayCommitted(m, p1);
        assertEq(_settle(m), 0);
    }

    function test_neverAThirdRequest() public {
        address m = _committed();
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(GUARD);
        adj.allowRetry(m);
        vm.prank(RES);
        adj.commitRequest(m, "req-2");
        vm.warp(DEADLINE + 60 + 3 days);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.allowRetry(m);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-3");
    }

    function test_theSameRequestIsNeverCommittedTwice() public {
        address m = _committed();
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(GUARD);
        adj.allowRetry(m);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.RequestAlreadyCommitted.selector);
        adj.commitRequest(m, "req-1"); // a later commit time would open a new window for it
    }

    function test_noRetryOnceAnAnswerIsAttested() public {
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 1, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, p);
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.allowRetry(m);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.commitRequest(m, "req-2");
    }

    // ─── a veto ends the market INVALID ────────────────────────────

    function test_afterAVetoNoAnswerCanReturn() public {
        // Review M-2 and L-1: no veto-then-retry, no re-signed certificate after a veto.
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 0, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, p);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5);
        IAdjudicator.MarketState memory st = adj.getMarketState(m);
        assertTrue(st.dataHash != bytes32(0), "a final veto keeps the vetoed answer's record");
        assertGt(st.vetoEndsAt, 0);
        vm.expectRevert();
        adj.relayCommitted(m, p);
        (bytes memory again,) = _proof(_cert(m, "req-1", 1, DEADLINE + 300)); // IMD signs req-1 again
        vm.warp(DEADLINE + 400);
        vm.expectRevert(abi.encodeWithSelector(IAdjudicator.InvalidPhase.selector, uint8(1), uint8(5)));
        adj.relayCommitted(m, again);
        vm.warp(DEADLINE + 60 + 1 days);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.allowRetry(m);
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.NotCommittable.selector);
        adj.commitRequest(m, "req-2");
        vm.warp(DEADLINE + BUF);
        ITruthMarket(m).invalidate();
        assertEq(ITruthMarket(m).winningOutcome(), 2);
    }
    function test_noCommitAfterTheLastUsefulMoment() public {
        address m = _create();
        vm.warp(DEADLINE + BUF - VETO); // a proposal now could not settle before invalidation opens
        vm.prank(RES);
        vm.expectRevert(IAdjudicator.DeadlinePassed.selector);
        adj.commitRequest(m, "req-1");
    }

    // ─── own code: signature, certificate, settle and veto ─────────

    function test_digestMatchesOpenZeppelin() public {
        address m = _committed();
        IMDAttestation.Certificate memory c = _cert(m, "req-1", 1, DEADLINE + 120);
        // OZ's code at the adjudicator's address gives the digest IMD signs for it.
        uint256 snap = vm.snapshotState();
        vm.etch(address(adj), address(new OzImdDomain()).code);
        bytes32 oz = OzImdDomain(address(adj)).digest(IMDAttestation.structHash(c));
        vm.revertToState(snap);
        assertEq(oz, _digest(c));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, oz);
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, abi.encode(c, abi.encodePacked(r, s, v)));
        assertEq(adj.getPhase(m), 3);
    }

    function test_badSignatureFormsAreRefused() public {
        address m = _committed();
        IMDAttestation.Certificate memory c = _cert(m, "req-1", 1, DEADLINE + 120);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, _digest(c));
        vm.warp(DEADLINE + 200);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes[3] memory bad = [
            abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27)), // high s, same signer
            abi.encodePacked(r, s, v - 27), // v 0 or 1
            abi.encodePacked(r, s) // 64 bytes
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
            adj.relayCommitted(m, abi.encode(c, bad[i]));
        }
    }

    function test_certificateFieldsAreChecked() public {
        address m = _committed();
        vm.warp(DEADLINE + 200);
        for (uint256 i; i < 6; ++i) {
            IMDAttestation.Certificate memory c = _cert(m, "req-1", 1, DEADLINE + 120);
            if (i == 0) c.questionHash = keccak256("another question");
            if (i == 1) c.toBlock = FROM + 1;
            if (i == 2) c.agreed = 2;
            if (i == 3) c.panelSize = 7;
            if (i == 4) c.expiresAt = DEADLINE + 150; // expired
            if (i == 5) c.issuedAt = DEADLINE + 300; // signed in the future
            (bytes memory p,) = _proof(c);
            vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
            adj.relayCommitted(m, p);
        }
    }

    function test_settleAndVetoWindows() public {
        address m = _committed();
        (bytes memory p,) = _proof(_cert(m, "req-1", 1, DEADLINE + 120));
        vm.warp(DEADLINE + 200);
        adj.relayCommitted(m, p);
        assertFalse(adj.canSettle(m));
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        vm.prank(RES);
        vm.expectRevert(IAdjudicator.NotGuardian.selector);
        adj.dispute(m);
        vm.warp(DEADLINE + 200 + VETO);
        vm.prank(GUARD);
        vm.expectRevert(IAdjudicator.VetoWindowClosed.selector);
        adj.dispute(m);
        assertTrue(adj.canSettle(m));
        adj.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), 1);
        vm.expectRevert(abi.encodeWithSelector(IAdjudicator.InvalidPhase.selector, uint8(3), uint8(4)));
        adj.settle(m);
    }

    function test_configureRefusesAnotherResolverDeadlineOrQuestion() public {
        bytes memory tc = abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3), true);
        bytes[6] memory bad = [
            abi.encode(STRANGER, DEADLINE, tc),
            abi.encode(RES, DEADLINE + 1, tc),
            abi.encode(RES, DEADLINE, abi.encode(string.concat(SQF, " "), uint64(1), FROM, FROM, uint16(5), uint16(3), true)),
            _config(1, 1), // panel below IMD's minimum
            _config(101, 60), // panel above IMD's maximum
            _config(5, 6) // quorum above the panel
        ];
        for (uint256 i; i < bad.length; ++i) {
            IMarketFactory.MarketParams memory p = _params(bad[i]);
            vm.prank(RES);
            vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
            mf.createMarket(p);
        }
        vm.expectRevert(IAdjudicator.NotMarketFactory.selector);
        adj.configureMarket(address(0x1234), abi.encode(RES, DEADLINE, tc));
    }

    function test_noOwnerAndFixedProfile() public {
        bytes32 h = adj.profileHash();
        assertEq(h, mf.admittedProfileHash(address(adj)));
        assertEq(adj.resolverOf(_create()), RES);
        assertEq(adj.guardian(), GUARD);
        assertEq(adj.attesterThreshold(), 1);
        (bool ok,) = address(adj).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "no owner");
        vm.expectRevert(SeerIMDAdjudicator.InvalidPolicy.selector);
        new SeerIMDAdjudicator(address(mf), 3600, GUARD, address(0), vm.addr(PK), 86400);
        vm.expectRevert(SeerIMDAdjudicator.InvalidPolicy.selector);
        new SeerIMDAdjudicator(address(mf), 3600, GUARD, RES, vm.addr(PK), 59);
    }

    // ─── panel and quorum, fixed per market at creation ────────────

    function test_eachMarketHasItsOwnPanel() public {
        address small = _create(_config(5, 3));
        address big = _create(_config(100, 51));
        (,,,, uint16 ps, uint16 q) = adj.semanticBindings(big);
        assertEq(ps, 100);
        assertEq(q, 51);
        vm.warp(DEADLINE + 60);
        vm.startPrank(RES);
        adj.commitRequest(small, "req-s");
        adj.commitRequest(big, "req-b");
        vm.stopPrank();
        vm.warp(DEADLINE + 200);
        // A 5/3 certificate does not settle the 100/51 market.
        IMDAttestation.Certificate memory c = _cert(big, "req-b", 1, DEADLINE + 120);
        c.panelSize = 5;
        c.quorum = 3;
        c.agreed = 3;
        (bytes memory weak,) = _proof(c);
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(big, weak);
        // 50 matching answers are one short of the market's quorum.
        c = _cert(big, "req-b", 1, DEADLINE + 120);
        c.agreed = 50;
        (bytes memory short_,) = _proof(c);
        vm.expectRevert(SeerIMDAdjudicator.InvalidCertificate.selector);
        adj.relayCommitted(big, short_);
        (bytes memory ok,) = _proof(_cert(big, "req-b", 0, DEADLINE + 120));
        adj.relayCommitted(big, ok);
        (bytes memory ok2,) = _proof(_cert(small, "req-s", 1, DEADLINE + 130));
        adj.relayCommitted(small, ok2);
        vm.warp(block.timestamp + VETO);
        adj.settle(big);
        adj.settle(small);
        assertEq(ITruthMarket(big).winningOutcome(), 0);
        assertEq(ITruthMarket(small).winningOutcome(), 1);
    }

    function test_anyPanelIMDAcceptsIsAllowed() public {
        _create(_config(100, 3)); // a low quorum: IMD picks among answers that reach it
        _create(_config(10, 5));
        _create(_config(2, 2));
        _create(_config(100, 100));
        IMarketFactory.MarketParams memory p = _params(_config(5, 1)); // IMD needs 2 matching answers
        vm.prank(RES);
        vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
        mf.createMarket(p);
    }

    // ─── each creator resolves its own market ──────────────────────

    function test_eachCreatorResolvesOwnMarket() public {
        address mine = _create();
        bytes memory theirs_ = abi.encode(OTHER, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(7), uint16(5), true));
        address theirs = _createAs(OTHER, theirs_);
        assertEq(adj.resolverOf(mine), RES);
        assertEq(adj.resolverOf(theirs), OTHER);
        vm.warp(DEADLINE + 60);
        // Neither creator can commit the other's market.
        vm.prank(RES);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(theirs, "req-o");
        vm.prank(OTHER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(mine, "req-m");
        vm.prank(OTHER);
        adj.commitRequest(theirs, "req-o");
        vm.prank(RES);
        adj.commitRequest(mine, "req-m");
        // Anyone relays and settles each one.
        vm.warp(DEADLINE + 200);
        IMDAttestation.Certificate memory c = _cert(theirs, "req-o", 1, DEADLINE + 120);
        c.panelSize = 7;
        c.quorum = 5;
        c.agreed = 5;
        (bytes memory proof,) = _proof(c);
        vm.prank(STRANGER);
        adj.relayCommitted(theirs, proof);
        vm.warp(block.timestamp + VETO);
        vm.prank(STRANGER);
        adj.settle(theirs);
        assertEq(ITruthMarket(theirs).winningOutcome(), 1);
    }

    function test_resolverMustBeTheCreator() public {
        // OTHER may not name RES (or anyone else) as the resolver of its market.
        IMarketFactory.MarketParams memory p = _params(_config(5, 3)); // resolver RES
        vm.prank(OTHER);
        vm.expectRevert(SeerIMDAdjudicator.InvalidBinding.selector);
        mf.createMarket(p);
    }

    // ─── the bell: an early YES on a standard market ──────────────

    function _ring(address m, bytes32 reqId, address who) internal {
        vm.prank(who);
        adj.ringBell(m, reqId);
    }

    function _relayAt(address m, bytes32 reqId, uint256 answer) internal returns (bytes memory p) {
        (p,) = _proof(_cert(m, reqId, answer, uint64(block.timestamp) + 60));
        vm.warp(block.timestamp + 120);
        adj.relayCommitted(m, p);
    }

    function test_theEnvelopeLetsTheBellAskBeforeTheDeadline() public {
        address m = _create();
        (bytes32 qh,,,,,) = adj.semanticBindings(m);
        assertEq(qh, IMDEnvelope.questionHash(SQF, 1, FROM, FROM, adj.outcomesText(), adj.timingText()));
        assertEq(adj.outcomesText(), IMDSemanticBinding.OUTCOMES, "the four outcomes text is the factory's");
        assertTrue(keccak256(bytes(adj.timingText())) != keccak256(bytes(IMDSemanticBinding.TIMING)), "the timing text allows an early ask");
    }

    function test_bellYesSettlesAStandardMarketBeforeTheDeadline() public {
        address m = _create();
        _ring(m, "bell-1", STRANGER);
        _relayAt(m, "bell-1", 1);
        assertEq(adj.getPhase(m), 3);
        assertFalse(ITruthMarket(m).isTradingOpen(), "trading stops in the veto window");
        vm.warp(block.timestamp + 1 days);
        adj.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), 1);
        assertLt(block.timestamp, DEADLINE, "settled before the deadline");
        (address ringer, bytes32 req) = adj.bellWinner(m);
        assertEq(ringer, STRANGER);
        assertEq(req, bytes32("bell-1"));
    }

    function test_bellNoOrInvalidIsRefusedAndTheMarketStaysOpen() public {
        address m = _create();
        _ring(m, "bell-1", STRANGER);
        for (uint256 a; a < 3; ++a) {
            if (a == 1) continue;
            (bytes memory p,) = _proof(_cert(m, "bell-1", a, uint64(block.timestamp) + 60));
            vm.warp(block.timestamp + 120);
            vm.expectRevert(SeerIMDAdjudicator.BellNeedsYes.selector);
            adj.relayCommitted(m, p);
        }
        assertEq(adj.getPhase(m), 1);
        assertTrue(ITruthMarket(m).isTradingOpen());
    }

    function test_anyoneRingsAtAnyTimeUntilTheDeadline() public {
        address m = _create();
        assertTrue(adj.bellOn(m));
        _ring(m, "bell-1", STRANGER);
        _ring(m, "bell-2", OTHER);
        _ring(m, "bell-3", STRANGER);
        vm.warp(DEADLINE);
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.BellClosed.selector);
        adj.ringBell(m, "bell-4");
    }

    function test_aMarketWithoutTheBellRefusesEveryRing() public {
        address m = _create(_config(5, 3, false));
        assertFalse(adj.bellOn(m));
        vm.prank(GUARD);
        vm.expectRevert(SeerIMDAdjudicator.BellClosed.selector);
        adj.ringBell(m, "bell-1");
        // Its deadline flow is unchanged.
        vm.warp(DEADLINE + 60);
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
        _relayAt(m, "req-1", 1);
        assertEq(_settle(m), 1);
    }

    function test_aBellAnswerHasADayToBeVetoed() public {
        address m = _create();
        _ring(m, "bell-1", STRANGER);
        _relayAt(m, "bell-1", 1);
        IAdjudicator.MarketState memory st = adj.getMarketState(m);
        assertEq(st.vetoEndsAt, uint64(block.timestamp) + 1 days);
        vm.warp(block.timestamp + VETO);
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        vm.warp(block.timestamp + 1 days);
        adj.settle(m);
        assertEq(ITruthMarket(m).winningOutcome(), 1);
    }

    function test_aVetoedBellAnswerOpensAStandardMarketAgain() public {
        address m = _create();
        _ring(m, "bell-1", STRANGER);
        bytes memory p = _relayAt(m, "bell-1", 1);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 1, "ACTIVE again");
        assertTrue(ITruthMarket(m).isTradingOpen(), "trading opens again");
        vm.expectRevert(SeerIMDAdjudicator.RequestSpent.selector);
        adj.relayCommitted(m, p);
        // After the deadline the creator's request settles it, as before.
        vm.warp(DEADLINE + 60);
        vm.prank(RES);
        adj.commitRequest(m, "req-1");
        _relayAt(m, "req-1", 0);
        assertEq(_settle(m), 0);
        (address ringer,) = adj.bellWinner(m);
        assertEq(ringer, address(0), "no bell winner for a committed answer");
    }

    function test_noAnswerEndsInvalidAtTimeout() public {
        address m = _committed();
        vm.warp(DEADLINE + BUF);
        ITruthMarket(m).invalidate();
        assertEq(ITruthMarket(m).winningOutcome(), 2);
    }
}
