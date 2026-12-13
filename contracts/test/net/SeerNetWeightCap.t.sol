// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PanelBase} from "test/net/panel/PanelBase.sol";
import {NetBase} from "test/net/NetBase.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice Per-owner draw-weight cap (MAX_WEIGHT) with the real panel tree: the
///         weight is min(stake, cap), it follows every stake change with no manual
///         sync, the tree total is the sum of the capped weights, and lock() never
///         reverts because of the cap.
contract SeerAgentRegistryCapTest is PanelBase {
    address internal constant WHALE = address(0x3A1E);

    function setUp() public override {
        MAX_W = 1_000e6;
        super.setUp();
    }

    function _w(address a) internal view returns (uint256) {
        return panel.stakeOf(a);
    }

    function test_cap_appliesAndTreeTotal() public {
        assertEq(reg.MAX_WEIGHT(), 1_000e6);
        _join(WHALE, 5_000e6);
        _joinMany(3, 200e6);
        assertEq(panel.total(), 0); // not SENIORITY old yet
        vm.warp(block.timestamp + SENIORITY);
        reg.sync(WHALE);
        _syncAll();
        assertEq(reg.weightOf(WHALE), 1_000e6);
        assertEq(_w(WHALE), 1_000e6);
        assertEq(_w(agents[0]), 200e6);
        assertEq(panel.total(), 1_000e6 + 3 * 200e6);
        // The stake itself is not capped.
        assertEq(reg.freeStake(WHALE), 5_000e6);
        assertEq(reg.totalStake(), 5_600e6);
    }

    /// Every stake change syncs: the tree follows min(stake, cap) across the cap.
    function test_cap_followsStakeChanges() public {
        _join(WHALE, 1_500e6);
        vm.warp(block.timestamp + SENIORITY);
        reg.sync(WHALE);
        assertEq(_w(WHALE), 1_000e6);
        vm.prank(WHALE);
        reg.withdrawFree(600e6); // 900
        assertEq(_w(WHALE), 900e6);
        usdg.mint(WHALE, 500e6);
        vm.prank(WHALE);
        reg.topUp(500e6); // 1,400
        assertEq(_w(WHALE), 1_000e6);
        vm.startPrank(SLASHER);
        reg.lock(WHALE, 1_400e6); // all of it: no revert, weight unchanged
        assertEq(_w(WHALE), 1_000e6);
        reg.slash(WHALE, 500e6); // 900
        assertEq(_w(WHALE), 900e6);
        reg.unlock(WHALE, 900e6);
        vm.stopPrank();
        assertEq(panel.total(), 900e6);
        vm.prank(WHALE);
        reg.requestExit();
        assertEq(panel.total(), 0);
    }

    /// lock() never reads the weight: any lock up to the free stake works for a
    /// capped owner (lockSeats has no try/catch).
    function testFuzz_cap_lockNeverReverts(uint96 stake, uint96 amount, uint8 parts) public {
        stake = uint96(bound(stake, MIN, 1e15));
        amount = uint96(bound(amount, 1, stake));
        parts = uint8(bound(parts, 1, 8));
        _join(WHALE, stake);
        vm.warp(block.timestamp + SENIORITY);
        reg.sync(WHALE);
        uint256 want = stake > 1_000e6 ? 1_000e6 : stake;
        assertEq(_w(WHALE), want);
        vm.startPrank(SLASHER);
        uint96 each = amount / parts;
        uint96 done;
        for (uint256 i; i < parts && each != 0; ++i) {
            reg.lock(WHALE, each);
            done += each;
        }
        if (amount > done) reg.lock(WHALE, amount - done);
        vm.stopPrank();
        assertEq(reg.freeStake(WHALE), stake - amount);
        assertEq(_w(WHALE), want);
    }

    /// Fuzz: after any join and top-up, the stored weight and the tree weight are
    /// min(stake, cap), and the tree total is their sum.
    function testFuzz_cap_weightIsMin(uint96[4] memory s, uint96[4] memory up) public {
        uint256 sum;
        for (uint256 i; i < 4; ++i) {
            s[i] = uint96(bound(s[i], MIN, 3_000e6));
            up[i] = uint96(bound(up[i], 1, 3_000e6));
            agents.push(_agent(i));
            _join(agents[i], s[i]);
        }
        vm.warp(block.timestamp + SENIORITY);
        _syncAll();
        for (uint256 i; i < 4; ++i) {
            usdg.mint(agents[i], up[i]);
            vm.prank(agents[i]);
            reg.topUp(up[i]);
            uint256 st = uint256(s[i]) + up[i];
            uint256 want = st > 1_000e6 ? 1_000e6 : st;
            assertEq(reg.weightOf(agents[i]), want);
            assertEq(_w(agents[i]), want);
            sum += want;
        }
        assertEq(panel.total(), sum);
    }

    /// A cap below MIN_STAKE is refused.
    function test_cap_belowMinRefused() public {
        vm.expectRevert(ISeerAgentRegistry.BadConfig.selector);
        new SeerAgentRegistry(
            IERC20(address(usdg)), address(0), MIN, LOCK, 1, 1, 3, 1, 1, MIN - 1
        );
    }

    /// A capped whale's seats: its room is still free stake / LOCK, so in one draw
    /// it can take many seats when it lands; the cap only lowers how often it lands.
    function test_cap_drawWithCappedWhale() public {
        _join(WHALE, 50_000e6);
        _joinMany(3, 200e6);
        uint64 slot = T0 + 2 days;
        vm.warp(slot - 1 hours);
        reg.sync(WHALE);
        _syncAll();
        assertEq(panel.total(), 1_600e6);
        stub.schedule(slot);
        (address[] memory mem, uint8[] memory seats) =
            _draw(address(0x7001), 0, 7, slot, slot);
        uint256 sum;
        for (uint256 i; i < mem.length; ++i) {
            sum += seats[i];
            if (mem[i] != WHALE) assertLe(seats[i], 10); // 200 / 20
        }
        assertEq(sum, 7);
    }
}

/// @notice Draw frequency follows the CAPPED weights. LOCK is 1 USDG, so no owner
///         reaches its seat room; each seat is a plain weighted draw.
contract SeerNetPanelCapStatsTest is PanelBase {
    uint64 internal SLOT;

    function setUp() public override {
        MIN = 100e6;
        LOCK = 1e6;
        MAX_W = 400e6;
        super.setUp();
        SLOT = T0 + 2 days;
    }

    /// Stakes 100, 200, 300 and a 20,000 whale; cap 400. Weights 1:2:3:4, 20,000
    /// seats: each count is within 4 sigma of seats * weight / 10. Without the cap
    /// the whale would take about 97% of the seats.
    function test_frequency_cappedWhale() public {
        uint96[4] memory st = [uint96(100e6), 200e6, 300e6, 20_000e6];
        uint256[4] memory w = [uint256(1), 2, 3, 4];
        for (uint256 i; i < 4; ++i) {
            agents.push(_agent(i));
            _join(agents[i], st[i]);
        }
        vm.warp(SLOT - 1 hours);
        _syncAll();
        assertEq(panel.total(), 1_000e6);
        bytes memory sig = _beacon(SLOT);
        uint256[4] memory c;
        for (uint256 d; d < 80; ++d) {
            (address[] memory mem, uint8[] memory seats) =
                stub.draw(address(uint160(0x7000 + d)), 0, 250, 1, SLOT, SLOT, sig);
            for (uint256 i; i < mem.length; ++i) {
                for (uint256 j; j < 4; ++j) {
                    if (mem[i] == agents[j]) c[j] += seats[i];
                }
            }
            sig = "";
        }
        uint256 total = c[0] + c[1] + c[2] + c[3];
        assertEq(total, 20_000);
        for (uint256 j; j < 4; ++j) {
            emit log_named_uint(string.concat("weight ", vm.toString(w[j]), ", seats"), c[j]);
            int256 diff = int256(c[j] * 10) - int256(total * w[j]);
            require(
                uint256(diff * diff) <= 16 * total * w[j] * (10 - w[j]),
                "draw frequency outside the bound"
            );
        }
    }
}

/// @notice A whole round with a capped whale and the real panel: the rule of
///         min(MIN_REVEALERS, owners drawn) distinct revealers still holds.
contract SeerNetCapFlowTest is NetBase {
    address internal constant WHALE = address(0x3A1E);

    function _maxWeight() internal pure override returns (uint96) {
        return 400e6;
    }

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
        _mint(WHALE, 20_000e6);
        vm.startPrank(WHALE);
        usdg.approve(address(reg), type(uint256).max);
        reg.join(20_000e6, 0, "");
        vm.stopPrank();
        agents.push(WHALE);
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < agents.length; ++i) reg.sync(agents[i]);
        // 6 x 300 + the whale capped at 400.
        assertEq(_rp().total(), 6 * STAKE + 400e6);
        assertEq(reg.weightOf(WHALE), 400e6);
    }

    function _drawReal() internal {
        uint64 slot = votes.netMarket(m).drawAt;
        uint256 t = _rp().beaconTime(_rp().beaconRoundOf(slot));
        if (block.timestamp < t) vm.warp(t);
        votes.draw(m, DrandTestKey.sign(_rp().beaconRoundOf(slot)));
    }

    function _seatsOf(address a) internal view returns (uint8) {
        return _rp().seatsOf(address(votes), m, votes.netMarket(m).round, a);
    }

    /// The seated agents in `who` commit and reveal `o`; time goes past the round.
    function _voteOnly(address[] memory who, uint8 o) internal {
        uint64 start = votes.netMarket(m).roundStart;
        for (uint256 i; i < who.length; ++i) _commit(who[i], o);
        vm.warp(start + COMMIT);
        for (uint256 i; i < who.length; ++i) _reveal(who[i], o);
        vm.warp(start + COMMIT + REVEAL);
    }

    /// All seated owners reveal: the network answers.
    function test_capFlow_allRevealAgrees() public {
        _open(BOUNTY);
        _drawReal();
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertEq(n.filled, 7);
        uint256 c;
        address[] memory who = new address[](agents.length);
        for (uint256 i; i < agents.length; ++i) {
            if (_seatsOf(agents[i]) != 0) who[c++] = agents[i];
        }
        assembly {
            mstore(who, c)
        }
        assertEq(n.agentsDrawn, c);
        _voteOnly(who, YES);
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.ATTESTED));
    }

    /// The two owners with the most seats reveal, and they hold at least
    /// MIN_SEATS seats (so seats and the 2/3 rule pass). With 3 or more owners
    /// drawn that is 2 distinct revealers, below min(3, owners drawn): no answer.
    /// It tries markets (one per slot, so each draw has the full room) until a draw
    /// fits.
    function test_capFlow_twoRevealersAreNotEnough() public {
        address[] memory two = new address[](2);
        bool found;
        for (uint256 t; t < 40 && !found; ++t) {
            DEADLINE += 1 hours;
            m = _market();
            _open(BOUNTY);
            _drawReal();
            (address a, uint8 sa, address b, uint8 sb) = _topTwo();
            if (votes.netMarket(m).agentsDrawn >= 3 && sa + sb >= votes.MIN_SEATS()) {
                (two[0], two[1]) = (a, b);
                found = true;
                emit log_named_uint("tries", t + 1);
                emit log_named_uint("seats of the two", sa + sb);
            }
        }
        assertTrue(found, "no draw with two owners holding MIN_SEATS");
        _voteOnly(two, YES);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        assertGe(n.revealed, votes.MIN_SEATS());
        assertEq(n.revealers, 2);
        votes.finalize(m);
        assertEq(_state(), uint8(ISeerNet.NetState.NO_AGREEMENT));
    }

    function _topTwo() internal view returns (address a, uint8 sa, address b, uint8 sb) {
        for (uint256 i; i < agents.length; ++i) {
            uint8 s = _seatsOf(agents[i]);
            if (s > sa) {
                (b, sb) = (a, sa);
                (a, sa) = (agents[i], s);
            } else if (s > sb) {
                (b, sb) = (agents[i], s);
            }
        }
    }
}
