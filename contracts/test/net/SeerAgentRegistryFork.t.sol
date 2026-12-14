// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {IPermit2} from "src/net/IPermit2.sol";

interface IMintable {
    function mint(address to, uint256 amount) external;
}

/// @notice Runs on a fork of Robinhood testnet (46630), the default `eth_rpc_url`.
///         Deploys the registry with the real USDG and the real ERC-8004
///         IdentityRegistry. Few RPC calls.
contract SeerAgentRegistryForkTest is Test {
    address constant USDG = 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83;
    address constant IDENTITY = 0x8004A818BFB912233c491871b3d84c89A494BD9e;
    /// @dev Real USDG (EIP-3009, domain "Global Dollar", version "1").
    address constant REAL_USDG = 0x7E955252E15c84f5768B83c41a71F9eba181802F;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    SeerAgentRegistry reg;
    address owner = makeAddr("forkOwner");

    function setUp() public {
        if (block.chainid != 46630) vm.skip(true);
        reg = new SeerAgentRegistry(
            IERC20(USDG), IDENTITY, 100e6, 20e6, 1 days, 14 days, 3, 30 days, 7 days,
            0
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
        (uint96 stake,, uint64 joinedAt,,,,,,) = reg.agents(owner);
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

    /// @notice Real Permit2 with the Mock USDG: a relayer joins for the owner, and
    ///         the operator binding comes from the witness.
    function test_fork_joinWithRealPermit2() public {
        (address o, uint256 pk) = makeAddrAndKey("forkPermit2Owner");
        address op = makeAddr("forkOp");
        try IMintable(USDG).mint(o, 100e6) {}
        catch {
            vm.skip(true);
        }
        vm.prank(o);
        IERC20(USDG).approve(PERMIT2, type(uint256).max);

        uint256 dl = block.timestamp + 1 hours;
        bytes32 witness = keccak256(
            abi.encode(reg.STAKE_WITNESS_TYPEHASH(), op, uint256(0), uint256(100e6))
        );
        bytes32 dataHash = keccak256(
            abi.encode(
                keccak256(
                    "PermitWitnessTransferFrom(TokenPermissions permitted,address spender,uint256 nonce,uint256 deadline,SeerStake witness)SeerStake(address operator,uint256 agentId,uint256 amount)TokenPermissions(address token,uint256 amount)"
                ),
                keccak256(
                    abi.encode(
                        keccak256("TokenPermissions(address token,uint256 amount)"),
                        USDG,
                        uint256(100e6)
                    )
                ),
                address(reg),
                uint256(77),
                dl,
                witness
            )
        );
        bytes32 digest = keccak256(
            abi.encodePacked("\x19\x01", IPermit2(PERMIT2).DOMAIN_SEPARATOR(), dataHash)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(op);
        reg.joinWithPermit2(o, 100e6, 0, op, 77, dl, abi.encodePacked(r, s, v));
        (uint96 stake,,,,,,,,) = reg.agents(o);
        assertEq(stake, 100e6);
        assertEq(reg.resolve(op), o);
    }

    /// @notice Real USDG with EIP-3009: a relayer joins for the owner. Uses deal()
    ///         for the balance. Skips if deal cannot find the balance slot.
    function test_fork_joinWithRealUsdg3009() public {
        (address o, uint256 pk) = makeAddrAndKey("fork3009Owner");
        SeerAgentRegistry r3009 = new SeerAgentRegistry(
            IERC20(REAL_USDG), IDENTITY, 100e6, 20e6, 1 days, 2 days, 3, 30 days, 7 days,
            0
        );
        try this.dealUsdg(o, 100e6) {}
        catch {
            vm.skip(true);
        }
        if (IERC20(REAL_USDG).balanceOf(o) != 100e6) vm.skip(true);

        bytes32 salt = keccak256("fork");
        bytes32 nonce = r3009.joinNonce(o, address(0), 0, 100e6, salt);
        uint256 vb = block.timestamp + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                // Domain "Global Dollar", version "1", checked on chain.
                bytes32(
                    0xb1debe91e09d82163fd9cddaab89359061c0671664e1611258a3c3de7c2d950b
                ),
                keccak256(
                        abi.encode(
                            keccak256(
                                "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
                            ),
                            o,
                            address(r3009),
                            uint256(100e6),
                            uint256(0),
                            vb,
                            nonce
                        )
                    )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);

        vm.prank(makeAddr("forkRelayer"));
        r3009.joinWithAuthorization(
            o, 100e6, 0, address(0), SeerAgentRegistry.Auth(0, vb, salt, v, r, s)
        );
        (uint96 stake,,,,,,,,) = r3009.agents(o);
        assertEq(stake, 100e6);
        assertEq(IERC20(REAL_USDG).balanceOf(address(r3009)), 100e6);
    }

    function dealUsdg(address to, uint256 amount) external {
        deal(REAL_USDG, to, amount);
    }
}
