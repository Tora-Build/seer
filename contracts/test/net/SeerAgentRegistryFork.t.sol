// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";

interface IMintable {
    function mint(address to, uint256 amount) external;
}

/// @notice Runs on a fork of Robinhood testnet (46630), the default `eth_rpc_url`.
///         Deploys the registry with the real USDG and the real ERC-8004
///         IdentityRegistry. Few RPC calls.
contract SeerAgentRegistryForkTest is Test {
    address constant USDG = 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83;
    address constant IDENTITY = 0x8004A818BFB912233c491871b3d84c89A494BD9e;

    SeerAgentRegistry reg;
    address owner = makeAddr("forkOwner");

    function setUp() public {
        if (block.chainid != 46630) vm.skip(true);
        reg = new SeerAgentRegistry(
            IERC20(USDG), IDENTITY, 100e6, 20e6, 1 days, 14 days, 3, 30 days, 7 days
        );
    }

    function test_fork_identityHasCode() public view {
        assertGt(IDENTITY.code.length, 0);
        assertGt(USDG.code.length, 0);
    }

    function test_fork_joinWithoutAgentId() public {
        // The testnet USDG has a public mint. If it does not, skip.
        try IMintable(USDG).mint(owner, 100e6) {}
        catch {
            vm.skip(true);
        }
        vm.startPrank(owner);
        IERC20(USDG).approve(address(reg), 100e6);
        reg.join(100e6, 0, "fork");
        vm.stopPrank();
        (uint96 stake,, uint64 joinedAt,,,,,) = reg.agents(owner);
        assertEq(stake, 100e6);
        assertEq(joinedAt, block.timestamp);
        assertEq(IERC20(USDG).balanceOf(address(reg)), 100e6);
        assertEq(reg.resolve(owner), owner);
    }

    function test_fork_unknownAgentIdReverts() public {
        // The real registry rejects an id that the caller does not hold.
        try IMintable(USDG).mint(owner, 100e6) {}
        catch {
            vm.skip(true);
        }
        vm.startPrank(owner);
        IERC20(USDG).approve(address(reg), 100e6);
        vm.expectRevert();
        reg.join(100e6, type(uint256).max, "fork");
        vm.stopPrank();
    }
}
