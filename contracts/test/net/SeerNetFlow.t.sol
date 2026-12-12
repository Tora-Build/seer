// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase} from "test/net/NetBase.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice Whole flows with the real SeerNetPanel: the stake tree, the freeze, a
///         beacon of the local test key (DrandTestKey: the G1MSM precompile signs
///         any round), seats, claims per seat, no-shows, a 15-seat re-vote, a missed
///         draw and a short draw. Which agents sit comes from the beacon, so the
///         tests read the panel and do not assume names.
contract SeerNetFlowTest is NetBase {
    address internal constant CHAL = address(0xC4A1);

    function _makePanel() internal override returns (address) {
        return address(
            new SeerNetPanel(
                address(reg),
                DrandTestKey.PK,
                uint64(block.timestamp) - 1 days,
                3,
                DrandTestKey.NOBLE_ROUND,
                DrandTestKey.NOBLE_SIG
            )
        );
    }

    function _bindPanel() internal override {
        address[] memory v = new address[](1);
        v[0] = address(votes);
        _rp().bindVotes(v);
    }

    function _rp() internal view returns (SeerNetPanel) {
        return SeerNetPanel(address(panel));
    }

    function setUp() public override {
        super.setUp();
        // Agents enter the stake tree once SENIORITY old (sync).
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < agents.length; ++i) reg.sync(agents[i]);
        _mint(CHAL, 100e6);
        vm.prank(CHAL);
        usdg.approve(address(payouts), type(uint256).max);
    }

    /// Draws the current round with the test key's beacon at its time.
    function _drawReal() internal returns (uint256 gasUsed) {
        uint64 slot = votes.netMarket(m).drawAt;
        uint64 br = _rp().beaconRoundOf(slot);
        uint256 t = _rp().beaconTime(br);
        if (block.timestamp < t) vm.warp(t);
        bytes memory sig = DrandTestKey.sign(br);
        uint256 g = gasleft();
        votes.draw(m, sig);
        gasUsed = g - gasleft();
    }

    function _seatsOf(address a) internal view returns (uint8) {
        return _rp().seatsOf(address(votes), m, votes.netMarket(m).round, a);
    }

    /// Every seated agent commits `o` (agent `skip` does not), all reveal, and time
    /// goes past the round.
    function _vote(uint8 o, address skip) internal {
        uint64 start = votes.netMarket(m).roundStart;
        for (uint256 i; i < agents.length; ++i) {
            if (_seatsOf(agents[i]) != 0 && agents[i] != skip) _commit(agents[i], o);
        }
        vm.warp(start + COMMIT);
        for (uint256 i; i < agents.length; ++i) {
            if (_seatsOf(agents[i]) != 0 && agents[i] != skip) _reveal(agents[i], o);
        }
        vm.warp(start + COMMIT + REVEAL);
    }

    function _owed() internal view returns (uint256) {
        SeerNetPayouts.Money memory n = payouts.moneyOf(m);
        return n.collected - n.paid + n.reward - n.rewardPaid + n.bond;
    }

    function _claimAll() internal {
        for (uint256 i; i < agents.length; ++i) {
            uint8 f = payouts.positionOf(m, agents[i]).flags;
            if (f & 1 != 0 && f & 2 == 0) payouts.claim(m, agents[i]);
        }
    }

    /// Draw gas with 306 equal agents (in-test gas; no intrinsic or L1 part). The
    /// gates leave room under seer-agent's max_gas_per_tx (4M in the example
    /// policy) after its 1.2x margin.
    function test_gas_drawManyAgents() public {
        for (uint256 i; i < 300; ++i) {
            address a = address(uint160(0xA9E0000 + i));
            agents.push(a);
            _mint(a, STAKE);
            vm.startPrank(a);
            usdg.approve(address(reg), type(uint256).max);
            reg.join(STAKE, 0, "");
            vm.stopPrank();
        }
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < agents.length; ++i) reg.sync(agents[i]);
        _open(BOUNTY);
        uint256 g7 = _drawReal();
        _vote(YES, address(0));
        votes.finalize(m);
        vm.prank(CHAL);
        votes.challenge(m, EV, "");
        uint256 g15 = _drawReal();
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.filled, 15);
        emit log_named_uint("votes.draw gas, k=7, 306 agents", g7);
        emit log_named_uint("votes.draw gas, k=15, 306 agents", g15);
        emit log_named_uint("re-vote owners drawn", n.agentsDrawn);
        assertLt(g7, 1_800_000);
        assertLt(g15, 3_200_000);
    }

    /// Open, the freeze in the slot, the draw, a unanimous vote, settle, and claims
    /// paid per seat.
    function test_flow_mainPath() public {
        _open(BOUNTY);
        assertEq(_rp().pending(DEADLINE), 1);
        vm.warp(DEADLINE); // the slot starts: the registry is frozen
        assertTrue(_rp().frozen());
        _mint(agents[0], 1e6);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.topUp(1e6);
        uint256 g = _drawReal();
        emit log_named_uint("votes.draw gas, k=7, beacon check, 6 agents", g);
        assertFalse(_rp().frozen());
        vm.prank(agents[0]);
        reg.topUp(1e6);

        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.filled, 7);
        uint256 sum;
        for (uint256 i; i < 6; ++i) {
            uint8 s = _seatsOf(agents[i]);
            sum += s;
            assertEq(reg.lockedBy(address(payouts), agents[i]), uint256(s) * LOCK);
            assertEq(votes.voteOf(m, agents[i]).drawn, s);
        }
        assertEq(sum, 7);

        _vote(YES, address(0));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        _settle();
        _claimAll();
        uint256 paid;
        for (uint256 i; i < 6; ++i) {
            uint8 s = _seatsOf(agents[i]);
            assertEq(usdg.balanceOf(agents[i]), uint256(BOUNTY) * s / 7);
            assertEq(reg.lockedBy(address(payouts), agents[i]), 0);
            paid += usdg.balanceOf(agents[i]);
        }
        assertApproxEqAbs(paid, BOUNTY, 6);
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// A seated agent that does not commit: one strike, no slash; the round may
    /// still agree if the others hold enough seats.
    function test_flow_noShow() public {
        _open(BOUNTY);
        _drawReal();
        // the seated agent with the fewest seats stays away
        address away;
        uint8 least = 255;
        uint8 drawn;
        for (uint256 i; i < 6; ++i) {
            uint8 s = _seatsOf(agents[i]);
            if (s != 0) ++drawn;
            if (s != 0 && s < least) (least, away) = (s, agents[i]);
        }
        _vote(YES, away);
        votes.finalize(m);
        uint256 cut = drawn > 3 ? 3 : drawn;
        bool agree = 7 - least >= 5 && drawn - 1 >= cut;
        emit log_named_uint("no-show test: agents drawn", drawn);
        emit log_named_uint("no-show test: seats of the absent agent", least);
        assertEq(
            _state(),
            agree
                ? uint8(ISeerNet.NetState.ATTESTED)
                : uint8(ISeerNet.NetState.NO_AGREEMENT)
        );
        votes.noShow(m, away, 0);
        assertEq(reg.strikesInWindow(away), 1);
        if (!agree) _imd(CREATOR, "c-1", 1);
        _settle();
        _claimAll();
        assertEq(reg.strikesInWindow(away), 1);
        assertEq(_free(away), STAKE); // no slash
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// A no-show that nobody reported is struck at its claim, with the same NoShow
    /// event, so feeds that count NoShow events see it.
    function test_flow_noShowAtClaimEmits() public {
        _open(BOUNTY);
        _drawReal();
        address away;
        uint8 least = 255;
        for (uint256 i; i < 6; ++i) {
            uint8 s = _seatsOf(agents[i]);
            if (s != 0 && s < least) (least, away) = (s, agents[i]);
        }
        _vote(YES, away);
        votes.finalize(m);
        if (_state() != uint8(ISeerNet.NetState.ATTESTED)) _imd(CREATOR, "c-1", 1);
        _settle();
        vm.expectEmit(address(votes));
        emit ISeerNet.NoShow(m, away, 0);
        payouts.claim(m, away);
        assertEq(reg.strikesInWindow(away), 1);
        // Once: noShow for that round is refused now.
        vm.expectRevert(ISeerNet.NotNoShow.selector);
        votes.noShow(m, away, 0);
    }

    /// A challenge: the re-vote draws 15 seats in the next slot; the agents reverse
    /// the answer; the attested seats are slashed per seat.
    function test_flow_challengeRevote15() public {
        _open(BOUNTY);
        _drawReal();
        _vote(YES, address(0));
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
        uint8[6] memory seats0;
        for (uint256 i; i < 6; ++i) {
            seats0[i] = _seatsOf(agents[i]);
        }

        vm.prank(CHAL);
        votes.challenge(m, EV, "");
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.k, 15);
        assertEq(n.drawAt % 3600, 0);
        _drawReal();
        n = votes.netMarket(m);
        assertEq(n.filled, 15);
        uint256 sum;
        for (uint256 i; i < 6; ++i) {
            sum += _seatsOf(agents[i]);
        }
        assertEq(sum, 15);
        _vote(NO, address(0));
        n = votes.netMarket(m);
        votes.finalize(m);
        bool reversed = n.agentsDrawn >= 3 || n.agentsDrawn == n.revealers;
        assertTrue(reversed); // with this beacon: 3 or more agents drawn
        assertEq(adj.getMarketState(m).outcome, 0); // NO
        _settle();
        _claimAll();
        uint256 slashed;
        for (uint256 i; i < 6; ++i) {
            if (reversed && seats0[i] != 0) {
                assertEq(_free(agents[i]), STAKE - uint256(seats0[i]) * LOCK);
                slashed += seats0[i];
            } else {
                assertEq(_free(agents[i]), STAKE);
            }
            assertEq(reg.lockedBy(address(payouts), agents[i]), 0);
        }
        if (reversed) assertEq(slashed, 7);
        if (payouts.moneyOf(m).reward != 0) payouts.claimReward(m, bytes32(0));
        payouts.claimBond(m);
        vm.warp(payouts.reclaimAt(m));
        try payouts.reclaimBounty(m) {} catch {}
        assertEq(usdg.balanceOf(address(payouts)), _owed());
    }

    /// Nobody draws in the window: the freeze ends, no answer, IMD settles.
    function test_flow_missedDraw() public {
        _open(BOUNTY);
        vm.warp(DEADLINE + 599);
        assertTrue(_rp().frozen());
        vm.warp(DEADLINE + 600);
        assertFalse(_rp().frozen());
        bytes memory sig = DrandTestKey.sign(_rp().beaconRoundOf(DEADLINE));
        vm.expectRevert(ISeerNetPanel.DrawClosed.selector);
        votes.draw(m, sig);
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        _imd(CREATOR, "c-1", 1);
        _settle();
        payouts.reclaimBounty(m);
        assertEq(usdg.balanceOf(address(payouts)), 0);
    }

    /// Everyone left the tree: the draw is short and ends the round, with no lock.
    function test_flow_emptyTreeShortDraw() public {
        _open(BOUNTY);
        for (uint256 i; i < 6; ++i) {
            vm.prank(agents[i]);
            reg.requestExit();
        }
        assertEq(_rp().total(), 0);
        _drawReal();
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        (,, ISeerNetPanel.DrawRec memory d) = _rp().panelOf(address(votes), m, 0);
        assertEq(d.filled, 0);
        assertGt(d.drawnAt, 0);
    }

    /// TOO_EARLY: a new draw in the next slot, with its own freeze and beacon.
    function test_flow_tooEarlyRedraw() public {
        vm.prank(CREATOR);
        votes.openNet(m, _cfg(DEADLINE + 2 days, BOUNTY), 0, "");
        _drawReal();
        _vote(TOO_EARLY, address(0));
        votes.finalize(m);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.round, 1); // with this beacon the panel agrees on TOO_EARLY
        if (n.round == 1) {
            assertEq(_rp().pending(n.drawAt), 1);
            vm.warp(n.drawAt);
            assertTrue(_rp().frozen());
            _drawReal();
            assertFalse(_rp().frozen());
            assertEq(votes.netMarket(m).filled, 7);
        } else {
            // too few distinct revealers for an answer
            assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
        }
    }
}
