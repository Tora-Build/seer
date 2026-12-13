// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {MockUSDG, MockPanel} from "test/net/Mocks.sol";

/// @notice Drives the registry with random owner and slasher calls. A call that the
///         registry rejects is skipped (try/catch), so every run goes on.
contract RegistryHandler is Test {
    SeerAgentRegistry public reg;
    MockUSDG public usdg;
    address[] public owners;
    address[] public ops;
    address[] public slashers;
    /// @notice Calls that the registry accepted, by name. Shows that runs do real work.
    mapping(bytes32 => uint256) public ok;

    constructor(SeerAgentRegistry reg_, MockUSDG usdg_, address[] memory slashers_) {
        reg = reg_;
        usdg = usdg_;
        slashers = slashers_;
        for (uint256 i; i < 4; ++i) {
            owners.push(makeAddr(string.concat("owner", vm.toString(i))));
            ops.push(makeAddr(string.concat("op", vm.toString(i))));
        }
        // All owners start joined, so most runs reach the lock and slash paths.
        for (uint256 i; i < owners.length; ++i) {
            usdg.mint(owners[i], 300e6);
            vm.startPrank(owners[i]);
            usdg.approve(address(reg), type(uint256).max);
            reg.join(300e6, 0, "");
            vm.stopPrank();
        }
        for (uint256 i; i < slashers.length; ++i) {
            vm.prank(slashers[i]);
            usdg.approve(address(reg), type(uint256).max);
        }
    }

    function ownerCount() external view returns (uint256) {
        return owners.length;
    }

    function slasherCount() external view returns (uint256) {
        return slashers.length;
    }

    function _o(uint256 s) internal view returns (address) {
        return owners[s % owners.length];
    }

    function _s(uint256 s) internal view returns (address) {
        return slashers[s % slashers.length];
    }

    function join(uint256 who, uint96 amount) external {
        address o = _o(who);
        amount = uint96(bound(amount, 100e6, 1_000e6));
        usdg.mint(o, amount);
        vm.prank(o);
        try reg.join(amount, 0, "") {
            ++ok["join"];
        } catch {}
    }

    function topUp(uint256 who, uint96 amount) external {
        address o = _o(who);
        amount = uint96(bound(amount, 1, 100e6));
        usdg.mint(o, amount);
        vm.prank(o);
        try reg.topUp(amount) {
            ++ok["topUp"];
        } catch {}
    }

    function withdrawFree(uint256 who, uint96 amount) external {
        vm.prank(_o(who));
        try reg.withdrawFree(uint96(bound(amount, 1, 300e6))) {
            ++ok["withdrawFree"];
        } catch {}
    }

    function requestExit(uint256 who, uint8 gate) external {
        if (gate % 4 != 0) return; // exit less often, so agents stay active longer
        vm.prank(_o(who));
        try reg.requestExit() {
            ++ok["requestExit"];
        } catch {}
    }

    function withdraw(uint256 who) external {
        vm.prank(_o(who));
        try reg.withdraw() {
            ++ok["withdraw"];
        } catch {}
    }

    function setAndAcceptOp(uint256 who, uint256 opSeed) external {
        address o = _o(who);
        // The op pool holds the owners too, so the owner/op split is tested.
        uint256 k = opSeed % (ops.length + owners.length);
        address op = k < ops.length ? ops[k] : owners[k - ops.length];
        vm.prank(o);
        try reg.setOperator(op) {
            ++ok["setOperator"];
        } catch {}
        vm.prank(op);
        try reg.acceptOperator(o) {
            ++ok["acceptOperator"];
        } catch {}
    }

    function removeOp(uint256 who) external {
        vm.prank(_o(who));
        try reg.removeOperator() {
            ++ok["removeOperator"];
        } catch {}
    }

    function lock(uint256 s, uint256 who, uint96 amt) external {
        amt = uint96(bound(amt, 0, 60e6));
        vm.prank(_s(s));
        try reg.lock(_o(who), amt) {
            ++ok["lock"];
        } catch {}
    }

    function unlock(uint256 s, uint256 who, uint96 amt) external {
        address sl = _s(s);
        address o = _o(who);
        amt = uint96(bound(amt, 0, reg.lockedBy(sl, o) + 1));
        vm.prank(sl);
        try reg.unlock(o, amt) {
            ++ok["unlock"];
        } catch {}
    }

    function slash(uint256 s, uint256 who, uint96 amt) external {
        address sl = _s(s);
        address o = _o(who);
        amt = uint96(bound(amt, 0, reg.lockedBy(sl, o) + 1));
        vm.prank(sl);
        try reg.slash(o, amt) {
            ++ok["slash"];
        } catch {}
    }

    function credit(uint256 s, uint256 who, uint96 amt) external {
        address sl = _s(s);
        amt = uint96(bound(amt, 0, 50e6));
        usdg.mint(sl, amt);
        vm.prank(sl);
        try reg.credit(_o(who), amt) {
            ++ok["credit"];
        } catch {}
    }

    function strike(uint256 s, uint256 who, uint8 gate) external {
        if (gate % 3 != 0) return; // strike less often, so locks still happen
        vm.prank(_s(s));
        try reg.strike(_o(who)) {
            ++ok["strike"];
        } catch {}
    }

    function sync(uint256 who) external {
        try reg.sync(_o(who)) {
            ++ok["sync"];
        } catch {}
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 20 days));
    }

    function donate(uint96 amt) external {
        // A direct transfer must not break the accounting.
        usdg.mint(address(reg), bound(amt, 0, 10e6));
    }
}

/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 100
contract SeerAgentRegistryInvariant is StdInvariant, Test {
    SeerAgentRegistry reg;
    MockPanel panel;
    MockUSDG usdg;
    RegistryHandler handler;

    function setUp() public {
        vm.warp(1_000_000);
        usdg = new MockUSDG();
        reg = new SeerAgentRegistry(
            IERC20(address(usdg)),
            address(0),
            100e6,
            20e6,
            1 days,
            14 days,
            3,
            30 days,
            7 days,
            _maxWeight()
        );
        address[] memory s = new address[](2);
        s[0] = makeAddr("slasherA");
        s[1] = makeAddr("slasherB");
        panel = new MockPanel(address(reg));
        reg.bindSlashers(s, address(panel));
        handler = new RegistryHandler(reg, usdg, s);
        targetContract(address(handler));
        // One fixed sender. The handler pranks the real callers. On the default fork a
        // random sender costs one RPC call each.
        targetSender(makeAddr("fuzzSender"));
    }

    function _maxWeight() internal pure virtual returns (uint96) {
        return 0;
    }

    function _sum() internal view returns (uint256 stakeSum) {
        uint256 n = handler.ownerCount();
        for (uint256 i; i < n; ++i) {
            (uint96 stake,,,,,,,,) = reg.agents(handler.owners(i));
            stakeSum += stake;
        }
    }

    function afterInvariant() external view {
        string[12] memory n = [
            "join",
            "topUp",
            "withdrawFree",
            "requestExit",
            "withdraw",
            "acceptOperator",
            "lock",
            "unlock",
            "slash",
            "credit",
            "strike",
            "sync"
        ];
        for (uint256 i; i < n.length; ++i) {
            console.log(n[i], handler.ok(bytes32(bytes(n[i]))));
        }
    }

    function invariant_lockedLeStake() public view {
        uint256 n = handler.ownerCount();
        for (uint256 i; i < n; ++i) {
            (uint96 stake, uint96 locked,,,,,,,) = reg.agents(handler.owners(i));
            assertLe(locked, stake);
        }
    }

    function invariant_sumStakeEqTotal() public view {
        assertEq(_sum(), reg.totalStake());
    }

    function invariant_balanceCoversTotal() public view {
        assertGe(usdg.balanceOf(address(reg)), reg.totalStake());
    }

    function invariant_lockedBySumEqLocked() public view {
        uint256 n = handler.ownerCount();
        uint256 m = handler.slasherCount();
        for (uint256 i; i < n; ++i) {
            address o = handler.owners(i);
            (, uint96 locked,,,,,,,) = reg.agents(o);
            uint256 sum;
            for (uint256 j; j < m; ++j) {
                sum += reg.lockedBy(handler.slashers(j), o);
            }
            assertEq(sum, locked);
        }
    }

    function invariant_opLinksConsistent() public view {
        uint256 n = handler.ownerCount();
        for (uint256 i; i < n; ++i) {
            address o = handler.owners(i);
            (,, uint64 joinedAt,,,, address op,,) = reg.agents(o);
            if (op != address(0)) {
                assertEq(reg.ownerOfOp(op), o);
                assertEq(reg.resolve(op), o);
            }
            if (joinedAt != 0) assertEq(reg.ownerOfOp(o), address(0)); // never both
        }
    }

    /// The panel's tree total is the sum of the stored weights, and each owner's
    /// tree entry is its stored weight: 0 or its stake capped at MAX_WEIGHT.
    function invariant_treeTotalEqWeights() public view {
        uint256 n = handler.ownerCount();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            address o = handler.owners(i);
            (uint96 stake,,,,, uint96 w,,,) = reg.agents(o);
            assertEq(panel.stakeOf(o), w);
            assertEq(reg.weightOf(o), w);
            uint96 cap = reg.MAX_WEIGHT();
            assertTrue(w == 0 || w == (cap != 0 && stake > cap ? cap : stake));
            sum += w;
        }
        assertEq(panel.total(), sum);
    }
}

/// @notice The registry invariants with a weight cap of 150 USDG (MIN_STAKE 100).
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract SeerAgentRegistryCapInvariant is SeerAgentRegistryInvariant {
    function _maxWeight() internal pure override returns (uint96) {
        return 150e6;
    }
}
