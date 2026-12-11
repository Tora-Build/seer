// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase, NetMockMarket} from "test/net/NetBase.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";

/// @notice net-2 and net-3: open, clarifications, commit-reveal, leak, tally, the
///         V4 IMD path as backup and override, claims, reclaim and the reads.
contract SeerNetAdjudicatorTest is NetBase {
    // ─── identity and setup ────────────────────────────────────────

    function test_identity() public view {
        assertEq(adj.adjudicatorType(), "seer-net");
        assertEq(adj.version(), 1);
        assertEq(address(votes.adjudicator()), address(adj));
        assertEq(address(votes.registry()), address(reg));
        assertEq(address(votes.token()), address(usdg));
        assertEq(votes.LOCK(), LOCK);
        assertTrue(reg.slasher(address(votes)));
        assertEq(adj.bellOn(m), false);
    }

    function test_onlyVotesAttests() public {
        vm.expectRevert(ISeerNet.NotNetVotes.selector);
        adj.attestNet(m, 1, bytes32(0));
    }

    // ─── openNet ───────────────────────────────────────────────────

    function test_open_approvePullsBounty() public {
        _open(BOUNTY);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.state, uint8(ISeerNet.NetState.VOTING));
        assertEq(n.creator, CREATOR);
        assertEq(n.bounty, BOUNTY);
        assertEq(n.collected, BOUNTY);
        assertEq(n.roundStart, DEADLINE);
        assertEq(n.resolveAfter, DEADLINE);
        assertEq(n.questionHash, keccak256(bytes(SQF)));
        assertEq(n.resolutionSpecHash, SPEC);
        assertEq(usdg.balanceOf(address(votes)), BOUNTY);
    }

    function test_open_zeroBounty() public {
        _open(0);
        assertEq(votes.netMarket(m).state, uint8(ISeerNet.NetState.VOTING));
    }

    function test_open_rules() public {
        // not the creator (approve path)
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.NotCreator.selector);
        votes.openNet(m, _cfg(0, BOUNTY), 0, "");
        // wrong question bytes
        ISeerNet.NetConfig memory c = _cfg(0, BOUNTY);
        c.question = bytes("other");
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadQuestion.selector);
        votes.openNet(m, c, 0, "");
        // resolveAfter before the deadline, or too late
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadTimes.selector);
        votes.openNet(m, _cfg(DEADLINE - 1, BOUNTY), 0, "");
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadTimes.selector);
        votes.openNet(m, _cfg(DEADLINE + 3 days + 1, BOUNTY), 0, "");
        // unknown payment kind
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadPayment.selector);
        votes.openNet(m, _cfg(0, BOUNTY), 3, "");
        // a market this adjudicator does not know
        address unknown = address(new NetMockMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, BUF));
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.NotOpenable.selector);
        votes.openNet(unknown, _cfg(0, 0), 0, "");
        // once only
        _open(BOUNTY);
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.NotOpenable.selector);
        votes.openNet(m, _cfg(0, BOUNTY), 0, "");
    }

    function test_open_notAtOrAfterDeadline() public {
        vm.warp(DEADLINE);
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.openNet(m, _cfg(0, BOUNTY), 0, "");
    }

    function _text(uint256 len) internal pure returns (string memory) {
        bytes memory b = new bytes(len);
        for (uint256 i; i < len; ++i) b[i] = "a";
        return string(b);
    }

    /// MAX_QUESTION: 8139 bytes open, 8140 bytes do not.
    function test_open_questionCap() public {
        for (uint256 len = 8139; len <= 8140; ++len) {
            string memory q = _text(len);
            NetMockMarket mk = new NetMockMarket(address(this), address(adj), CREATOR, q, DEADLINE, BUF);
            adj.configureMarket(
                address(mk), abi.encode(CREATOR, DEADLINE, abi.encode(q, uint64(1), FROM, FROM, uint16(5), uint16(3)))
            );
            ISeerNet.NetConfig memory c = _cfg(0, 0);
            c.question = bytes(q);
            vm.prank(CREATOR);
            if (len == 8140) vm.expectRevert(ISeerNet.BadQuestion.selector);
            votes.openNet(address(mk), c, 0, "");
        }
    }

    /// The question bytes are emitted once, in NetOpened.
    function test_open_emitsQuestion() public {
        vm.expectEmit(address(votes));
        emit ISeerNet.NetOpened(m, keccak256(bytes(SQF)), SPEC, DEADLINE, BOUNTY, bytes(SQF));
        _open(BOUNTY);
    }

    // ─── clarifications ────────────────────────────────────────────

    function test_clarify_rules() public {
        _open(0);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.NotCreator.selector);
        votes.postClarification(m, keccak256("t"), "ipfs://c");

        bytes32 before = votes.commitHashOf(agents[0], m, YES, EV, bytes32(0));
        vm.prank(CREATOR);
        votes.postClarification(m, keccak256("t0"), "ipfs://c0");
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.clarifications, 1);
        assertEq(n.clarificationsRoot, keccak256(abi.encode(bytes32(0), uint8(0), keccak256("t0"))));
        // The root is in every commit hash.
        assertTrue(before != votes.commitHashOf(agents[0], m, YES, EV, bytes32(0)));

        for (uint256 i = 1; i < 8; ++i) {
            vm.prank(CREATOR);
            votes.postClarification(m, keccak256(abi.encode(i)), "");
        }
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.ClarificationsClosed.selector);
        votes.postClarification(m, keccak256("9"), "");
    }

    function test_clarify_closedAtDeadline() public {
        _open(0);
        vm.warp(DEADLINE);
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.ClarificationsClosed.selector);
        votes.postClarification(m, keccak256("t"), "");
    }

    // ─── commit ────────────────────────────────────────────────────

    function test_commit_phaseEdges() public {
        _open(BOUNTY);
        bytes32 h = votes.commitHashOf(agents[0], m, YES, EV, _salt(agents[0]));
        vm.warp(DEADLINE - 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        vm.warp(DEADLINE + COMMIT);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        vm.warp(DEADLINE + COMMIT - 1);
        vm.prank(agents[0]);
        votes.commitVote(m, h);
        assertEq(_free(agents[0]), MIN - LOCK);
        assertEq(reg.lockedBy(address(votes), agents[0]), LOCK);
    }

    function test_commit_duplicateAndZero() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[0], YES);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.AlreadyCommitted.selector);
        votes.commitVote(m, keccak256("x"));
        vm.prank(agents[1]);
        vm.expectRevert(ISeerNet.NoCommit.selector);
        votes.commitVote(m, bytes32(0));
    }

    function test_commit_notOpenedMarket() public {
        vm.warp(DEADLINE);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("x"));
    }

    function test_commit_ineligible() public {
        _open(BOUNTY);
        // joins too late for seniority (1 day before the deadline)
        address late = makeAddr("late");
        vm.warp(DEADLINE - 1 hours);
        _mint(late, MIN);
        vm.startPrank(late);
        usdg.approve(address(reg), type(uint256).max);
        reg.join(MIN, 0, "");
        vm.stopPrank();
        vm.warp(DEADLINE);
        vm.prank(late);
        vm.expectRevert(ISeerNet.NotEligible.selector);
        votes.commitVote(m, keccak256("x"));
        // not an agent at all
        vm.prank(STRANGER);
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
        votes.commitVote(m, keccak256("x"));
        // exiting
        vm.prank(agents[0]);
        reg.requestExit();
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.NotEligible.selector);
        votes.commitVote(m, keccak256("x"));
    }

    /// The operator votes for the owner; the vote and the lock are the owner's.
    function test_commit_byOperator() public {
        address op = makeAddr("op");
        vm.prank(agents[0]);
        reg.setOperator(op);
        vm.prank(op);
        reg.acceptOperator(agents[0]);
        _open(BOUNTY);
        vm.warp(DEADLINE);
        bytes32 h = votes.commitHashOf(agents[0], m, YES, EV, bytes32("s"));
        vm.prank(op);
        votes.commitVote(m, h);
        assertEq(votes.voteOf(m, agents[0]).commitHash, h);
        assertEq(reg.lockedBy(address(votes), agents[0]), LOCK);
        // the owner itself may reveal
        vm.warp(DEADLINE + COMMIT);
        vm.prank(agents[0]);
        votes.revealVote(m, YES, EV, bytes32("s"), "");
        assertEq(votes.voteOf(m, agents[0]).outcome, YES);
    }

    /// No commit once an IMD answer is attested (phase not ACTIVE).
    function test_commit_closedAfterImd() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("x"));
    }

    // ─── reveal ────────────────────────────────────────────────────

    function test_reveal_rules() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[0], YES);
        // too early
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.revealVote(m, YES, EV, _salt(agents[0]), "");
        vm.warp(DEADLINE + COMMIT);
        // wrong salt, wrong outcome, wrong evidence
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.BadReveal.selector);
        votes.revealVote(m, YES, EV, bytes32("bad"), "");
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.BadReveal.selector);
        votes.revealVote(m, NO, EV, _salt(agents[0]), "");
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.BadReveal.selector);
        votes.revealVote(m, YES, bytes32("x"), _salt(agents[0]), "");
        // not an Outcome
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.OutcomeNotAllowed.selector);
        votes.revealVote(m, 0, EV, _salt(agents[0]), "");
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.OutcomeNotAllowed.selector);
        votes.revealVote(m, 5, EV, _salt(agents[0]), "");
        // no commit
        vm.prank(agents[1]);
        vm.expectRevert(ISeerNet.NoCommit.selector);
        votes.revealVote(m, YES, EV, _salt(agents[1]), "");
        // good, then not twice
        vm.expectEmit(address(votes));
        emit ISeerNet.EvidenceSubmitted(m, agents[0], EV, "ipfs://ev");
        _reveal(agents[0], YES);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.NoCommit.selector);
        votes.revealVote(m, YES, EV, _salt(agents[0]), "");
    }

    function test_reveal_lateFails() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[1], YES);
        vm.warp(DEADLINE + COMMIT + REVEAL);
        vm.prank(agents[1]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.revealVote(m, YES, EV, _salt(agents[1]), "");
    }

    /// The commit hash binds this contract, the chain and the market.
    function test_commitHash_binding() public {
        _open(0);
        bytes32 h = votes.commitHashOf(agents[0], m, YES, EV, bytes32("s"));
        assertEq(
            h,
            keccak256(abi.encode(agents[0], address(votes), block.chainid, m, keccak256(bytes(SQF)), bytes32(0), YES, EV, bytes32("s")))
        );
        vm.chainId(999);
        assertTrue(h != votes.commitHashOf(agents[0], m, YES, EV, bytes32("s")));
    }

    // ─── finalize and tally ────────────────────────────────────────

    function test_finalize_supermajorityAttests() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, NO));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        IAdjudicator.MarketState memory st = adj.getMarketState(m);
        assertEq(st.phase, 3);
        assertEq(st.outcome, 1);
        assertEq(st.vetoEndsAt, block.timestamp + NET_VETO);
        assertEq(adj.answerRankOf(m), 0);
        (uint8 s, uint8 o,) = adj.netAnswerOf(m);
        assertEq(s, 1);
        assertEq(o, 1);
        // settle after the window
        vm.warp(st.vetoEndsAt - 1);
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        _settle();
        assertTrue(ITruthMarket(m).isSettled());
        assertEq(ITruthMarket(m).winningOutcome(), 1);
    }

    function test_finalize_noMarketOutcomeNo() public {
        _open(BOUNTY);
        _round(_outs(NO, NO, NO));
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 0);
        _round0Invalid();
    }

    function _round0Invalid() internal {
        // a second network answer is impossible
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.finalize(m);
    }

    function test_finalize_invalidOutcome() public {
        _open(BOUNTY);
        _round(_outs(INVALID, INVALID, YES));
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 2);
        assertEq(votes.netMarket(m).netOutcome, INVALID);
    }

    function test_finalize_tooEarlyCall() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + COMMIT + REVEAL - 1);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.finalize(m);
    }

    /// Below quorum (2 reveals): no network answer, the market stays ACTIVE, and the
    /// V4 IMD path works.
    function test_finalize_belowQuorum() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, 0));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        assertEq(adj.getPhase(m), 1);
        _imd(STRANGER, "c-1", 0);
        _settle();
        assertEq(ITruthMarket(m).winningOutcome(), 0);
    }

    /// A split vote stays ACTIVE; an IMD commit then works.
    function test_finalize_splitGoesToImd() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, NO, NO, INVALID));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        assertEq(adj.getPhase(m), 1);
        _imd(CREATOR, "c-1", 1);
        assertEq(adj.getPhase(m), 3);
    }

    /// 3 of 5 is below 2/3 (9 < 10); 4 of 5 is above.
    function test_finalize_supermajorityEdge() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, YES, NO, NO));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
    }

    function test_finalize_fourOfFive() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, YES, YES, NO));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
    }

    /// An IMD answer attested first blocks finalize.
    function test_finalize_imdFirstBlocks() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[0], YES);
        _commit(agents[1], YES);
        _commit(agents[2], YES);
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 0);
        vm.warp(DEADLINE + COMMIT);
        _reveal(agents[0], YES);
        _reveal(agents[1], YES);
        _reveal(agents[2], YES);
        vm.warp(DEADLINE + COMMIT + REVEAL);
        vm.expectRevert(ISeerNet.ImdFirst.selector);
        votes.finalize(m);
    }

    // ─── IMD override and veto ─────────────────────────────────────

    /// In the NET_VETO window anyone commits an IMD request (the hook opens it) and
    /// its answer replaces the network answer.
    function test_override_differentOutcome() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        assertTrue(adj.mayCommit(m, STRANGER));
        _imd(STRANGER, "c-1", 0);
        (uint8 s,, bool over) = adj.netAnswerOf(m);
        assertEq(s, 2);
        assertTrue(over);
        assertEq(_state(), uint8(ISeerNet.NetState.REPLACED));
        assertEq(adj.getMarketState(m).vetoEndsAt, block.timestamp + VETO);
        _settle();
        assertEq(ITruthMarket(m).winningOutcome(), 0);
    }

    function test_override_sameOutcome() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _imd(STRANGER, "c-1", 1);
        (uint8 s,, bool over) = adj.netAnswerOf(m);
        assertEq(s, 2);
        assertFalse(over);
    }

    /// After the window, no commit and no relay.
    function test_override_closedAfterWindow() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        vm.prank(STRANGER);
        adj.commitRequest(m, "c-1");
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        assertFalse(adj.mayCommit(m, STRANGER));
        vm.prank(STRANGER);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        adj.commitRequest(m, "c-2");
        bytes memory p = _proof("c-1", 0, uint64(block.timestamp) - 10);
        vm.expectRevert(IAdjudicator.VetoWindowClosed.selector);
        adj.relayCommitted(m, p);
    }

    /// A guardian veto of the network answer goes back to ACTIVE; IMD goes on.
    function test_guardianVeto_backToImd() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        bytes32 dh = adj.getMarketState(m).dataHash;
        vm.prank(GUARD);
        adj.disputeAnswer(m, dh);
        assertEq(adj.getPhase(m), 1);
        assertEq(_state(), uint8(ISeerNet.NetState.VETOED));
        // a later IMD answer is final when vetoed (V4), but here it settles
        _imd(CREATOR, "c-1", 0);
        _settle();
        assertEq(ITruthMarket(m).winningOutcome(), 0);
    }

    /// A veto of an IMD answer that replaced the network answer is final (V4).
    function test_guardianVeto_ofImdAnswerIsFinal() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _imd(STRANGER, "c-1", 0);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5);
    }

    // ─── TOO_EARLY ─────────────────────────────────────────────────

    function _openLate() internal {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(DEADLINE + 2 days, BOUNTY), 0, "");
    }

    /// Round 0 starts at resolveAfter. A TOO_EARLY supermajority opens a new round;
    /// old voters vote again on their lock; a missed reveal bars the agent.
    function test_tooEarly_reopens() public {
        _openLate();
        uint64 ra = DEADLINE + 2 days;
        assertEq(votes.netMarket(m).roundStart, ra);
        vm.warp(ra);
        for (uint256 i; i < 3; ++i) _commit(agents[i], TOO_EARLY);
        _commit(agents[3], INVALID);
        vm.warp(ra + COMMIT);
        for (uint256 i; i < 3; ++i) _reveal(agents[i], TOO_EARLY);
        vm.warp(ra + COMMIT + REVEAL);
        votes.finalize(m);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.round, 1);
        assertEq(n.roundStart, block.timestamp);
        assertEq(n.revealed, 0);
        assertEq(n.state, uint8(ISeerNet.NetState.VOTING));
        assertEq(adj.getPhase(m), 1);
        // agent 3 missed its reveal: barred from the next round
        vm.prank(agents[3]);
        vm.expectRevert(ISeerNet.MissedReveal.selector);
        votes.commitVote(m, keccak256("x"));
        // the others vote again with the same lock
        _commit(agents[0], TOO_EARLY);
        assertEq(reg.lockedBy(address(votes), agents[0]), LOCK);
        (address[] memory ca,, uint8[] memory rounds) = lens.getCommits(m);
        assertEq(ca.length, 4);
        assertEq(rounds[0], 1);
        assertEq(rounds[1], 0);
    }

    /// After MAX_ROUND reopens, a TOO_EARLY supermajority gives INVALID, and only
    /// after resolveAfter.
    function test_tooEarly_capGivesInvalid() public {
        uint64 ra = DEADLINE + 1 days;
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(ra, BOUNTY), 0, "");
        for (uint256 r; r < 3; ++r) {
            _round(_outs(TOO_EARLY, TOO_EARLY, TOO_EARLY));
            votes.finalize(m);
        }
        assertEq(votes.netMarket(m).round, 2);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        assertEq(votes.netMarket(m).netOutcome, INVALID);
        assertEq(adj.getMarketState(m).outcome, 2);
        assertGe(block.timestamp, ra + 3 * (COMMIT + REVEAL));
        // the whole timeline fits before the market timeout
        _settle();
        assertLt(block.timestamp, DEADLINE + BUF);
        assertEq(ITruthMarket(m).winningOutcome(), 2);
        // TOO_EARLY voters: unlocked, no pay, no strike
        votes.claim(m, agents[0]);
        assertEq(_free(agents[0]), MIN);
        assertEq(reg.strikesInWindow(agents[0]), 0);
    }

    /// Time rule: before resolveAfter no vote can be committed, so no YES or NO (and
    /// no INVALID) can win before it. From resolveAfter on, all four are allowed.
    function test_timeRule_noVoteBeforeResolveAfter() public {
        uint64 ra = DEADLINE + 3 days;
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(ra, BOUNTY), 0, "");
        assertEq(votes.netMarket(m).roundStart, ra);
        vm.warp(DEADLINE);
        bytes32 h = votes.commitHashOf(agents[0], m, YES, EV, _salt(agents[0]));
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        vm.warp(ra - 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _settle();
        assertGe(block.timestamp, ra);
        assertEq(ITruthMarket(m).winningOutcome(), 1);
    }

    /// From resolveAfter on, TOO_EARLY is still allowed (the result may not be
    /// public yet).
    function test_tooEarly_allowedAfterResolveAfter() public {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(DEADLINE + 10 hours, BOUNTY), 0, "");
        _round(_outs(TOO_EARLY, TOO_EARLY, TOO_EARLY));
        votes.finalize(m);
        assertEq(votes.netMarket(m).round, 1);
    }

    /// openNet refuses a resolveAfter whose first round cannot end before the
    /// network limit.
    function test_open_resolveAfterMustFit() public {
        uint256 lim = adj.netLimit(m);
        // With a short buffer, deadline + 3 days + ROUND passes the limit.
        address mk = address(new NetMockMarket(address(this), address(adj), CREATOR, SQF, DEADLINE, 4 days));
        adj.configureMarket(
            mk, abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)))
        );
        uint256 lim2 = adj.netLimit(mk);
        assertLt(lim2, lim);
        uint64 bad = uint64(lim2 - (COMMIT + REVEAL));
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadTimes.selector);
        votes.openNet(mk, _cfg(bad, 0), 0, "");
        vm.prank(CREATOR);
        votes.openNet(mk, _cfg(bad - 1, 0), 0, "");
    }

    // ─── leak ──────────────────────────────────────────────────────

    function test_leak_slashesAndPaysReporter() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[0], YES);
        vm.prank(STRANGER);
        votes.reportLeak(m, agents[0], YES, EV, _salt(agents[0]));
        assertEq(usdg.balanceOf(STRANGER), LOCK / 2);
        assertEq(reg.lockedBy(address(votes), agents[0]), 0);
        assertEq(_free(agents[0]), MIN - LOCK);
        assertEq(reg.strikesInWindow(agents[0]), 1);
        assertEq(votes.netMarket(m).collected, BOUNTY + LOCK / 2);
        // barred from this market
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.Barred.selector);
        votes.commitVote(m, keccak256("x"));
        // a wrong secret is not a proof
        _commit(agents[1], YES);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.BadReveal.selector);
        votes.reportLeak(m, agents[1], NO, EV, _salt(agents[1]));
        // not after the commit phase
        vm.warp(DEADLINE + COMMIT);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.reportLeak(m, agents[1], YES, EV, _salt(agents[1]));
    }

    // ─── claims ────────────────────────────────────────────────────

    /// Winners share the bounty; the minority is unlocked with a strike and no
    /// slash; a missed reveal is slashed into the pool; winners take that later.
    function test_claim_allCases() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[4], YES); // will not reveal
        _round(_outs(YES, YES, NO));
        votes.finalize(m);
        _settle();

        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        votes.claim(m, agents[5]);

        votes.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), BOUNTY / 2);
        assertEq(_free(agents[0]), MIN);
        (uint32 v, uint32 w,) = reg.trackRecord(agents[0]);
        assertEq(v, 1);
        assertEq(w, 1);

        votes.claim(m, agents[2]); // minority
        assertEq(usdg.balanceOf(agents[2]), 0);
        assertEq(_free(agents[2]), MIN);
        assertEq(reg.strikesInWindow(agents[2]), 1);

        votes.claim(m, agents[4]); // missed reveal
        (uint96 stake4,,,,,,,) = reg.agents(agents[4]);
        assertEq(stake4, MIN - LOCK);
        assertEq(reg.strikesInWindow(agents[4]), 1);
        assertEq(votes.netMarket(m).collected, BOUNTY + LOCK);

        votes.claim(m, agents[1]);
        assertEq(usdg.balanceOf(agents[1]), (BOUNTY + LOCK) / 2);
        // agent 0 takes its share of the slash
        votes.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), (BOUNTY + LOCK) / 2);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        votes.claim(m, agents[0]);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.paid, n.collected);
        assertEq(usdg.balanceOf(address(votes)), 0);
    }

    function test_claim_notBeforeFinal() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        votes.claim(m, agents[0]);
    }

    /// A market settled by IMD before the reveal phase: claims wait for the reveal
    /// phase to end, so nobody is slashed for a reveal they still could make.
    function test_claim_waitsForReveal() public {
        _open(BOUNTY);
        vm.warp(DEADLINE);
        _commit(agents[0], NO);
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 0);
        _settle();
        vm.expectRevert(ISeerNet.NotFinal.selector);
        votes.claim(m, agents[0]);
        vm.warp(DEADLINE + COMMIT);
        _reveal(agents[0], NO);
        vm.warp(DEADLINE + COMMIT + REVEAL);
        votes.claim(m, agents[0]);
        // the only voter of the final outcome takes the bounty
        assertEq(usdg.balanceOf(agents[0]), BOUNTY);
    }

    /// IMD replaced the network answer: voters of the IMD outcome win.
    function test_claim_afterOverride() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, YES, NO, 0));
        votes.finalize(m);
        _imd(STRANGER, "c-1", 0);
        _settle();
        votes.claim(m, agents[3]);
        assertEq(usdg.balanceOf(agents[3]), BOUNTY);
        // The YES majority was reversed by the IMD override: its locks are slashed
        // by the claim itself (half to the IMD committer, half to the winners).
        votes.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), 0);
        assertEq(reg.strikesInWindow(agents[0]), 1);
        assertEq(_free(agents[0]), MIN - LOCK);
        votes.claim(m, agents[3]);
        assertEq(usdg.balanceOf(agents[3]), BOUNTY + LOCK / 2);
        votes.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), LOCK / 2);
    }

    /// Timeout: no winner; everyone is unlocked; the creator reclaims at once.
    function test_claim_timeoutNoWinner() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, NO));
        votes.finalize(m);
        vm.prank(GUARD);
        adj.dispute(m); // back to ACTIVE; nobody pays IMD
        vm.warp(DEADLINE + BUF);
        NetMockMarket(m).invalidate();
        assertEq(lens.resultFor(m), bytes32(type(uint256).max));
        votes.claim(m, agents[0]);
        votes.claim(m, agents[2]);
        assertEq(usdg.balanceOf(agents[0]), 0);
        assertEq(reg.strikesInWindow(agents[2]), 0);
        assertEq(_free(agents[0]), MIN);
        uint256 before = usdg.balanceOf(CREATOR);
        votes.reclaimBounty(m);
        assertEq(usdg.balanceOf(CREATOR), before + BOUNTY);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        votes.reclaimBounty(m);
    }

    // ─── reclaim ───────────────────────────────────────────────────

    function test_reclaim_rules() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _settle();
        // winners exist: not before the bound
        vm.expectRevert(ISeerNet.NotFinal.selector);
        votes.reclaimBounty(m);
        votes.claim(m, agents[0]);
        vm.warp(votes.reclaimAt(m));
        uint256 left = BOUNTY - BOUNTY / 3;
        uint256 before = usdg.balanceOf(CREATOR);
        vm.prank(STRANGER);
        votes.reclaimBounty(m);
        assertEq(usdg.balanceOf(CREATOR), before + left);
        // a late winner still gets its lock back, with no pay
        votes.claim(m, agents[1]);
        assertEq(usdg.balanceOf(agents[1]), 0);
        assertEq(_free(agents[1]), MIN);
    }

    function test_reclaim_noVotes() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 1);
        _settle();
        vm.warp(DEADLINE + COMMIT + REVEAL);
        votes.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(votes)), 0);
    }

    function test_reclaim_notNet() public {
        vm.expectRevert(ISeerNet.NotNetMarket.selector);
        votes.reclaimBounty(m);
    }

    // ─── V4 path of a market with no network ───────────────────────

    function test_plainMarketActsAsV4() public {
        vm.warp(DEADLINE + 60);
        vm.prank(STRANGER);
        vm.expectRevert(IAdjudicator.NotResolver.selector);
        adj.commitRequest(m, "s-1");
        _imd(CREATOR, "c-1", 1);
        assertEq(adj.answerRankOf(m), 1);
        // V4: commits close once a committed answer is attested
        vm.prank(CREATOR);
        vm.expectRevert(SeerIMDAdjudicatorV4.NotCommittable.selector);
        adj.commitRequest(m, "c-2");
        // V4: a veto of a committed answer is final
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getPhase(m), 5);
    }

    // ─── reads ─────────────────────────────────────────────────────

    function test_reads() public {
        _open(BOUNTY);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        lens.resultFor(m);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        lens.getExpectedPayouts(m);
        assertFalse(lens.isFinalized(m));
        _round(_outs5(YES, YES, YES, NO, 0));
        votes.finalize(m);
        assertFalse(lens.ready(m));
        vm.warp(adj.getMarketState(m).vetoEndsAt);
        assertTrue(lens.ready(m));
        adj.settle(m);
        assertTrue(lens.isFinalized(m));
        assertEq(lens.resultFor(m), bytes32(uint256(1)));
        uint256[] memory p = lens.getExpectedPayouts(m);
        assertEq(p[0], 1);
        assertEq(p[1], 0);
        bytes32 qh = keccak256(bytes(SQF));
        assertEq(lens.getFinalAnswerIfMatches(m, qh, 3, 3 * LOCK), bytes32(uint256(1)));
        vm.expectRevert(ISeerNet.TooFewVotes.selector);
        lens.getFinalAnswerIfMatches(m, qh, 4, 0);
        vm.expectRevert(ISeerNet.QuestionMismatch.selector);
        lens.getFinalAnswerIfMatches(m, bytes32(0), 0, 0);
        (bytes32 q, bytes32 spec,, uint64 ra, address cr, uint96 b) = lens.getQuestion(m);
        assertEq(q, qh);
        assertEq(spec, SPEC);
        assertEq(ra, DEADLINE);
        assertEq(cr, CREATOR);
        assertEq(b, BOUNTY);
        (bool fin, bytes32 res, uint8 st, uint8 round, uint8 no, uint16 rv, uint16[5] memory t) =
            lens.getResolution(m);
        assertTrue(fin);
        assertEq(res, bytes32(uint256(1)));
        assertEq(st, uint8(ISeerNet.NetState.ATTESTED));
        assertEq(round, 0);
        assertEq(no, YES);
        assertEq(rv, 4);
        assertEq(t[YES], 3);
        assertEq(t[NO], 1);
        (address[] memory ca, bytes32[] memory ch,) = lens.getCommits(m);
        assertEq(ca.length, 4);
        assertEq(ch[0], votes.voteOf(m, agents[0]).commitHash);
        (address[] memory ra2, uint8[] memory ro) = lens.getReveals(m);
        assertEq(ra2.length, 4);
        assertEq(ro[3], NO);
        assertEq(adj.resultFor(m), lens.resultFor(m));
    }

    function test_reads_payoutVectors() public {
        _open(0);
        _round(_outs(NO, NO, NO));
        votes.finalize(m);
        _settle();
        uint256[] memory p = lens.getExpectedPayouts(m);
        assertEq(p[0], 0);
        assertEq(p[1], 1);
        assertEq(lens.resultFor(m), bytes32(0));
    }

    // ─── timeline ──────────────────────────────────────────────────

    /// The network path fits node A's 7-day buffer, with the V4 settle margin, even
    /// after the most reopens.
    function test_timeline_fits() public view {
        uint256 worst = uint256(DEADLINE) + 3 * (COMMIT + REVEAL) + NET_VETO + adj.SETTLE_MARGIN();
        assertLt(worst, uint256(DEADLINE) + BUF);
        assertEq(adj.netLimit(m), uint256(DEADLINE) + BUF - NET_VETO - adj.SETTLE_MARGIN());
        assertEq(votes.ROUND(), COMMIT + REVEAL);
    }

    // ─── fuzz ──────────────────────────────────────────────────────

    /// Any 5 votes: the tally rule holds, and claims pay at most the bounty plus
    /// slashes, with every lock released.
    function testFuzz_tallyAndClaims(uint8[5] memory raw, bool imdOverride) public {
        _open(BOUNTY);
        uint8[] memory outs = new uint8[](5);
        uint16[5] memory c;
        uint256 revealed;
        for (uint256 i; i < 5; ++i) {
            outs[i] = raw[i] % 4; // 0 = no vote, else YES, NO, INVALID
            if (outs[i] != 0) {
                c[outs[i]]++;
                revealed++;
            }
        }
        _round(outs);
        votes.finalize(m);
        uint256 top;
        for (uint8 o = 1; o < 4; ++o) {
            if (c[o] > top) top = c[o];
        }
        bool agree = revealed >= 3 && top * 3 >= revealed * 2;
        assertEq(_state(), agree ? uint8(ISeerNet.NetState.ATTESTED) : uint8(ISeerNet.NetState.NO_AGREEMENT));
        if (!agree || imdOverride) _imd(STRANGER, "c-1", 1);
        _settle();
        for (uint256 i; i < 5; ++i) {
            if (outs[i] != 0) votes.claim(m, agents[i]);
            assertEq(reg.lockedBy(address(votes), agents[i]), 0);
        }
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertLe(n.paid, n.collected);
        assertEq(
            usdg.balanceOf(address(votes)), n.collected - n.paid + n.reward - n.rewardPaid
        );
    }
}
