// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "test/seer/NodeAFork.sol";
import {DeploySeerNet} from "script/DeploySeerNet.s.sol";

/// @notice Dry run of DeploySeerNet on a 46630 fork (no broadcast): the env config,
///         the checks, the deploy, the slasher binding, and node A's admission of
///         the adjudicator by its profileHash.
contract DeploySeerNetForkTest is NodeAFork {
    address internal constant MOCK_USDG = 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83;
    address internal constant IDENTITY = 0x8004A818BFB912233c491871b3d84c89A494BD9e;
    address internal constant REPUTATION = 0x8004B663056A597Dffe9eCcC1965A193B7388713;

    DeploySeerNet internal script;

    function setUp() public override {
        super.setUp();
        script = new DeploySeerNet();
        vm.setEnv("SEER_CHAIN_ID", "46630");
        vm.setEnv("SEER_NET_TOKEN", vm.toString(MOCK_USDG));
        vm.setEnv("SEER_MARKET_FACTORY", vm.toString(address(mf)));
        vm.setEnv("SEER_ATTESTER", vm.toString(address(0xA77E)));
        vm.setEnv("SEER_ALLOW_TEST_ATTESTER", "true");
        vm.setEnv("SEER_GUARDIAN", vm.toString(address(0x6A4D)));
        vm.setEnv("SEER_FEE_RECIPIENT", vm.toString(address(0xFEE5)));
        vm.setEnv("SEER_8004_IDENTITY", vm.toString(IDENTITY));
        vm.setEnv("SEER_8004_REPUTATION", vm.toString(REPUTATION));
    }

    function test_fork_deployDryRun() public {
        DeploySeerNet.Config memory c = script.config();
        assertEq(c.unbond, 2 days);
        assertEq(c.minStake, 100e6);
        assertEq(c.lock, 20e6);
        assertEq(c.challengeWindow, 1 days);
        script.check(c);
        DeploySeerNet.Deployed memory d = script.deploy(c);

        assertTrue(d.registry.bound());
        assertTrue(d.registry.slasher(address(d.votes)));
        assertEq(address(d.registry.token()), MOCK_USDG);
        assertEq(d.registry.IDENTITY(), IDENTITY);
        assertEq(d.registry.UNBOND(), 2 days);
        assertEq(address(d.adjudicator.registry()), address(d.registry));
        assertEq(d.adjudicator.NET_VETO(), 1 days);
        assertEq(address(d.lens.votes()), address(d.votes));
        assertEq(address(d.reputation.reputation()), REPUTATION);
        // The script's copies of the contract constants.
        assertEq(d.votes.ROUND(), 18 hours);
        assertEq(d.adjudicator.SETTLE_MARGIN(), 1 days);
        assertEq(d.adjudicator.CREATOR_WINDOW(), 12 hours);
        assertEq(d.adjudicator.MIN_PUBLIC_TIME(), 1 days);

        _admit(address(d.adjudicator), address(0xE80B));
        assertEq(mf.admittedProfileHash(address(d.adjudicator)), d.adjudicator.profileHash());
    }

    function test_fork_checkRefusesBadConfig() public {
        DeploySeerNet.Config memory c = script.config();
        c.chainId = 1;
        vm.expectRevert(bytes("wrong chain: SEER_CHAIN_ID does not match the RPC"));
        script.check(c);

        c = script.config();
        c.allowTestAttester = false;
        vm.expectRevert(bytes("SEER_ATTESTER is not IMD's key on 46630"));
        script.check(c);

        c = script.config();
        c.challengeWindow = 3 days; // 2 x 18 h + 2 x 3 d + 1 d > 7 d
        vm.expectRevert(bytes("the factory's invalidation buffer is too short for SEER_CHALLENGE_SECONDS"));
        script.check(c);

        c = script.config();
        c.identity = address(0xBEEF);
        vm.expectRevert(bytes("SEER_8004_IDENTITY has no code"));
        script.check(c);
    }
}
