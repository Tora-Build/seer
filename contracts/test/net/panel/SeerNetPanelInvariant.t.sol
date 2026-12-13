// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test, console} from "forge-std/Test.sol";
import {PanelBase} from "test/net/panel/PanelBase.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {MockUSDG} from "test/net/Mocks.sol";

/// @notice Random registry calls with the real panel bound.
contract TreeHandler is Test {
    SeerAgentRegistry public reg;
    SeerNetPanel public panel;
    MockUSDG public usdg;
    address public slasher;
    address[] public owners;
    mapping(bytes32 => uint256) public ok;

    constructor(SeerAgentRegistry r, SeerNetPanel p, MockUSDG u, address s) {
        (reg, panel, usdg, slasher) = (r, p, u, s);
        for (uint256 i; i < 8; ++i) {
            owners.push(address(uint160(0xB0B000 + i)));
        }
    }

    function count() external view returns (uint256) {
        return owners.length;
    }

    function _o(uint256 s) internal view returns (address) {
        return owners[s % owners.length];
    }

    function join(uint256 who, uint96 amt) external {
        address o = _o(who);
        amt = uint96(bound(amt, 50e6, 1_000e6));
        usdg.mint(o, amt);
        vm.startPrank(o);
        usdg.approve(address(reg), type(uint256).max);
        try reg.join(amt, 0, "") {
            ok["join"]++;
        } catch {}
        vm.stopPrank();
    }

    function topUp(uint256 who, uint96 amt) external {
        address o = _o(who);
        amt = uint96(bound(amt, 1, 500e6));
        usdg.mint(o, amt);
        vm.prank(o);
        try reg.topUp(amt) {
            ok["topUp"]++;
        } catch {}
    }

    function withdrawFree(uint256 who, uint96 amt) external {
        address o = _o(who);
        vm.prank(o);
        try reg.withdrawFree(uint96(bound(amt, 1, 1_000e6))) {
            ok["withdrawFree"]++;
        } catch {}
    }

    function requestExit(uint256 who) external {
        vm.prank(_o(who));
        try reg.requestExit() {
            ok["requestExit"]++;
        } catch {}
    }

    function withdraw(uint256 who) external {
        vm.prank(_o(who));
        try reg.withdraw() {
            ok["withdraw"]++;
        } catch {}
    }

    function lockSlash(uint256 who, uint96 amt) external {
        address o = _o(who);
        amt = uint96(bound(amt, 1, 200e6));
        vm.startPrank(slasher);
        try reg.lock(o, amt) {
            ok["lock"]++;
            try reg.slash(o, amt / 2) {
                ok["slash"]++;
            } catch {}
            try reg.unlock(o, amt - amt / 2) {} catch {}
        } catch {}
        vm.stopPrank();
    }

    function credit(uint256 who, uint96 amt) external {
        usdg.mint(slasher, 1e9);
        vm.startPrank(slasher);
        usdg.approve(address(reg), type(uint256).max);
        try reg.credit(_o(who), uint96(bound(amt, 1, 100e6))) {
            ok["credit"]++;
        } catch {}
        vm.stopPrank();
    }

    function strike(uint256 who) external {
        vm.prank(slasher);
        try reg.strike(_o(who)) {
            ok["strike"]++;
        } catch {}
    }

    function sync(uint256 who) external {
        try reg.sync(_o(who)) {
            ok["sync"]++;
        } catch {}
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 5 days));
    }
}

/// @notice The panel's tree total is always the sum of the registry's stored
///         weights, and each owner's tree weight is its stored weight (0 or its
///         stake capped at MAX_WEIGHT).
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract SeerNetPanelInvariantTest is PanelBase {
    TreeHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new TreeHandler(reg, panel, usdg, SLASHER);
        targetContract(address(handler));
        targetSender(address(0x5E4D));
    }

    function invariant_treeTotalMatches() public view {
        uint256 sum;
        uint256 n = handler.count();
        for (uint256 i; i < n; ++i) {
            address o = handler.owners(i);
            (uint96 stake,, uint64 joinedAt,,, uint96 w,,,) = reg.agents(o);
            assertEq(panel.stakeOf(o), w);
            uint96 cap = reg.MAX_WEIGHT();
            uint96 want = cap != 0 && stake > cap ? cap : stake;
            assertTrue(w == 0 || w == want);
            assertTrue(cap == 0 || w <= cap);
            // Weight only once SENIORITY old.
            assertTrue(w == 0 || uint256(joinedAt) + SENIORITY <= block.timestamp);
            sum += w;
        }
        assertEq(panel.total(), sum);
    }

    function afterInvariant() public view {
        string[10] memory n = [
            "join",
            "topUp",
            "withdrawFree",
            "requestExit",
            "withdraw",
            "lock",
            "slash",
            "credit",
            "strike",
            "sync"
        ];
        for (uint256 i; i < n.length; ++i) {
            console.log(n[i], handler.ok(bytes32(bytes(n[i]))));
        }
    }
}

/// @notice The same invariant with a weight cap (MAX_WEIGHT 300 USDG, MIN_STAKE
///         100 USDG), so many owners sit above the cap: the tree total is the sum
///         of the capped weights and never holds more than the cap per owner.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract SeerNetPanelCapInvariantTest is SeerNetPanelInvariantTest {
    function setUp() public override {
        MAX_W = 300e6;
        super.setUp();
        assertEq(reg.MAX_WEIGHT(), 300e6);
    }
}
