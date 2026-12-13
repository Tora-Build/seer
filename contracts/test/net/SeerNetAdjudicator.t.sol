// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase, NetMockMarket} from "test/net/NetBase.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {MockPanel} from "test/net/Mocks.sol";

/// @notice net-2 and net-3 with seats: open, clarifications, the draw, commit-reveal,
///         leak, the seat tally, the V4 IMD path as backup and override, claims,
///         reclaim and the reads. Each voter holds SEATS (2) seats (NetBase).
contract SeerNetAdjudicatorTest is NetBase {
    // ─── identity and setup ────────────────────────────────────────

    function test_identity() public view {
        assertEq(adj.adjudicatorType(), "seer-net");
        assertEq(adj.version(), 1);
        assertEq(address(votes.adjudicator()), address(adj));
        assertEq(address(votes.registry()), address(reg));
        assertEq(address(votes.panel()), address(panel));
        assertEq(address(votes.payouts()), address(payouts));
        assertEq(address(adj.panel()), address(panel));
        assertEq(address(adj.payouts()), address(payouts));
        assertEq(address(payouts.token()), address(usdg));
        assertEq(address(payouts.votes()), address(votes));
        assertEq(address(payouts.adjudicator()), address(adj));
        assertEq(votes.LOCK(), LOCK);
        assertEq(votes.K(), 7);
        assertEq(votes.REVOTE_K(), 15);
        assertEq(votes.MIN_SEATS(), 5);
        assertEq(votes.MIN_RESEATS(), 11);
        assertEq(votes.PANEL_LAG(), 70 minutes);
        assertTrue(reg.slasher(address(payouts)));
        assertFalse(reg.slasher(address(votes)));
        assertEq(reg.panel(), address(panel));
        assertEq(adj.bellOn(m), false);
    }

    /// Each bind is one time and checks its partner.
    function test_binds() public {
        vm.expectRevert(ISeerNetPayouts.AlreadyBound.selector);
        payouts.bindVotes(address(votes));
        SeerNetPayouts p2 = new SeerNetPayouts(reg);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNetPayouts.NotDeployer.selector);
        p2.bindVotes(address(votes));
        vm.expectRevert(ISeerNet.BadConfig.selector); // votes uses another payouts
        p2.bindVotes(address(votes));
        vm.expectRevert(ISeerAgentRegistry.AlreadyBound.selector);
        reg.bindSlashers(new address[](1), address(panel));
        // Only the bound votes may call the payouts.
        vm.expectRevert(ISeerNet.NotVotes.selector);
        payouts.strike(agents[0]);
        vm.expectRevert(ISeerNet.NotPayouts.selector);
        votes.judge(m, agents[0], 1);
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
        assertEq(payouts.moneyOf(m).bounty, BOUNTY);
        assertEq(payouts.moneyOf(m).collected, BOUNTY);
        assertEq(n.roundStart, 0);
        assertEq(n.drawAt, DEADLINE); // DEADLINE is a whole hour
        assertEq(n.drawnAt, 0);
        assertEq(n.k, 7);
        assertEq(n.resolveAfter, DEADLINE);
        assertEq(n.questionHash, keccak256(bytes(SQF)));
        assertEq(n.resolutionSpecHash, SPEC);
        assertEq(usdg.balanceOf(address(payouts)), BOUNTY);
        assertEq(usdg.balanceOf(address(votes)), 0);
        assertEq(panel.pending(DEADLINE), 1);
    }

    /// The first draw is at the first whole hour at or after resolveAfter.
    function test_open_drawAtNextSlot() public {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(DEADLINE + 90 minutes, 0), 0, "");
        assertEq(votes.netMarket(m).drawAt, DEADLINE + 2 hours);
        assertEq(panel.pending(DEADLINE + 2 hours), 1);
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
        // Not drawn yet: no commit.
        vm.warp(DEADLINE + 60);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        _drawFor(_first(3));
        // The lock is taken at the draw: seats * LOCK.
        assertEq(_free(agents[0]), STAKE - 2 * LOCK);
        assertEq(reg.lockedBy(address(payouts), agents[0]), 2 * LOCK);
        assertEq(payouts.positionOf(m, agents[0]).held, 2 * LOCK);
        uint64 start = votes.netMarket(m).roundStart;
        assertEq(start, DEADLINE + 60);
        vm.warp(start + COMMIT);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, h);
        vm.warp(start + COMMIT - 1);
        vm.prank(agents[0]);
        votes.commitVote(m, h);
        assertEq(votes.voteOf(m, agents[0]).seats, 2);
        assertEq(_free(agents[0]), STAKE - 2 * LOCK);
    }

    function test_commit_duplicateAndZero() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _commit(agents[0], YES);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.AlreadyCommitted.selector);
        votes.commitVote(m, keccak256("x"));
        vm.prank(agents[1]);
        vm.expectRevert(ISeerNet.NoCommit.selector);
        votes.commitVote(m, bytes32(0));
    }

    function test_commit_notOpenedMarket() public {
        vm.warp(DEADLINE + 60);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("x"));
    }

    /// Only a seated owner commits. The panel decides who sits (seniority, exit,
    /// cool-off and free stake are SeerNetPanel's checks; see SeerNetPanel.t.sol).
    function test_commit_needsSeat() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        vm.prank(agents[4]);
        vm.expectRevert(ISeerNet.NotSeated.selector);
        votes.commitVote(m, keccak256("x"));
        // not an agent at all
        vm.prank(STRANGER);
        vm.expectRevert(ISeerAgentRegistry.NotAgent.selector);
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
        _drawFor(_first(3));
        bytes32 h = votes.commitHashOf(agents[0], m, YES, EV, bytes32("s"));
        vm.prank(op);
        votes.commitVote(m, h);
        assertEq(votes.voteOf(m, agents[0]).commitHash, h);
        assertEq(reg.lockedBy(address(payouts), agents[0]), 2 * LOCK);
        // the owner itself may reveal
        vm.warp(votes.netMarket(m).roundStart + COMMIT);
        vm.prank(agents[0]);
        votes.revealVote(m, YES, EV, bytes32("s"), "");
        assertEq(votes.voteOf(m, agents[0]).outcome, YES);
    }

    /// No commit once an IMD answer is attested (phase not ACTIVE).
    function test_commit_closedAfterImd() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _imd(CREATOR, "c-1", 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("x"));
    }

    // ─── reveal ────────────────────────────────────────────────────

    function test_reveal_rules() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _commit(agents[0], YES);
        // too early
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.revealVote(m, YES, EV, _salt(agents[0]), "");
        vm.warp(votes.netMarket(m).roundStart + COMMIT);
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
        // the tally counts seats
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.tally[YES], 2);
        assertEq(n.revealed, 2);
        assertEq(n.revealers, 1);
    }

    function test_reveal_lateFails() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _commit(agents[1], YES);
        vm.warp(votes.netMarket(m).roundStart + COMMIT + REVEAL);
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
        vm.warp(DEADLINE + 599); // the draw window is still open
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.finalize(m);
        _drawFor(_first(3));
        vm.warp(votes.netMarket(m).roundStart + COMMIT + REVEAL - 1);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.finalize(m);
    }

    /// Nobody draws in the window: no agreement, and the IMD path goes on. There is
    /// no fallback to one agent, one vote.
    function test_finalize_missedDraw() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + 600);
        vm.expectRevert(MockPanel.DrawClosed.selector);
        votes.draw(m, "");
        vm.expectEmit(address(votes));
        emit ISeerNet.DrawMissed(m, 0);
        vm.expectEmit(address(votes));
        emit ISeerNet.NetNoAgreement(m, 0, 0);
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        _imd(CREATOR, "c-1", 1);
        _settle();
        // nobody sat: the creator reclaims
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// A short draw (fewer than MIN_SEATS) ends the round at the draw: no lock.
    function test_draw_shortEndsRound() public {
        _open(BOUNTY);
        address[] memory who = _first(2);
        uint8[] memory s = new uint8[](2);
        (s[0], s[1]) = (2, 2); // 4 < 5
        _prepDraw(who, s);
        vm.expectEmit(address(votes));
        emit ISeerNet.NetNoAgreement(m, 0, 0);
        votes.draw(m, "");
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        assertEq(reg.lockedBy(address(payouts), agents[0]), 0);
        vm.expectRevert(ISeerNet.AlreadyDrawn.selector);
        votes.draw(m, "");
    }

    /// The draw rules: once per round, not before the window (the panel checks
    /// it), not on a market an IMD answer took first.
    function test_draw_rules() public {
        vm.expectRevert(ISeerNet.NotNetMarket.selector);
        votes.draw(m, "");
        _open(BOUNTY);
        vm.warp(DEADLINE + 59);
        panel.setPanel(_first(3), new uint8[](3));
        vm.expectRevert(MockPanel.DrawClosed.selector);
        votes.draw(m, "");
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 1);
        vm.expectRevert(ISeerNet.ImdFirst.selector);
        votes.draw(m, "");
    }

    /// The draw writes the round: seats, agents drawn, the commit start.
    function test_draw_recordsSeats() public {
        _open(BOUNTY);
        address[] memory who = _first(3);
        uint8[] memory s = new uint8[](3);
        (s[0], s[1], s[2]) = (4, 2, 1);
        _prepDraw(who, s);
        vm.expectEmit(address(votes));
        emit ISeerNet.PanelReady(m, 0, 7, 7, 3);
        votes.draw(m, "");
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.filled, 7);
        assertEq(n.agentsDrawn, 3);
        assertEq(n.drawnAt, block.timestamp);
        assertEq(n.roundStart, block.timestamp);
        assertEq(votes.voteOf(m, agents[0]).drawn, 4);
        assertEq(votes.voteOf(m, agents[0]).seated, 1);
        assertEq(reg.lockedBy(address(payouts), agents[0]), 4 * LOCK);
        assertEq(reg.lockedBy(address(payouts), agents[2]), LOCK);
        assertEq(votes.votersOf(m).length, 3);
    }

    /// Below the seat quorum (2 voters, 4 seats): no network answer, the market
    /// stays ACTIVE, and the V4 IMD path works.
    function test_finalize_belowQuorum() public {
        _open(BOUNTY);
        _drawFor(_first(3));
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

    /// 3 of 5 voters (6 of 10 seats) is below 2/3; 4 of 5 is above.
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
        _drawFor(_first(3));
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[0], YES);
        _commit(agents[1], YES);
        _commit(agents[2], YES);
        _imd(CREATOR, "c-1", 0);
        vm.warp(start + COMMIT);
        _reveal(agents[0], YES);
        _reveal(agents[1], YES);
        _reveal(agents[2], YES);
        vm.warp(start + COMMIT + REVEAL);
        vm.expectRevert(ISeerNet.ImdFirst.selector);
        votes.finalize(m);
    }

    /// Distinct revealers: at least min(3, owners drawn). One owner with 5 seats
    /// cannot answer alone while two others are drawn; alone on the panel, it can.
    function test_finalize_minDistinctRevealers() public {
        _open(BOUNTY);
        address m2 = _market();
        vm.prank(CREATOR);
        votes.openNet(m2, _cfg(0, 0), 0, "");
        address[] memory who = _first(3);
        uint8[] memory s = new uint8[](3);
        (s[0], s[1], s[2]) = (5, 1, 1);
        _drawSeats(who, s);
        // m2: agent 0 alone, 5 seats (same slot)
        address keep = m;
        m = m2;
        who = _first(1);
        s = new uint8[](1);
        s[0] = 5;
        _drawSeats(who, s);
        _commit(agents[0], YES);
        m = keep;
        _commit(agents[0], YES);
        vm.warp(votes.netMarket(m).roundStart + COMMIT);
        _reveal(agents[0], YES);
        m = m2;
        _reveal(agents[0], YES);
        m = keep;
        vm.warp(votes.netMarket(m).roundStart + COMMIT + REVEAL);
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        votes.finalize(m2);
        assertEq(votes.netMarket(m2).state, uint8(ISeerNet.NetState.ATTESTED));
    }

    /// Two owners drawn: both must reveal.
    function test_finalize_twoOwnersBothReveal() public {
        _open(BOUNTY);
        address[] memory who = _first(2);
        uint8[] memory s = new uint8[](2);
        (s[0], s[1]) = (6, 1);
        _drawSeats(who, s);
        _round(_outs(YES, 0, 0));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
    }

    /// The seat quorum edge: 5 revealed seats agree, 4 do not (one owner, 3 drawn).
    function test_finalize_seatQuorumEdge() public {
        _open(BOUNTY);
        address m2 = _market();
        vm.prank(CREATOR);
        votes.openNet(m2, _cfg(0, 0), 0, "");
        address[] memory who = _first(3);
        uint8[] memory s = new uint8[](3);
        (s[0], s[1], s[2]) = (3, 1, 1);
        _drawSeats(who, s);
        // m2, same slot: 4 seats in all, below MIN_SEATS; the draw ends the round.
        address keep = m;
        m = m2;
        (s[0], s[1], s[2]) = (2, 1, 1);
        _drawSeats(who, s);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        m = keep;
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        assertEq(votes.netMarket(m).revealed, 5);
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
        assertEq(votes.netMarket(m).drawAt, ra);
        _drawFor(_first(4));
        uint64 start = votes.netMarket(m).roundStart;
        assertEq(start, ra + 60);
        for (uint256 i; i < 3; ++i) _commit(agents[i], TOO_EARLY);
        _commit(agents[3], INVALID);
        vm.warp(start + COMMIT);
        for (uint256 i; i < 3; ++i) _reveal(agents[i], TOO_EARLY);
        vm.warp(start + COMMIT + REVEAL);
        vm.expectEmit(address(votes));
        emit ISeerNet.NetReopened(m, 1, uint64(start + COMMIT + REVEAL) / 3600 * 3600 + 3600);
        votes.finalize(m);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.round, 1);
        assertEq(n.base, 1);
        assertEq(n.drawAt % 3600, 0);
        assertGt(n.drawAt, block.timestamp);
        assertEq(n.drawnAt, 0);
        assertEq(n.revealed, 0);
        assertEq(n.revealers, 0);
        assertEq(n.state, uint8(ISeerNet.NetState.VOTING));
        assertEq(adj.getPhase(m), 1);
        assertEq(panel.pending(n.drawAt), 1);
        _drawFor(_first(4));
        // agent 3 missed its reveal: canSit is false, so the panel does not seat it
        assertFalse(votes.canSit(m, agents[3]));
        assertTrue(votes.canSit(m, agents[0]));
        assertEq(votes.netMarket(m).agentsDrawn, 3);
        vm.prank(agents[3]);
        vm.expectRevert(ISeerNet.NotSeated.selector);
        votes.commitVote(m, keccak256("x"));
        // the others vote again; the new round's seats add a new lock
        _commit(agents[0], TOO_EARLY);
        assertEq(reg.lockedBy(address(payouts), agents[0]), 4 * LOCK);
        (address[] memory ca,, uint8[] memory rounds, uint8[] memory seats) = lens.getCommits(m);
        assertEq(ca.length, 4);
        assertEq(rounds[0], 1);
        assertEq(rounds[1], 0);
        assertEq(seats[0], 2);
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
        assertGe(block.timestamp, ra + 3 * (COMMIT + REVEAL) + 2 * 3600);
        // the whole timeline fits before the market timeout
        _settle();
        assertLt(block.timestamp, DEADLINE + BUF);
        assertEq(ITruthMarket(m).winningOutcome(), 2);
        // TOO_EARLY voters: unlocked, no pay, no strike
        payouts.claim(m, agents[0]);
        assertEq(_free(agents[0]), STAKE);
        assertEq(reg.strikesInWindow(agents[0]), 0);
    }

    /// Time rule: before resolveAfter no vote can be committed, so no YES or NO (and
    /// no INVALID) can win before it. From resolveAfter on, all four are allowed.
    function test_timeRule_noVoteBeforeResolveAfter() public {
        uint64 ra = DEADLINE + 3 days;
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(ra, BOUNTY), 0, "");
        assertEq(votes.netMarket(m).drawAt, ra);
        vm.warp(ra - 1);
        panel.setPanel(_first(3), new uint8[](3));
        vm.expectRevert(MockPanel.DrawClosed.selector);
        votes.draw(m, "");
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
        assertEq(lim2 % 3600, 0);
        // The draw slot, its window and the round must end before the limit.
        uint64 good = uint64(lim2 - (COMMIT + REVEAL) - 3600);
        vm.prank(CREATOR);
        vm.expectRevert(ISeerNet.BadTimes.selector);
        votes.openNet(mk, _cfg(good + 1, 0), 0, "");
        vm.prank(CREATOR);
        votes.openNet(mk, _cfg(good, 0), 0, "");
    }

    // ─── leak ──────────────────────────────────────────────────────

    function test_leak_slashesAndPaysReporter() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _commit(agents[0], YES);
        vm.expectEmit(address(votes));
        emit ISeerNet.LeakReported(m, agents[0], STRANGER, LOCK);
        vm.prank(STRANGER);
        votes.reportLeak(m, agents[0], YES, EV, _salt(agents[0]));
        // per seat: 2 seats * LOCK slashed, half to the reporter
        assertEq(usdg.balanceOf(STRANGER), LOCK);
        assertEq(reg.lockedBy(address(payouts), agents[0]), 0);
        assertEq(_free(agents[0]), STAKE - 2 * LOCK);
        assertEq(reg.strikesInWindow(agents[0]), 1);
        assertEq(payouts.moneyOf(m).collected, BOUNTY + LOCK);
        assertFalse(votes.canSit(m, agents[0]));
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
        vm.warp(votes.netMarket(m).roundStart + COMMIT);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.reportLeak(m, agents[1], YES, EV, _salt(agents[1]));
    }

    // ─── claims ────────────────────────────────────────────────────

    /// Winners share the bounty per seat; the honest minority is unlocked with a
    /// lost vote, no slash and no strike; a missed reveal is slashed (its seats) into
    /// the pool with a strike; winners take that later.
    function test_claim_allCases() public {
        _open(BOUNTY);
        address[] memory who = new address[](4);
        (who[0], who[1], who[2], who[3]) = (agents[0], agents[1], agents[2], agents[4]);
        _drawFor(who);
        _commit(agents[4], YES); // will not reveal
        _round(_outs(YES, YES, NO));
        votes.finalize(m);
        _settle();

        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claim(m, agents[5]);

        vm.expectEmit(address(payouts));
        emit ISeerNet.Claimed(m, agents[0], BOUNTY / 2, 1, 2);
        payouts.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), BOUNTY / 2);
        assertEq(_free(agents[0]), STAKE);
        (uint32 v, uint32 w,) = reg.trackRecord(agents[0]);
        assertEq(v, 1);
        assertEq(w, 1);

        (, uint8 r2) = votes.resultOf(m, agents[2]);
        assertEq(r2, 2); // C_WRONG
        payouts.claim(m, agents[2]); // minority
        assertEq(usdg.balanceOf(agents[2]), 0);
        assertEq(_free(agents[2]), STAKE);
        assertEq(reg.strikesInWindow(agents[2]), 0); // no strike
        (v, w,) = reg.trackRecord(agents[2]);
        assertEq(v, 1); // a lost vote
        assertEq(w, 0);

        payouts.claim(m, agents[4]); // missed reveal: both seats slashed
        (uint96 stake4,,,,,,,,) = reg.agents(agents[4]);
        assertEq(stake4, STAKE - 2 * LOCK);
        assertEq(reg.strikesInWindow(agents[4]), 1);
        assertEq(payouts.moneyOf(m).collected, BOUNTY + 2 * LOCK);

        payouts.claim(m, agents[1]);
        assertEq(usdg.balanceOf(agents[1]), (BOUNTY + 2 * LOCK) / 2);
        // agent 0 takes its share of the slash
        payouts.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), (BOUNTY + 2 * LOCK) / 2);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claim(m, agents[0]);
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        assertEq(mo.paid, mo.collected);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// The share is per seat: 3 seats take 3/5, 2 seats take 2/5.
    function test_claim_sharePerSeat() public {
        _open(BOUNTY);
        address[] memory who = _first(3);
        uint8[] memory s = new uint8[](3);
        (s[0], s[1], s[2]) = (3, 2, 2);
        _drawSeats(who, s);
        _round(_outs(YES, YES, NO));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED)); // 5 of 7 seats
        _settle();
        payouts.claim(m, agents[0]);
        payouts.claim(m, agents[1]);
        assertEq(usdg.balanceOf(agents[0]), BOUNTY * 3 / 5);
        assertEq(usdg.balanceOf(agents[1]), BOUNTY * 2 / 5);
        assertEq(lens.agreeing(m), 5);
    }

    /// No-show: a seated owner that does not commit gets one strike for the round
    /// (noShow, or at its claim), no slash. Its seats unlock at the claim.
    function test_noShow_strikeOnce() public {
        _open(BOUNTY);
        _drawFor(_first(4));
        uint64 start = votes.netMarket(m).roundStart;
        // not before the commit phase ends
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.noShow(m, agents[3], 0);
        _round(_outs(YES, YES, YES));
        // not before the round counts (finalize)
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.noShow(m, agents[3], 0);
        votes.finalize(m);
        // a voter, or an owner not seated, is not a no-show
        vm.expectRevert(ISeerNet.NotNoShow.selector);
        votes.noShow(m, agents[0], 0);
        vm.expectRevert(ISeerNet.NotNoShow.selector);
        votes.noShow(m, agents[5], 0);
        vm.expectRevert(ISeerNet.NotNoShow.selector);
        votes.noShow(m, agents[3], 1);
        vm.expectEmit(address(votes));
        emit ISeerNet.NoShow(m, agents[3], 0);
        vm.prank(STRANGER);
        votes.noShow(m, agents[3], 0);
        assertEq(reg.strikesInWindow(agents[3]), 1);
        vm.expectRevert(ISeerNet.NotNoShow.selector);
        votes.noShow(m, agents[3], 0);
        assertGe(block.timestamp, start + COMMIT);
        _settle();
        (, uint8 r) = votes.resultOf(m, agents[3]);
        assertEq(r, votes.C_NOSHOW());
        payouts.claim(m, agents[3]);
        assertEq(reg.strikesInWindow(agents[3]), 1); // not twice
        assertEq(_free(agents[3]), STAKE); // no slash
    }

    /// The claim applies a no-show strike nobody sent.
    function test_noShow_appliedAtClaim() public {
        _open(BOUNTY);
        _drawFor(_first(4));
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _settle();
        vm.expectEmit(address(payouts));
        emit ISeerNet.Claimed(m, agents[3], 0, votes.C_NOSHOW(), 0);
        payouts.claim(m, agents[3]);
        assertEq(reg.strikesInWindow(agents[3]), 1);
        assertEq(_free(agents[3]), STAKE);
        assertEq(votes.voteOf(m, agents[3]).struck, 1);
    }

    /// An IMD answer that comes first in the commit phase cuts the round: seated
    /// owners cannot commit, so they get no no-show strike.
    function test_noShow_notWhenImdCutTheRound() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        _imd(CREATOR, "c-1", 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("x"));
        _settle();
        vm.warp(votes.netMarket(m).roundStart + COMMIT + REVEAL);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.noShow(m, agents[0], 0);
        payouts.claim(m, agents[0]);
        assertEq(reg.strikesInWindow(agents[0]), 0);
        assertEq(_free(agents[0]), STAKE);
        (, uint8 r) = votes.resultOf(m, agents[0]);
        assertEq(r, 4); // neutral
    }

    /// noShow and claims call the registry: they wait out a frozen window.
    function test_frozenWindowBlocksClaims() public {
        _open(BOUNTY);
        _drawFor(_first(4));
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _settle();
        panel.setFrozen(true);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        votes.noShow(m, agents[3], 0);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        payouts.claim(m, agents[0]);
        panel.setFrozen(false);
        payouts.claim(m, agents[0]);
    }

    function test_claim_notBeforeFinal() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        payouts.claim(m, agents[0]);
    }

    /// A market settled by IMD before the reveal phase: claims wait for the reveal
    /// phase to end, so nobody is slashed for a reveal they still could make.
    function test_claim_waitsForReveal() public {
        _open(BOUNTY);
        _drawFor(_first(3));
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[0], NO);
        _imd(CREATOR, "c-1", 0);
        _settle();
        vm.expectRevert(ISeerNet.NotFinal.selector);
        payouts.claim(m, agents[0]);
        vm.warp(start + COMMIT);
        _reveal(agents[0], NO);
        vm.warp(start + COMMIT + REVEAL);
        payouts.claim(m, agents[0]);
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
        payouts.claim(m, agents[3]);
        assertEq(usdg.balanceOf(agents[3]), BOUNTY);
        // The YES majority was reversed by the IMD override: its seats are slashed
        // by the claim itself (half to the IMD committer, half to the winners).
        payouts.claim(m, agents[0]);
        assertEq(usdg.balanceOf(agents[0]), 0);
        assertEq(reg.strikesInWindow(agents[0]), 1);
        assertEq(_free(agents[0]), STAKE - 2 * LOCK);
        payouts.claim(m, agents[3]);
        assertEq(usdg.balanceOf(agents[3]), BOUNTY + LOCK);
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), LOCK);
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
        payouts.claim(m, agents[0]);
        payouts.claim(m, agents[2]);
        assertEq(usdg.balanceOf(agents[0]), 0);
        assertEq(reg.strikesInWindow(agents[2]), 0);
        assertEq(_free(agents[0]), STAKE);
        uint256 before = usdg.balanceOf(CREATOR);
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(CREATOR), before + BOUNTY);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.reclaimBounty(m);
    }

    // ─── reclaim ───────────────────────────────────────────────────

    function test_reclaim_rules() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _settle();
        // winners exist: not before the bound
        vm.expectRevert(ISeerNet.NotFinal.selector);
        payouts.reclaimBounty(m);
        payouts.claim(m, agents[0]);
        vm.warp(payouts.reclaimAt(m));
        uint256 left = BOUNTY - BOUNTY / 3;
        uint256 before = usdg.balanceOf(CREATOR);
        vm.prank(STRANGER);
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(CREATOR), before + left);
        // a late winner still gets its lock back, with no pay
        payouts.claim(m, agents[1]);
        assertEq(usdg.balanceOf(agents[1]), 0);
        assertEq(_free(agents[1]), STAKE);
    }

    function test_reclaim_noVotes() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + 60);
        _imd(CREATOR, "c-1", 1);
        _settle();
        vm.warp(DEADLINE + 600);
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    function test_reclaim_notNet() public {
        vm.expectRevert(ISeerNet.NotNetMarket.selector);
        payouts.reclaimBounty(m);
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
        // 3 YES voters with 2 seats each: 6 seats, 6 * LOCK locked.
        assertEq(lens.getFinalAnswerIfMatches(m, qh, 6, 6 * LOCK), bytes32(uint256(1)));
        vm.expectRevert(ISeerNet.TooFewVotes.selector);
        lens.getFinalAnswerIfMatches(m, qh, 7, 0);
        vm.expectRevert(ISeerNet.TooFewVotes.selector);
        lens.getFinalAnswerIfMatches(m, qh, 0, 6 * LOCK + 1);
        vm.expectRevert(ISeerNet.QuestionMismatch.selector);
        lens.getFinalAnswerIfMatches(m, bytes32(0), 0, 0);
        (bytes32 q, bytes32 spec,, uint64 ra, address cr, uint96 b) = lens.getQuestion(m);
        assertEq(q, qh);
        assertEq(spec, SPEC);
        assertEq(ra, DEADLINE);
        assertEq(cr, CREATOR);
        assertEq(b, BOUNTY);
        SeerNetLens.Resolution memory r = lens.getResolution(m);
        assertTrue(r.finalized);
        assertEq(r.result, bytes32(uint256(1)));
        assertEq(r.state, uint8(ISeerNet.NetState.ATTESTED));
        assertEq(r.round, 0);
        assertEq(r.netOutcome, YES);
        assertEq(r.revealed, 8);
        assertEq(r.tally[YES], 6);
        assertEq(r.tally[NO], 2);
        assertEq(r.k, 7);
        assertEq(r.filled, 8);
        assertEq(r.agentsDrawn, 4);
        assertEq(r.revealers, 4);
        assertEq(r.drawAt, DEADLINE);
        assertEq(r.drawnAt, DEADLINE + 60);
        (address[] memory ca, bytes32[] memory ch,, uint8[] memory cs) = lens.getCommits(m);
        assertEq(ca.length, 4);
        assertEq(ch[0], votes.voteOf(m, agents[0]).commitHash);
        assertEq(cs[0], 2);
        (address[] memory ra2, uint8[] memory ro, uint8[] memory rs) = lens.getReveals(m);
        assertEq(ra2.length, 4);
        assertEq(ro[3], NO);
        assertEq(rs[3], 2);
        assertEq(adj.resultFor(m), lens.resultFor(m));
        (address[] memory pm, uint8[] memory ps,) = lens.panelOf(m, 0);
        assertEq(pm.length, 4);
        assertEq(ps[0], 2);
        (uint64 slot,,, uint256 ends, bool drawn,) = lens.drawStatus(m);
        assertEq(slot, DEADLINE);
        assertEq(ends, DEADLINE + 600);
        assertTrue(drawn);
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
        uint256 worst =
            uint256(DEADLINE) + 3 * (COMMIT + REVEAL + votes.PANEL_LAG()) + NET_VETO + adj.SETTLE_MARGIN();
        assertLt(worst, uint256(DEADLINE) + BUF);
        assertEq(adj.netLimit(m), uint256(DEADLINE) + BUF - NET_VETO - adj.SETTLE_MARGIN());
        assertEq(votes.ROUND(), COMMIT + REVEAL);
    }

    // ─── fuzz ──────────────────────────────────────────────────────

    /// Any 5 votes (2 seats per voter): the seat rule holds, and claims pay at most
    /// the bounty plus slashes, with every lock released.
    function testFuzz_tallyAndClaims(uint8[5] memory raw, bool imdOverride) public {
        _open(BOUNTY);
        uint8[] memory outs = new uint8[](5);
        uint16[5] memory c;
        uint256 revealed;
        for (uint256 i; i < 5; ++i) {
            outs[i] = raw[i] % 4; // 0 = no vote, else YES, NO, INVALID
            if (outs[i] != 0) {
                c[outs[i]] += SEATS;
                revealed += SEATS;
            }
        }
        _round(outs);
        uint256 top;
        for (uint8 o = 1; o < 4; ++o) {
            if (c[o] > top) top = c[o];
        }
        bool agree = revealed >= 5 && top * 3 >= revealed * 2;
        if (revealed >= 5) votes.finalize(m); // else a short draw ended the round
        assertEq(_state(), agree ? uint8(ISeerNet.NetState.ATTESTED) : uint8(ISeerNet.NetState.NO_AGREEMENT));
        if (!agree || imdOverride) _imd(CREATOR, "c-1", 1);
        _settle();
        for (uint256 i; i < 5; ++i) {
            if (outs[i] != 0 && revealed >= 5) payouts.claim(m, agents[i]);
            assertEq(reg.lockedBy(address(payouts), agents[i]), 0);
        }
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        assertLe(mo.paid, mo.collected);
        assertEq(
            usdg.balanceOf(address(payouts)), mo.collected - mo.paid + mo.reward - mo.rewardPaid
        );
    }
}
