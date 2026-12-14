// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase} from "test/net/NetBase.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {SeerNetReputation} from "src/net/SeerNetReputation.sol";
import {IReputationRegistry} from "src/net/IReputationRegistry.sol";

/// @notice Records seerChallenged and seerResolved calls.
contract RecordingCallback {
    uint256 public challenged;
    uint256 public resolved;
    address public lastChallenger;
    uint8 public lastOutcome;
    bytes32 public lastRoot;

    function seerChallenged(address, address challenger) external {
        ++challenged;
        lastChallenger = challenger;
    }

    function seerResolved(address, uint8 outcome, bytes32 root) external {
        ++resolved;
        lastOutcome = outcome;
        lastRoot = root;
    }
}

/// @notice Reverts, or burns all the gas it gets.
contract BadCallback {
    bool public burn;

    constructor(bool burn_) {
        burn = burn_;
    }

    fallback() external {
        if (burn) {
            while (true) {}
        }
        revert("no");
    }
}

/// @notice ERC-8004 ReputationRegistry stand-in with the real giveFeedback ABI.
contract MockReputation is IReputationRegistry {
    struct Call {
        uint256 agentId;
        int128 value;
        string tag1;
        string tag2;
        address from;
    }

    Call[] public calls;
    mapping(uint256 => bool) public refuse;

    function setRefuse(uint256 id) external {
        refuse[id] = true;
    }

    function giveFeedback(
        uint256 agentId,
        int128 value,
        uint8 valueDecimals,
        string calldata tag1,
        string calldata tag2,
        string calldata,
        string calldata,
        bytes32
    ) external {
        require(!refuse[agentId], "Self-feedback not allowed");
        require(valueDecimals == 0, "decimals");
        calls.push(Call(agentId, value, tag1, tag2, msg.sender));
    }

    function count() external view returns (uint256) {
        return calls.length;
    }
}

/// @notice net-4: bonded challenge, one re-vote, IMD override with a flag and a
///         safety period, payouts after a reversal, callbacks, reputation writes.
contract SeerNetChallengeTest is NetBase {
    address internal constant CHAL = address(0xC4A1);
    /// A tenth of the bounty is 3 USDG, below the floor: the bond is one LOCK.
    uint96 internal constant BOND = LOCK; // 20 USDG

    function setUp() public override {
        super.setUp();
        _mint(CHAL, 100e6);
        vm.prank(CHAL);
        usdg.approve(address(payouts), type(uint256).max);
    }

    function _outs6(uint8 a, uint8 b, uint8 c, uint8 d, uint8 e, uint8 f)
        internal
        pure
        returns (uint8[] memory o)
    {
        o = new uint8[](6);
        (o[0], o[1], o[2], o[3], o[4], o[5]) = (a, b, c, d, e, f);
    }

    function _challenge() internal {
        vm.prank(CHAL);
        votes.challenge(m, EV, "ipfs://why");
    }

    /// Network answer YES from agents 0..2 (agent 3 votes NO).
    function _yesAnswer() internal {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
    }

    function _claimAll() internal {
        for (uint256 i; i < 6; ++i) {
            uint8 f = payouts.positionOf(m, agents[i]).flags;
            if (f & 1 != 0 && f & 2 == 0) { // seated, not claimed yet
                payouts.claim(m, agents[i]);
            }
        }
    }

    function _owed() internal view returns (uint256) {
        SeerNetPayouts.Money memory n = payouts.moneyOf(m);
        return n.collected - n.paid + n.reward - n.rewardPaid + n.bond;
    }

    // ─── constructor ───────────────────────────────────────────────

    function test_constructor_rules() public {
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidPolicy.selector);
        _newAdjudicator(0);
        // The IMD veto window is the override's safety period: at least 1 hour.
        vm.expectRevert(SeerIMDAdjudicatorV4.InvalidPolicy.selector);
        new SeerNetAdjudicator(
            address(this),
            3599,
            GUARD,
            FEES,
            vm.addr(PK),
            86400,
            NET_VETO,
            reg,
            ISeerNetPanel(address(panel)),
            ISeerNetPayouts(address(payouts))
        );
        SeerNetAdjudicator short = _newAdjudicator(2 hours);
        assertEq(short.NET_VETO(), 2 hours);
        assertEq(adj.SAFETY_PERIOD(), 1 hours);
    }

    // ─── bond ──────────────────────────────────────────────────────

    function test_bond_scalesWithBountyInBounds() public {
        _mint(CREATOR, 1_000e6);
        _mint(CREATOR, 1_000e6);
        _open(0);
        assertEq(payouts.bondOf(m), LOCK); // floor: one lock (20 USDG)
        assertEq(payouts.BOND_MIN_LOCKS(), 1);
        assertEq(payouts.BOND_MAX_LOCKS(), 5);
        address m2 = _market();
        vm.prank(CREATOR);
        votes.openNet(m2, _cfg(0, 1_100e6), 0, "");
        assertEq(payouts.bondOf(m2), 5 * LOCK); // cap: 100 USDG
        address m3 = _market();
        vm.prank(CREATOR);
        votes.openNet(m3, _cfg(0, BOUNTY), 0, "");
        assertEq(payouts.bondOf(m3), BOND); // 3 USDG is below the floor
        address m4 = _market();
        vm.prank(CREATOR);
        votes.openNet(m4, _cfg(0, 500e6), 0, "");
        assertEq(payouts.bondOf(m4), 50e6); // in bounds: a tenth of the bounty
    }

    // ─── challenge rules ───────────────────────────────────────────

    function test_challenge_extendsWindowAndStartsRevote() public {
        _yesAnswer();
        uint256 t = block.timestamp;
        vm.expectEmit(address(votes));
        emit ISeerNet.Challenged(m, CHAL, BOND, 1);
        _challenge();
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND);
        // The re-vote waits for a draw in the next slot: PANEL_LAG covers it.
        assertEq(adj.getMarketState(m).vetoEndsAt, t + votes.PANEL_LAG() + COMMIT + REVEAL + NET_VETO);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.round, 1);
        assertEq(n.drawAt, (t / 3600 + 1) * 3600);
        assertEq(n.drawnAt, 0);
        assertEq(n.k, 15);
        assertEq(panel.pending(n.drawAt), 1);
        assertEq(n.revote, 1);
        assertEq(n.reOutcome, YES);
        // Settle waits for the longer window.
        vm.warp(t + NET_VETO);
        assertFalse(adj.canSettle(m));
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        // IMD commits stay open in the whole window.
        assertTrue(adj.mayCommit(m, STRANGER));
    }

    function test_challenge_oncePerMarket() public {
        _yesAnswer();
        _challenge();
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.AlreadyChallenged.selector);
        votes.challenge(m, EV, "");
    }

    function test_challenge_needsLiveAnswerInWindow() public {
        _open(BOUNTY);
        vm.expectRevert(ISeerNet.NotChallengeable.selector);
        _challenge(); // no answer yet
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        vm.warp(block.timestamp + NET_VETO);
        vm.expectRevert(ISeerNet.NotChallengeable.selector);
        _challenge(); // window closed
    }

    function test_challenge_refusedAfterImdReplaced() public {
        _yesAnswer();
        _imd(STRANGER, "c-1", 1);
        vm.expectRevert(ISeerNet.NotChallengeable.selector);
        _challenge();
    }

    function test_challenge_onlyThroughVotes() public {
        _yesAnswer();
        vm.expectRevert(ISeerNet.NotNetVotes.selector);
        adj.challengeNet(m, 1);
        vm.expectRevert(ISeerNet.NotNetVotes.selector);
        adj.reviseNet(m, 0, bytes32(0));
    }

    /// The latest challenge still leaves the re-vote, one more window and the
    /// settle margin before the market's timeout.
    function test_challenge_lastMomentFitsTimeline() public {
        _yesAnswer();
        vm.warp(adj.getMarketState(m).vetoEndsAt - 1);
        _challenge();
        uint256 end = adj.getMarketState(m).vetoEndsAt;
        assertLe(end + adj.SETTLE_MARGIN(), uint256(DEADLINE) + BUF);
        // An IMD answer relayed late in the window still settles before the timeout.
        vm.warp(end - 1 hours);
        _imd(STRANGER, "late", 0);
        assertLe(adj.getMarketState(m).vetoEndsAt + adj.SETTLE_MARGIN(), uint256(DEADLINE) + BUF);
    }

    // ─── re-vote ───────────────────────────────────────────────────

    /// The re-vote upholds the answer: the challenger loses the bond to the winners.
    function test_revote_upholds_bondToWinners() public {
        _yesAnswer();
        _challenge();
        _round(_outs(YES, YES, YES));
        vm.expectEmit(address(votes));
        emit ISeerNet.NetRevoted(m, 1, YES, false, 12);
        votes.finalize(m);
        _settle();
        assertEq(adj.getMarketState(m).outcome, 1);
        _claimAll();
        for (uint256 i; i < 3; ++i) {
            assertEq(usdg.balanceOf(agents[i]), (BOUNTY + BOND) / 3);
            assertEq(_free(agents[i]), STAKE);
        }
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, "x");
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// The re-vote reverses the answer (YES -> NO). The old majority that did not
    /// change is slashed; half goes to the challenger, half to the new winners.
    function test_revote_reverses_slashesOldMajority() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        uint256 t = block.timestamp;
        _challenge();
        _round(_outs6(0, 0, 0, NO, NO, NO));
        uint256 end = adj.getMarketState(m).vetoEndsAt;
        vm.expectEmit(address(votes));
        emit ISeerNet.NetRevoted(m, 1, NO, true, 12);
        votes.finalize(m);
        IAdjudicator.MarketState memory st = adj.getMarketState(m);
        assertEq(st.outcome, 0); // market NO
        assertEq(st.vetoEndsAt, end); // same end: IMD may still replace it
        assertEq(end, t + votes.PANEL_LAG() + COMMIT + REVEAL + NET_VETO);
        (uint8 s, uint8 o,) = adj.netAnswerOf(m);
        assertEq(s, 1);
        assertEq(o, 0);
        assertEq(votes.netMarket(m).reOutcome, NO);
        _settle();

        for (uint256 i; i < 3; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
        }
        _claimAll();
        for (uint256 i; i < 3; ++i) {
            assertEq(usdg.balanceOf(agents[i]), 0);
            assertEq(_free(agents[i]), STAKE - 2 * LOCK); // their 2 attested seats
            assertEq(reg.strikesInWindow(agents[i]), 1);
        }
        // 6 seats slashed: half (3 LOCK) to the pool; three NO winners (4 seats each).
        for (uint256 i = 3; i < 6; ++i) {
            assertEq(usdg.balanceOf(agents[i]), (BOUNTY + 3 * LOCK) / 3);
        }
        // Challenger (no IMD answer): the other half, and the bond back.
        payouts.claimReward(m, bytes32(0));
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + 3 * LOCK);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(CHAL), 100e6 + 3 * LOCK);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
        assertEq(_owed(), 0);
    }

    /// No agreement in the re-vote: the answer stands, and IMD is the last step. An
    /// IMD answer in the window overturns it: both majorities' votes for YES slash.
    function test_revote_noAgreement_thenImdOverride() public {
        _yesAnswer();
        _challenge();
        _drawFor(_first(3)); // 12 seats
        _round(_outs(YES, 0, 0)); // one reveal (4 seats): below MIN_RESEATS
        vm.expectEmit(address(votes));
        emit ISeerNet.NetRevoted(m, 1, 0, false, 4);
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 1);
        // IMD overrides with NO in the extended window.
        _imd(STRANGER, "c-1", 0);
        (, , bool over) = adj.netAnswerOf(m);
        assertTrue(over);
        _settle();
        _claimAll();
        for (uint256 i; i < 3; ++i) assertEq(_free(agents[i]), STAKE - 2 * LOCK);
        // No winner: the creator reclaims the money of the market (bounty + halves).
        payouts.reclaimBounty(m);
        // IMD settled the market. The reward is half of the 6 seats (3 LOCK). The
        // challenger was right (F != YES): it gets CHALLENGER_SHARE_BPS of it, and
        // STRANGER, who paid IMD, the rest.
        vm.expectEmit(address(payouts));
        emit ISeerNet.RewardClaimed(m, STRANGER, 3 * LOCK / 2);
        vm.expectEmit(address(payouts));
        emit ISeerNet.RewardClaimed(m, CHAL, 3 * LOCK / 2);
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), 3 * LOCK / 2);
        vm.expectEmit(address(payouts));
        emit ISeerNet.RewardClaimed(m, CHAL, BOND);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(CHAL), 100e6 + 3 * LOCK / 2);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// A voter who commits in the re-vote and does not reveal is slashed.
    function test_revote_missedRevealSlashed() public {
        _yesAnswer();
        _challenge();
        _drawFor(_first(3)); // 4 seats each
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[0], YES);
        vm.warp(start + COMMIT + REVEAL);
        votes.finalize(m);
        _settle();
        _claimAll();
        assertEq(_free(agents[0]), STAKE - 4 * LOCK); // its 4 re-vote seats
        assertEq(reg.strikesInWindow(agents[0]), 1);
        // Two winners (their round-0 votes) share bounty + slashed seats + lost bond.
        uint256 each = (BOUNTY + 4 * LOCK + BOND) / 2;
        assertEq(usdg.balanceOf(agents[1]), each);
        assertEq(usdg.balanceOf(agents[2]), each);
    }

    /// An agent of the attested majority switches in the re-vote. Its attested vote
    /// still counts: it is slashed and is not a winner. Only agents outside the
    /// majority win.
    function test_revote_switchDoesNotUndoAttestedVote() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, YES, NO, 0));
        votes.finalize(m);
        _challenge();
        // Agents 0, 1 switch to NO; with agents 3 and 4 that is 4 of 4.
        _round(_outs5(NO, NO, 0, NO, NO));
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 0);
        _settle();
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.last[NO], 16);
        assertEq(n.last[YES], 2);
        // Before any claim: the switchers' 8 seats do not count as agreeing.
        assertEq(lens.agreeing(m), 8);
        assertEq(lens.agreeingOwners(m), 2);
        for (uint256 i; i < 3; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
        }
        _claimAll();
        // the switchers' 8 re-vote seats left the winner count
        assertEq(payouts.moneyOf(m).minusSeats, 8);
        assertEq(lens.agreeing(m), 8); // the same after the claims
        for (uint256 i; i < 3; ++i) {
            assertEq(_free(agents[i]), STAKE - 2 * LOCK);
            assertEq(usdg.balanceOf(agents[i]), 0);
        }
        // collected = bounty + half of 6 slashed seats; agents 3, 4 share it.
        assertEq(usdg.balanceOf(agents[3]), (BOUNTY + 3 * LOCK) / 2);
        assertEq(usdg.balanceOf(agents[4]), (BOUNTY + 3 * LOCK) / 2);
        payouts.claimReward(m, bytes32(0));
        payouts.claimBond(m);
        assertEq(_owed(), 0);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// The re-vote cannot change an answer that IMD already replaced. Claims wait
    /// for the re-vote's reveal phase, so a re-vote voter is never called "missed"
    /// early, and no new commit is taken on a settled market.
    function test_revote_imdFirst_claimsWaitForReveal() public {
        _yesAnswer();
        _challenge();
        address[] memory who = new address[](1);
        who[0] = agents[3];
        uint8[] memory st = new uint8[](1);
        st[0] = 12;
        _drawSeats(who, st);
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[3], NO);
        _imd(STRANGER, "c-1", 0); // IMD NO, veto window 1 hour
        _settle();
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.commitVote(m, keccak256("late"));
        vm.expectRevert(ISeerNet.NotFinal.selector);
        payouts.claim(m, agents[3]);
        vm.warp(start + COMMIT);
        _reveal(agents[3], NO);
        vm.warp(start + COMMIT + REVEAL);
        votes.finalize(m); // no effect: the answer is not live
        assertEq(votes.netMarket(m).revote, 2);
        payouts.claim(m, agents[3]);
        _claimAll();
        payouts.claim(m, agents[3]);
        // collected = bounty + half of 6 slashed seats; agent 3 is the only winner.
        assertEq(usdg.balanceOf(agents[3]), BOUNTY + 3 * LOCK);
    }

    /// IMD replaces the answer and settles in the re-vote's commit phase: seated
    /// re-vote agents who had no time to commit get no no-show strike. With the
    /// answer still live, a re-vote no-show does get one.
    function test_revote_noShowOnlyWhileAnswerLive() public {
        _yesAnswer();
        _challenge();
        address[] memory who = new address[](3);
        (who[0], who[1], who[2]) = (agents[3], agents[4], agents[5]);
        _drawFor(who);
        _commit(agents[3], NO);
        _imd(STRANGER, "c-1", 0);
        _settle();
        vm.warp(votes.netMarket(m).roundStart + COMMIT + REVEAL);
        vm.expectRevert(ISeerNet.WrongPhase.selector);
        votes.noShow(m, agents[4], 1);
        payouts.claim(m, agents[4]);
        assertEq(reg.strikesInWindow(agents[4]), 0);
        assertEq(_free(agents[4]), STAKE);
    }

    function test_revote_noShowStrikeWhenLive() public {
        _yesAnswer();
        _challenge();
        address[] memory who = new address[](4);
        (who[0], who[1], who[2], who[3]) = (agents[2], agents[3], agents[4], agents[5]);
        _drawFor(who);
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[3], YES);
        _commit(agents[4], YES);
        _commit(agents[2], YES);
        vm.warp(start + COMMIT);
        _reveal(agents[3], YES);
        _reveal(agents[4], YES);
        _reveal(agents[2], YES);
        votes.noShow(m, agents[5], 1);
        assertEq(reg.strikesInWindow(agents[5]), 1);
    }

    // ─── IMD override flag and safety period ───────────────────────

    function test_override_flaggedThenAppliedAfterSafetyPeriod() public {
        _yesAnswer();
        vm.prank(STRANGER);
        adj.commitRequest(m, "c-1");
        uint64 at = uint64(block.timestamp) + 60;
        vm.warp(block.timestamp + 300);
        bytes memory proof = _proof("c-1", 0, at);
        vm.expectEmit(address(adj));
        emit ISeerNet.OverrideFlagged(m, 1, 0, uint64(block.timestamp) + VETO);
        adj.relayCommitted(m, proof);
        // Not applied yet: the market settles only after the safety period.
        assertFalse(adj.canSettle(m));
        vm.warp(block.timestamp + VETO - 1);
        assertFalse(adj.canSettle(m));
        vm.warp(block.timestamp + 1);
        assertTrue(adj.canSettle(m));
        adj.settle(m);
        assertEq(lens.resultFor(m), bytes32(0)); // NO
    }

    /// The guardian may stop a flagged override in its safety period.
    function test_override_guardianStopsItInSafetyPeriod() public {
        _yesAnswer();
        _imd(STRANGER, "c-1", 0);
        vm.prank(GUARD);
        adj.dispute(m);
        assertEq(adj.getMarketState(m).phase, 5); // final veto of an IMD answer
    }

    /// The reward goes to the IMD committer of the final answer when nobody
    /// challenged; a wrong request id is refused.
    function test_reward_toImdCommitterChecked() public {
        _yesAnswer();
        _imd(STRANGER, "c-1", 0);
        _settle();
        _claimAll();
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, "c-2");
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), 3 * LOCK); // half of 6 seats
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimReward(m, "c-1");
    }

    // ─── reward split (challenger share) ───────────────────────────

    /// Right challenger, IMD answer: the reward splits CHALLENGER_SHARE_BPS to the
    /// challenger and the rest to the IMD committer. Reward that comes from later
    /// claims splits the same way, and the parts add up to `reward` exactly.
    function test_rewardSplit_rightChallengerWithImd() public {
        _rightChallengeThenImd();
        assertEq(payouts.CHALLENGER_SHARE_BPS(), 5000);
        payouts.claim(m, agents[0]); // reward: LOCK (half of 2 seats)
        // Without the request id: only the challenger's part.
        payouts.claimReward(m, bytes32(0));
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + LOCK / 2);
        assertEq(payouts.moneyOf(m).challengerPaid, LOCK / 2);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimReward(m, "x");
        payouts.claim(m, agents[1]); // reward: 2 LOCK
        payouts.claimReward(m, "c-1"); // committer LOCK, challenger LOCK / 2
        assertEq(usdg.balanceOf(STRANGER), LOCK);
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + LOCK);
        payouts.claim(m, agents[2]); // reward: 3 LOCK
        payouts.claimReward(m, "c-1");
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        assertEq(mo.reward, 3 * LOCK);
        assertEq(mo.rewardPaid, 3 * LOCK);
        assertEq(mo.challengerPaid, 3 * LOCK / 2);
        assertEq(usdg.balanceOf(STRANGER), 3 * LOCK / 2);
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + 3 * LOCK / 2);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(CHAL), 100e6 + 3 * LOCK / 2);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimReward(m, "c-1");
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
        assertEq(_owed(), 0);
    }

    /// A challenge, a re-vote with no agreement, then IMD says NO (right).
    function _rightChallengeThenImd() internal {
        _yesAnswer();
        _challenge();
        _drawFor(_first(3));
        _round(_outs(YES, 0, 0)); // one reveal: below MIN_RESEATS
        votes.finalize(m);
        _imd(STRANGER, "c-1", 0); // IMD: NO, the challenge was right
        _settle();
    }

    /// Wrong challenger, IMD answer: the re-vote reversed YES to NO, then IMD said
    /// YES. The re-vote NO majority is slashed; the whole reward goes to the IMD
    /// committer, and the bond goes to the winners.
    function test_rewardSplit_wrongChallengerWithImd() public {
        _yesAnswer();
        _challenge();
        _round(_outs6(0, 0, 0, NO, NO, NO));
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 0); // reversed to NO
        _imd(STRANGER, "c-1", 1); // IMD: YES, the challenge was wrong
        _settle();
        assertEq(adj.getMarketState(m).outcome, 1);
        for (uint256 i = 3; i < 6; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
        }
        _claimAll();
        // 3 x 4 seats slashed: half (6 LOCK) to the reward.
        assertEq(payouts.moneyOf(m).reward, 6 * LOCK);
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, bytes32(0)); // no challenger part
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), 6 * LOCK);
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND);
        assertEq(payouts.moneyOf(m).challengerPaid, 0);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimBond(m);
        // Winners (agents 0..2) share bounty + 6 LOCK + the bond (claim again for
        // the money that came in after their first claim).
        for (uint256 i; i < 3; ++i) {
            payouts.claim(m, agents[i]);
            assertEq(usdg.balanceOf(agents[i]), (BOUNTY + 6 * LOCK + BOND) / 3);
        }
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// No challenge, IMD answer: the whole reward goes to the committer.
    function test_rewardSplit_noChallengeImdAnswer() public {
        _yesAnswer();
        _imd(STRANGER, "c-1", 0);
        _settle();
        _claimAll();
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), 3 * LOCK);
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        assertEq(mo.rewardPaid, mo.reward);
        assertEq(mo.challengerPaid, 0);
    }

    /// No challenge, no IMD answer: no reward (none is collected) and no claim.
    function test_rewardSplit_noChallengeNoImd() public {
        _yesAnswer();
        _settle();
        _claimAll();
        assertEq(payouts.moneyOf(m).reward, 0);
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, bytes32(0));
    }

    /// Fuzz the split with any reward, paid in two steps and in any call order:
    /// the challenger gets floor(reward * BPS / 10,000), the committer the rest
    /// (the rounding unit), nothing is lost or paid twice. The reward is written
    /// with vm.store (Money slot +1, bytes 12..23), and the tokens minted to match.
    /// forge-config: default.fuzz.runs = 64
    function testFuzz_rewardSplit_exact(uint96 r1, uint96 r2, bool chFirst) public {
        r1 = uint96(bound(r1, 0, 1e15));
        r2 = uint96(bound(r2, 0, 1e15));
        _rightChallengeThenImd();
        _claimAll();
        _addReward(r1);
        _claimEither(chFirst);
        _addReward(r2);
        _claimEither(!chFirst);
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        uint256 ch = uint256(mo.reward) * payouts.CHALLENGER_SHARE_BPS() / 10_000;
        assertEq(mo.rewardPaid, mo.reward);
        assertEq(mo.challengerPaid, ch);
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + ch);
        assertEq(usdg.balanceOf(STRANGER), mo.reward - ch);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    function _addReward(uint96 add) internal {
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(m, uint256(2)))) + 1);
        uint256 w = uint256(vm.load(address(payouts), slot));
        uint256 r = (w >> 96) & type(uint96).max;
        w = (w & ~(uint256(type(uint96).max) << 96)) | ((r + add) << 96);
        vm.store(address(payouts), slot, bytes32(w));
        _mint(address(payouts), add);
        assertEq(payouts.moneyOf(m).reward, r + add);
    }

    function _claimEither(bool chOnly) internal {
        SeerNetPayouts.Money memory mo = payouts.moneyOf(m);
        if (chOnly) {
            try payouts.claimReward(m, bytes32(0)) {} catch {}
        }
        if (mo.reward != payouts.moneyOf(m).rewardPaid) {
            try payouts.claimReward(m, "c-1") {} catch {}
        }
    }

    /// The claim applies the slash itself: claiming first cannot dodge it.
    /// An attested-majority owner that reports its own re-vote commit as a leak
    /// still loses its majority seats when the re-vote reverses the answer.
    function test_revote_selfLeak_doesNotDodgeMajoritySlash() public {
        address alt = address(0xA17);
        _open(BOUNTY);
        _round(_outs(YES, YES, YES)); // 2 seats each
        votes.finalize(m);
        _challenge();
        address[] memory who = new address[](4);
        (who[0], who[1], who[2], who[3]) = (agents[0], agents[3], agents[4], agents[5]);
        _drawFor(who); // 4 seats each
        uint64 start = votes.netMarket(m).roundStart;
        _commit(agents[0], NO);
        vm.prank(alt);
        votes.reportLeak(m, agents[0], NO, EV, _salt(agents[0]));
        for (uint256 i = 3; i < 6; ++i) _commit(agents[i], NO);
        vm.warp(start + COMMIT);
        for (uint256 i = 3; i < 6; ++i) _reveal(agents[i], NO);
        vm.warp(start + COMMIT + REVEAL);
        votes.finalize(m);
        _settle();
        assertEq(adj.getMarketState(m).outcome, 0); // NO
        (, uint8 r) = votes.resultOf(m, agents[0]);
        assertEq(r, votes.C_LEAKED());
        _claimAll();
        // The leak (4 seats) and the 2 attested seats are slashed.
        (uint96 stake0,,,,,,,,) = reg.agents(agents[0]);
        assertEq(stake0, STAKE - 6 * LOCK);
        assertEq(_free(agents[0]), STAKE - 6 * LOCK);
        // With ALT's leak half, the owner is still worse off than a plain reversal.
        assertLt(
            uint256(stake0) + usdg.balanceOf(alt),
            STAKE - 2 * LOCK
        );
        payouts.claimReward(m, bytes32(0));
        payouts.claimBond(m);
        // Only the share rounding dust is left.
        assertLe(_owed(), 2);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    function test_claim_cannotDodgeSlash() public {
        _yesAnswer();
        _imd(STRANGER, "c-1", 0);
        _settle();
        vm.prank(agents[0]);
        payouts.claim(m, agents[0]);
        assertEq(_free(agents[0]), STAKE - 2 * LOCK);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claim(m, agents[0]);
    }

    /// A guardian veto of the network answer is not a reversal: no slash.
    function test_guardianVeto_noSlash() public {
        _yesAnswer();
        vm.prank(GUARD);
        adj.dispute(m);
        _imd(STRANGER, "c-1", 0);
        _settle();
        _claimAll();
        for (uint256 i; i < 3; ++i) {
            assertEq(_free(agents[i]), STAKE);
            // An honest minority after a veto: a lost vote, no slash, no strike.
            assertEq(reg.strikesInWindow(agents[i]), 0);
            (uint32 nv, uint32 nw,) = reg.trackRecord(agents[i]);
            assertEq(nv, 1);
            assertEq(nw, 0);
        }
    }

    /// A majority that challenges its own answer and gets it upheld loses the bond.
    function test_selfChallenge_losesBond() public {
        _yesAnswer();
        _mint(agents[0], BOND);
        vm.startPrank(agents[0]);
        usdg.approve(address(payouts), type(uint256).max);
        votes.challenge(m, EV, "");
        vm.stopPrank();
        _settle(); // nobody re-votes; the answer stands
        _claimAll();
        // Agent 0 paid BOND and gets back a third of (bounty + bond).
        uint256 got = usdg.balanceOf(agents[0]);
        assertEq(got, (BOUNTY + BOND) / 3);
        assertLt(got, BOND + BOUNTY / 3); // worse than no challenge
        vm.expectRevert(ISeerNet.NotRewarded.selector); // a wrong challenge
        payouts.claimReward(m, bytes32(0));
    }

    // ─── review fixes ──────────────────────────────────────────────

    /// A cartel that holds the quorum attests a wrong YES. A stranger commits an IMD
    /// request. The cartel challenges its own answer (which also blocks honest
    /// challengers) and then switches to NO in the re-vote. It is still slashed.
    /// Its challenge was right, so it gets its bond back. It revealed the answer it
    /// challenged, so it gets no challenger share: the whole reward goes to the IMD
    /// payer.
    function test_selfChallengeAndSwitch_cartelStillSlashed() public {
        _yesAnswer();
        vm.prank(STRANGER);
        adj.commitRequest(m, "c-1");
        _mint(agents[0], BOND);
        vm.startPrank(agents[0]);
        usdg.approve(address(payouts), type(uint256).max);
        votes.challenge(m, EV, "");
        vm.stopPrank();
        assertTrue(payouts.moneyOf(m).selfChallenge);
        vm.prank(CHAL);
        vm.expectRevert(ISeerNet.AlreadyChallenged.selector);
        votes.challenge(m, EV, "");
        uint64 at = uint64(block.timestamp) + 60;
        vm.warp(block.timestamp + 300);
        adj.relayCommitted(m, _proof("c-1", 0, at)); // IMD: NO
        _round(_outs(NO, NO, NO)); // the cartel switches
        votes.finalize(m);
        _settle();
        for (uint256 i; i < 3; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
        }
        _claimAll();
        for (uint256 i; i < 3; ++i) {
            assertEq(_free(agents[i]), STAKE - 2 * LOCK);
            assertEq(reg.strikesInWindow(agents[i]), 1);
        }
        // Reward 3 LOCK: all to the IMD payer, nothing to the (cartel) challenger.
        // Without the request id there is nothing to pay.
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, "nope");
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), 3 * LOCK);
        assertEq(usdg.balanceOf(agents[0]), 0);
        assertEq(payouts.moneyOf(m).challengerPaid, 0);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        payouts.claimReward(m, "c-1");
        payouts.claimBond(m);
        // Agent 0 has only its bond back; the cartel lost 6 LOCK of stake.
        assertEq(usdg.balanceOf(agents[0]), BOND);
        uint256 cartelStake;
        for (uint256 i; i < 3; ++i) cartelStake += reg.freeStake(agents[i]);
        assertEq(cartelStake, 3 * STAKE - 6 * LOCK);
        // No winner: the creator reclaims bounty + three half-locks.
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// A seated majority agent challenges its own answer through its operator
    /// address. IMD gives the final answer (the challenge was right). The operator
    /// gets the bond back but no share; the IMD payer gets the whole reward. A later
    /// operator change does not undo this.
    function test_selfChallenge_seatedMajorityViaOperator_noShare() public {
        address op = address(0x0FE4);
        vm.prank(agents[1]);
        reg.setOperator(op);
        vm.prank(op);
        reg.acceptOperator(agents[1]);
        _yesAnswer();
        _mint(op, BOND);
        vm.startPrank(op);
        usdg.approve(address(payouts), type(uint256).max);
        votes.challenge(m, EV, "");
        vm.stopPrank();
        assertTrue(payouts.moneyOf(m).selfChallenge);
        vm.prank(agents[1]);
        reg.removeOperator();
        _drawFor(_first(3));
        _round(_outs(YES, 0, 0)); // one reveal: below MIN_RESEATS
        votes.finalize(m);
        _imd(STRANGER, "c-1", 0); // IMD: NO, the challenge was right
        _settle();
        _claimAll();
        uint96 reward = payouts.moneyOf(m).reward;
        assertGt(reward, 0);
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, bytes32(0));
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(STRANGER), reward);
        assertEq(payouts.moneyOf(m).challengerPaid, 0);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(op), BOND);
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// A seated majority agent challenges its own answer and the re-vote reverses
    /// it (YES -> NO) with no IMD answer. It gets the bond back and no reward: the
    /// whole slash of the old majority goes to the new winners, so the reward is 0
    /// and nothing stays in the contract.
    function test_selfChallenge_reversedNoImd_cutToWinners() public {
        _open(BOUNTY);
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _mint(agents[0], BOND);
        vm.startPrank(agents[0]);
        usdg.approve(address(payouts), type(uint256).max);
        votes.challenge(m, EV, "");
        vm.stopPrank();
        assertTrue(payouts.moneyOf(m).selfChallenge);
        _round(_outs6(0, 0, 0, NO, NO, NO));
        votes.finalize(m);
        _settle();
        assertEq(adj.answerRankOf(m), 0); // no IMD answer
        assertEq(adj.getMarketState(m).outcome, 0); // market NO
        _claimAll();
        for (uint256 i; i < 3; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
            assertEq(_free(agents[i]), STAKE - 2 * LOCK);
        }
        assertEq(payouts.moneyOf(m).reward, 0);
        // 6 seats slashed: all 6 LOCK to the three NO winners.
        for (uint256 i = 3; i < 6; ++i) {
            assertEq(usdg.balanceOf(agents[i]), (BOUNTY + 6 * LOCK) / 3);
        }
        vm.expectRevert(ISeerNet.NotRewarded.selector);
        payouts.claimReward(m, bytes32(0));
        payouts.claimBond(m);
        // Agent 0 has only its bond back: it did not take back part of its slash.
        assertEq(usdg.balanceOf(agents[0]), BOND);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
        assertEq(_owed(), 0);
    }

    /// An outside challenger (no seat) is not a self-challenge: it still gets
    /// CHALLENGER_SHARE_BPS of the reward when IMD gives the final answer.
    function test_selfChallenge_outsideChallengerKeepsShare() public {
        _rightChallengeThenImd();
        assertFalse(payouts.moneyOf(m).selfChallenge);
        _claimAll();
        uint96 reward = payouts.moneyOf(m).reward;
        payouts.claimReward(m, "c-1");
        uint256 ch = uint256(reward) * payouts.CHALLENGER_SHARE_BPS() / 10_000;
        assertGt(ch, 0);
        assertEq(usdg.balanceOf(CHAL), 100e6 - BOND + ch);
        assertEq(usdg.balanceOf(STRANGER), reward - ch);
    }

    /// A seated agent that revealed another outcome (the minority) in the answer
    /// round and then challenges is not a self-challenge: it still gets the share.
    function test_selfChallenge_seatedMinorityKeepsShare() public {
        _open(BOUNTY);
        _round(_outs5(YES, YES, YES, YES, NO)); // 8 YES seats, 2 NO seats
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        address minority = agents[4];
        _mint(minority, BOND);
        vm.startPrank(minority);
        usdg.approve(address(payouts), type(uint256).max);
        votes.challenge(m, EV, "");
        vm.stopPrank();
        assertFalse(payouts.moneyOf(m).selfChallenge);
        _drawFor(_first(3));
        _round(_outs(YES, 0, 0)); // one reveal: below MIN_RESEATS
        votes.finalize(m);
        _imd(STRANGER, "c-1", 0); // IMD: NO, the challenge was right
        _settle();
        _claimAll();
        uint96 reward = payouts.moneyOf(m).reward;
        uint256 ch = uint256(reward) * payouts.CHALLENGER_SHARE_BPS() / 10_000;
        assertGt(ch, 0);
        uint256 before = usdg.balanceOf(minority);
        payouts.claimReward(m, "c-1");
        assertEq(usdg.balanceOf(minority) - before, ch);
        assertEq(usdg.balanceOf(STRANGER), reward - ch);
        assertEq(payouts.moneyOf(m).challengerPaid, ch);
    }

    /// A majority agent that repeats the attested answer in a reversing re-vote is
    /// slashed like the silent ones.
    function test_revote_reaffirmDoesNotDodgeSlash() public {
        _yesAnswer();
        _challenge();
        _round(_outs6(YES, 0, 0, NO, NO, NO)); // 3 of 4: NO
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 0);
        _settle();
        for (uint256 i; i < 3; ++i) {
            (, uint8 r) = votes.resultOf(m, agents[i]);
            assertEq(r, votes.C_REVERSED());
        }
        _claimAll();
        for (uint256 i; i < 3; ++i) assertEq(_free(agents[i]), STAKE - 2 * LOCK);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// A re-vote finalized late still gives the new answer a full NET_VETO window:
    /// the guardian can veto it and settle waits.
    function test_lateRevoteFinalize_keepsNetVetoWindow() public {
        _yesAnswer();
        _challenge();
        _round(_outs6(0, 0, 0, NO, NO, NO));
        uint256 end = adj.getMarketState(m).vetoEndsAt;
        vm.warp(end - 1);
        votes.finalize(m);
        IAdjudicator.MarketState memory st = adj.getMarketState(m);
        assertEq(st.outcome, 0); // reversed to NO
        assertEq(st.vetoEndsAt, block.timestamp + NET_VETO);
        vm.warp(end + 1);
        assertFalse(adj.canSettle(m));
        vm.expectRevert(IAdjudicator.VetoWindowActive.selector);
        adj.settle(m);
        // IMD may still commit, and the guardian may still veto the new answer.
        assertTrue(adj.mayCommit(m, STRANGER));
        vm.prank(GUARD);
        adj.disputeAnswer(m, st.dataHash);
        assertEq(adj.getPhase(m), 1); // back to ACTIVE: the IMD path goes on
    }

    /// When a new NET_VETO window no longer fits before the limit, a late re-vote
    /// cannot reverse the answer: it stands.
    function test_lateRevoteFinalize_pastLimitAnswerStands() public {
        uint64 ra = DEADLINE + 3 days;
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(ra, BOUNTY), 0, "");
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        // The latest challenge that still fits.
        vm.warp(
            uint256(DEADLINE) + BUF - (votes.PANEL_LAG() + COMMIT + REVEAL) - NET_VETO - adj.SETTLE_MARGIN() - 1
        );
        _challenge();
        _round(_outs6(0, 0, 0, NO, NO, NO));
        uint256 end = adj.getMarketState(m).vetoEndsAt;
        vm.warp(end - 1);
        assertGe(block.timestamp, adj.netLimit(m));
        vm.expectEmit(address(votes));
        emit ISeerNet.NetRevoted(m, 1, NO, false, 12);
        votes.finalize(m);
        assertEq(adj.getMarketState(m).outcome, 1); // YES stands
        assertEq(adj.getMarketState(m).vetoEndsAt, end);
        _settle();
        assertLt(block.timestamp, uint256(DEADLINE) + BUF);
    }

    /// Challenge, then nobody settles: the market times out. The bond goes back to
    /// the challenger (BondSettled right = true). No slash, so no reward.
    function test_bond_backToChallengerOnTimeout() public {
        _yesAnswer();
        _challenge();
        vm.prank(GUARD);
        adj.dispute(m); // back to ACTIVE; nobody answers after that
        vm.warp(uint256(DEADLINE) + BUF);
        NetMockMarketLike(m).invalidate();
        vm.expectEmit(address(payouts));
        emit ISeerNet.BondSettled(m, CHAL, true);
        payouts.claimBond(m);
        assertEq(usdg.balanceOf(CHAL), 100e6);
        vm.expectRevert(ISeerNet.NothingToClaim.selector); // no slash, no reward
        payouts.claimReward(m, bytes32(0));
        _claimAll();
        for (uint256 i; i < 3; ++i) assertEq(_free(agents[i]), STAKE); // no slash
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// votersAt copies only a slice; reputation reads only that slice.
    function test_votersAt_slices() public {
        _yesAnswer();
        (address[] memory a, uint256 total) = votes.votersAt(m, 1, 5);
        assertEq(total, 3);
        assertEq(a.length, 2);
        assertEq(a[0], agents[1]);
        (a, total) = votes.votersAt(m, 7, 2);
        assertEq(a.length, 0);
        assertEq(total, 3);
    }

    // ─── callbacks ─────────────────────────────────────────────────

    function test_callback_challengedAndResolved() public {
        RecordingCallback cb = new RecordingCallback();
        _open(BOUNTY);
        vm.prank(STRANGER);
        vm.expectRevert(ISeerNet.NotCreator.selector);
        votes.setCallback(m, address(cb));
        vm.prank(CREATOR);
        votes.setCallback(m, address(cb));
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        _challenge();
        assertEq(cb.challenged(), 1);
        assertEq(cb.lastChallenger(), CHAL);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        votes.notifyResolved(m);
        _settle();
        votes.notifyResolved(m);
        assertEq(cb.resolved(), 1);
        assertEq(cb.lastOutcome(), YES);
        assertEq(cb.lastRoot(), adj.getMarketState(m).dataHash);
        vm.expectRevert(ISeerNet.NothingToClaim.selector);
        votes.notifyResolved(m);
    }

    function test_callback_failureNeverBlocks() public {
        BadCallback bad = new BadCallback(false);
        BadCallback burner = new BadCallback(true);
        _open(BOUNTY);
        vm.prank(CREATOR);
        votes.setCallback(m, address(bad));
        _round(_outs(YES, YES, YES));
        votes.finalize(m);
        vm.expectEmit(address(votes));
        emit ISeerNet.CallbackFailed(m, address(bad));
        _challenge();
        vm.prank(CREATOR);
        votes.setCallback(m, address(burner));
        _settle();
        uint256 g = gasleft();
        vm.expectEmit(address(votes));
        emit ISeerNet.CallbackFailed(m, address(burner));
        votes.notifyResolved(m);
        assertLt(g - gasleft(), votes.CALLBACK_GAS() + 100_000); // the cap holds
        _claimAll(); // claims run
    }

    // ─── reputation ────────────────────────────────────────────────

    function _withIds() internal {
        for (uint256 i; i < 6; ++i) {
            if (i == 3) continue; // agent 3 has no ERC-8004 id
            vm.prank(agents[i]);
            reg.setAgentId(100 + i);
        }
    }

    function test_reputation_valuesAndOnce() public {
        MockReputation rr = new MockReputation();
        SeerNetReputation rep = new SeerNetReputation(votes, rr);
        _withIds();
        rr.setRefuse(102); // agent 2's owner blocked Seer's writes
        _open(BOUNTY);
        // YES x4, NO, INVALID: 4 of 6 is a 2/3 supermajority.
        _round(_outs6(YES, YES, YES, YES, NO, INVALID));
        votes.finalize(m);
        vm.expectRevert(ISeerNet.NotFinal.selector);
        rep.publishReputation(m, 0, 6);
        _imd(STRANGER, "c-1", 0); // IMD says NO
        _settle();

        vm.expectEmit(address(rep));
        emit ISeerNet.ReputationSkipped(m, agents[2], 102);
        assertEq(rep.publishReputation(m, 0, 100), 6);
        // agents 0, 1: reversed majority (-100); agent 2 skipped; agent 3 no id;
        // agent 4 NO (100); agent 5 INVALID, an honest minority (0).
        assertEq(rr.count(), 4);
        (uint256 id, int128 v, string memory t1, string memory t2, address from) = rr.calls(0);
        assertEq(id, 100);
        assertEq(v, -100);
        assertEq(t1, "seerResolve");
        assertEq(t2, "NO");
        assertEq(from, address(rep));
        (id, v,,,) = rr.calls(2);
        assertEq(id, 104);
        assertEq(v, 100);
        (id, v,,,) = rr.calls(3);
        assertEq(id, 105);
        assertEq(v, 0);
        // One write per (market, agent).
        rep.publishReputation(m, 0, 6);
        assertEq(rr.count(), 4);
        assertTrue(rep.published(m, 5));
        // Claims never touch the reputation registry and still work.
        _claimAll();
    }

    function test_reputation_inPartsAndLowGasStops() public {
        MockReputation rr = new MockReputation();
        SeerNetReputation rep = new SeerNetReputation(votes, rr);
        _withIds();
        _yesAnswer();
        _settle();
        // Too little gas for one write: it stops at once and marks nothing.
        assertEq(rep.publishReputation{gas: 200_000}(m, 0, 3), 0);
        assertFalse(rep.published(m, 0));
        assertEq(rep.publishReputation(m, 0, 2), 2);
        assertEq(rr.count(), 2);
        assertEq(rep.publishReputation(m, 2, 2), 3);
        assertEq(rr.count(), 3);
    }

    function test_reputation_timeoutWritesNothing() public {
        MockReputation rr = new MockReputation();
        SeerNetReputation rep = new SeerNetReputation(votes, rr);
        _yesAnswer();
        vm.prank(GUARD);
        adj.dispute(m);
        vm.warp(DEADLINE + BUF);
        NetMockMarketLike(m).invalidate();
        vm.expectRevert(ISeerNet.NotFinal.selector);
        rep.publishReputation(m, 0, 3);
    }
}

interface NetMockMarketLike {
    function invalidate() external;
}
