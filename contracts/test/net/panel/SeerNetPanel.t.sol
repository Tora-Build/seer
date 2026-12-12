// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {PanelBase, VotesStub} from "test/net/panel/PanelBase.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {DrandBeacon} from "src/net/lib/DrandBeacon.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice SeerNetPanel: binds, the freeze, the draw window, the beacon check and
///         cache, who may sit, seat caps, short draws, and the records.
contract SeerNetPanelTest is PanelBase {
    address internal constant MK = address(0x3A7E);
    uint64 internal SLOT;
    uint64 internal DL;

    function setUp() public override {
        super.setUp();
        _joinMany(6, 300e6);
        SLOT = T0 + 8 days; // agents are senior by then
        DL = SLOT;
        vm.warp(SLOT - 1 hours);
    }

    // ─── binds and access ──────────────────────────────────────────

    function test_bindVotes_rules() public {
        vm.expectRevert(ISeerNetPanel.AlreadyBound.selector);
        panel.bindVotes(new address[](1));
        SeerNetPanel p = new SeerNetPanel(
            address(reg),
            DrandTestKey.PK,
            T0 - 1 days,
            3,
            DrandTestKey.NOBLE_ROUND,
            DrandTestKey.NOBLE_SIG
        );
        address[] memory v = new address[](1);
        v[0] = address(stub); // uses another panel
        vm.prank(address(0xBAD));
        vm.expectRevert(ISeerNetPanel.NotDeployer.selector);
        p.bindVotes(v);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        p.bindVotes(v);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        p.bindVotes(new address[](0));
        v[0] = address(new VotesStub(p));
        p.bindVotes(v);
        assertTrue(p.isVotes(v[0]));
    }

    function test_access() public {
        vm.expectRevert(ISeerNetPanel.NotRegistry.selector);
        panel.setStake(address(this), 1);
        vm.expectRevert(ISeerNetPanel.NotVotes.selector);
        panel.schedule(SLOT);
        vm.expectRevert(ISeerNetPanel.NotVotes.selector);
        panel.draw(MK, 0, 7, 5, DL, SLOT, "");
    }

    /// The registry hook keeps the tree: join, top-up, exit.
    function test_treeFollowsRegistry() public {
        assertEq(panel.total(), 6 * 300e6);
        assertEq(panel.stakeOf(agents[0]), 300e6);
        vm.prank(agents[0]);
        reg.requestExit();
        assertEq(panel.stakeOf(agents[0]), 0);
        assertEq(panel.total(), 5 * 300e6);
    }

    // ─── freeze ────────────────────────────────────────────────────

    /// From the slot start until the due draws are done (or the window ends), the
    /// registry is frozen.
    function test_frozen_window() public {
        stub.schedule(SLOT);
        stub.schedule(SLOT);
        assertEq(panel.pending(SLOT), 2);
        assertFalse(panel.frozen());
        vm.warp(SLOT);
        assertTrue(panel.frozen());
        usdg.mint(agents[0], 1);
        vm.prank(agents[0]);
        vm.expectRevert(ISeerAgentRegistry.Frozen.selector);
        reg.topUp(1);
        bytes memory sig = _beacon(SLOT);
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        assertTrue(panel.frozen()); // one draw still due
        stub.draw(address(0x3A7F), 0, 7, 5, DL, SLOT, sig);
        assertFalse(panel.frozen());
        vm.prank(agents[0]);
        reg.topUp(1);
    }

    function test_frozen_endsWithWindow() public {
        stub.schedule(SLOT);
        vm.warp(SLOT + 599);
        assertTrue(panel.frozen());
        vm.warp(SLOT + 600);
        assertFalse(panel.frozen());
        assertEq(panel.pending(SLOT), 1); // nobody drew
    }

    // ─── window and beacon ─────────────────────────────────────────

    function test_draw_window() public {
        uint64 br = panel.beaconRoundOf(SLOT);
        uint256 bt = panel.beaconTime(br);
        assertGe(bt, SLOT + 60);
        assertLt(bt, SLOT + 63);
        assertLt(panel.beaconTime(br - 1), SLOT + 60);
        bytes memory sig = DrandTestKey.sign(br);
        vm.warp(bt - 1);
        vm.expectRevert(ISeerNetPanel.DrawClosed.selector);
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        vm.warp(SLOT + 600);
        vm.expectRevert(ISeerNetPanel.DrawClosed.selector);
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        vm.warp(SLOT + 599);
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        vm.expectRevert(ISeerNetPanel.AlreadyDrawn.selector);
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        // not a whole hour
        vm.expectRevert(ISeerNetPanel.DrawClosed.selector);
        stub.draw(MK, 1, 7, 5, DL, SLOT + 1, sig);
    }

    function test_draw_badBeacon() public {
        uint64 br = panel.beaconRoundOf(SLOT);
        bytes memory wrong = DrandTestKey.sign(br + 1);
        vm.warp(panel.beaconTime(br));
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        stub.draw(MK, 0, 7, 5, DL, SLOT, wrong);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        stub.draw(MK, 0, 7, 5, DL, SLOT, "");
    }

    /// The first draw (or anyone) stores the beacon; later draws of the slot need
    /// no signature.
    function test_draw_beaconCache() public {
        uint64 br = panel.beaconRoundOf(SLOT);
        vm.warp(panel.beaconTime(br));
        vm.prank(address(0x5757));
        bytes32 b = panel.verifyBeacon(br, DrandTestKey.sign(br));
        assertEq(b, keccak256(DrandTestKey.sign(br)));
        stub.draw(MK, 0, 7, 5, DL, SLOT, "");
        stub.draw(address(0x3A7F), 0, 7, 5, DL, SLOT, hex"00");
    }

    // ─── draw rules ────────────────────────────────────────────────

    /// Seats: k in all, each owner at most free / LOCK, members unique, records match.
    function test_draw_recordsAndViews() public {
        (address[] memory mem, uint8[] memory seats) = _draw(MK, 0, 7, DL, SLOT);
        uint256 sum;
        for (uint256 i; i < mem.length; ++i) {
            sum += seats[i];
            for (uint256 j; j < i; ++j) {
                assertTrue(mem[i] != mem[j]);
            }
            assertEq(panel.seatsOf(address(stub), MK, 0, mem[i]), seats[i]);
        }
        assertEq(sum, 7);
        (address[] memory m2, uint8[] memory s2, ISeerNetPanel.DrawRec memory d) =
            panel.panelOf(address(stub), MK, 0);
        assertEq(m2.length, mem.length);
        assertEq(s2[0], seats[0]);
        assertEq(d.slot, SLOT);
        assertEq(d.beaconRound, panel.beaconRoundOf(SLOT));
        assertEq(d.drawnAt, block.timestamp);
        assertEq(d.k, 7);
        assertEq(d.filled, 7);
        assertEq(d.tries, 7); // everyone may sit: no landing is drawn again
        assertEq(panel.seatsOf(address(stub), MK, 0, address(0xD00D)), 0);
    }

    /// The same beacon gives another panel for another market or round.
    function test_draw_seedPerMarketAndRound() public {
        bytes memory sig = _beacon(SLOT);
        uint256 same;
        for (uint160 i; i < 6; ++i) {
            (address[] memory a,) =
                stub.draw(address(0x4000 + i), 0, 15, 1, DL, SLOT, sig);
            (address[] memory b,) =
                stub.draw(address(0x4000 + i), 1, 15, 1, DL, SLOT, sig);
            if (keccak256(abi.encode(a)) == keccak256(abi.encode(b))) ++same;
        }
        assertLt(same, 6);
    }

    /// An empty tree: a short draw, nothing stored.
    function test_draw_emptyTreeShort() public {
        for (uint256 i; i < 6; ++i) {
            vm.prank(agents[i]);
            reg.requestExit();
        }
        assertEq(panel.total(), 0);
        bytes memory sig = _beacon(SLOT);
        vm.expectEmit(address(panel));
        emit ISeerNetPanel.PanelShort(address(stub), MK, 0, 0, 7);
        (address[] memory mem,) = stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        assertEq(mem.length, 0);
        (,, ISeerNetPanel.DrawRec memory d) = panel.panelOf(address(stub), MK, 0);
        assertEq(d.filled, 0);
        assertEq(d.tries, 0);
        assertGt(d.drawnAt, 0);
    }

    /// Seniority: an owner that joined less than SENIORITY before the deadline does
    /// not sit.
    function test_draw_seniority() public {
        address late = _agent(99);
        vm.warp(SLOT - SENIORITY + 1);
        _join(late, 30_000e6); // almost all the weight
        (address[] memory mem,) = _draw(MK, 0, 7, DL, SLOT);
        for (uint256 i; i < mem.length; ++i) {
            assertTrue(mem[i] != late);
        }
        // With a later deadline it may sit.
        (mem,) = _draw(address(0x3A7F), 0, 7, DL + 1, SLOT);
        bool seen;
        for (uint256 i; i < mem.length; ++i) {
            if (mem[i] == late) seen = true;
        }
        assertTrue(seen);
    }

    /// Cool-off: an owner still cooling at the slot start does not sit, even after
    /// a sync put it back in the tree in the window.
    function test_draw_coolOffAtSlot() public {
        address a = agents[0];
        vm.warp(SLOT + 30 - 7 days);
        for (uint256 i; i < 3; ++i) {
            vm.prank(SLASHER);
            reg.strike(a);
        }
        assertEq(panel.stakeOf(a), 0);
        vm.warp(SLOT + 30); // cool-off over; no draw is due, so not frozen
        reg.sync(a);
        assertEq(panel.stakeOf(a), 300e6);
        (address[] memory mem,) = _draw(MK, 0, 15, DL, SLOT);
        for (uint256 i; i < mem.length; ++i) {
            assertTrue(mem[i] != a);
        }
    }

    /// Free stake caps the seats: free / LOCK.
    function test_draw_freeStakeCapsSeats() public {
        for (uint256 i = 1; i < 6; ++i) {
            vm.prank(agents[i]);
            reg.requestExit();
        }
        vm.prank(SLASHER);
        reg.lock(agents[0], 300e6 - 2 * LOCK - 1); // free: 2 * LOCK + 1
        (address[] memory mem, uint8[] memory seats) = _draw(MK, 0, 7, DL, SLOT);
        assertEq(mem.length, 1);
        assertEq(seats[0], 2); // floor(free / LOCK)
        (,, ISeerNetPanel.DrawRec memory d) = panel.panelOf(address(stub), MK, 0);
        assertEq(d.tries, 28); // 4 * k tries, then it stops
    }

    /// The votes contract bars an owner (canSit false): it does not sit.
    function test_draw_canSit() public {
        stub.setBarred(MK, agents[0], true);
        stub.setBarred(MK, agents[1], true);
        (address[] memory mem,) = _draw(MK, 0, 15, DL, SLOT);
        for (uint256 i; i < mem.length; ++i) {
            assertTrue(mem[i] != agents[0] && mem[i] != agents[1]);
        }
    }

    /// One heavy owner that cannot sit uses up the 4k tries: a short draw.
    function test_draw_triesExhausted() public {
        address whale = _agent(50);
        vm.warp(T0);
        _join(whale, 1_000_000e6);
        vm.warp(SLOT - 1 hours);
        stub.setBarred(MK, whale, true);
        bytes memory sig = _beacon(SLOT);
        (address[] memory mem,) = stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        assertEq(mem.length, 0);
        (,, ISeerNetPanel.DrawRec memory d) = panel.panelOf(address(stub), MK, 0);
        assertEq(d.tries, 28);
        assertLt(d.filled, 5);
    }

    // ─── fuzz ──────────────────────────────────────────────────────

    /// Any stakes and locks: seats sum to `filled`, each owner within free / LOCK,
    /// only owners that may sit.
    function testFuzz_draw_seatRules(
        uint96[6] memory stakes,
        uint96[6] memory locks,
        uint8 k
    ) public {
        k = uint8(bound(k, 1, 30));
        address[] memory as_ = new address[](6);
        vm.warp(T0);
        for (uint256 i; i < 6; ++i) {
            as_[i] = _agent(100 + i);
            uint96 st = uint96(bound(stakes[i], MIN, 2_000e6));
            _join(as_[i], st);
            uint96 l = uint96(bound(locks[i], 0, st));
            if (l != 0) {
                vm.prank(SLASHER);
                reg.lock(as_[i], l);
            }
        }
        vm.warp(SLOT - 1 hours);
        (address[] memory mem, uint8[] memory seats) = _draw(MK, 0, k, DL, SLOT);
        (,, ISeerNetPanel.DrawRec memory d) = panel.panelOf(address(stub), MK, 0);
        uint256 sum;
        for (uint256 i; i < mem.length; ++i) {
            sum += seats[i];
            assertGe(reg.freeStake(mem[i]), uint256(seats[i]) * LOCK);
        }
        assertEq(sum, d.filled);
        assertLe(d.filled, k);
        assertLe(d.tries, 4 * uint256(k));
    }

    // ─── gas ───────────────────────────────────────────────────────

    function test_gas_draw() public {
        bytes memory sig = _beacon(SLOT);
        uint256 g = gasleft();
        stub.draw(MK, 0, 7, 5, DL, SLOT, sig);
        uint256 g7 = g - gasleft();
        g = gasleft();
        stub.draw(address(0x3A7F), 1, 15, 11, DL, SLOT, "");
        uint256 g15 = g - gasleft();
        emit log_named_uint("panel draw k=7 with beacon check (6 owners)", g7);
        emit log_named_uint("panel draw k=15, beacon cached (6 owners)", g15);
        assertLt(g7, 1_200_000);
    }
}
