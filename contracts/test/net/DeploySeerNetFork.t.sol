// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NodeAFork} from "test/seer/NodeAFork.sol";
import {DeploySeerNet} from "script/DeploySeerNet.s.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice Dry run of DeploySeerNet on a 46630 fork (no broadcast): the env config,
///         the checks, the deploy with the real drand quicknet key (its sample beacon
///         verifies on the fork's EIP-2537 precompiles), the binds, and node A's
///         admission of the adjudicator by its profileHash.
contract DeploySeerNetForkTest is NodeAFork {
    address internal constant MOCK_USDG = 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83;
    address internal constant IDENTITY = 0x8004A818BFB912233c491871b3d84c89A494BD9e;
    address internal constant REPUTATION = 0x8004B663056A597Dffe9eCcC1965A193B7388713;

    DeploySeerNet internal script;
    /// @dev drand quicknet round 34,766,536 (fetched 2026-12-12; see
    ///      script/drand-vectors.mjs), uncompressed.
    bytes internal constant SIG_34766536 =
        hex"000000000000000000000000000000000f7b2626e3d726af1e3561f783fbad0d22b579a369f588aec620633854bac9720fceb247c8ca9306ef8742e8b98cbe30"
        hex"0000000000000000000000000000000017322f4f30f1d6f877a2c6fffbd1911c97175320632492c5260f0f0d345f2883d9ee830cea2200141da9190afe94898b";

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
        assertTrue(d.registry.slasher(address(d.payouts)));
        assertFalse(d.registry.slasher(address(d.votes)));
        assertEq(d.registry.panel(), address(d.panel));
        assertEq(d.panel.registry(), address(d.registry));
        assertTrue(d.panel.isVotes(address(d.votes)));
        assertEq(address(d.payouts.votes()), address(d.votes));
        assertEq(address(d.votes.panel()), address(d.panel));
        assertEq(address(d.votes.payouts()), address(d.payouts));
        // drand quicknet
        assertEq(d.panel.GENESIS(), 1692803367);
        assertEq(d.panel.PERIOD(), 3);
        assertEq(keccak256(d.panel.publicKey()), keccak256(c.drandPk));
        assertTrue(d.panel.beacon(1000000) != bytes32(0));
        // A second real beacon verifies on the fork; a flipped bit does not.
        d.panel.verifyBeacon(34766536, SIG_34766536);
        assertEq(d.panel.beacon(34766536), keccak256(SIG_34766536));
        bytes memory bad = SIG_34766536;
        bad[127] ^= 0x01;
        vm.expectRevert();
        d.panel.verifyBeacon(34766535, bad);
        assertEq(address(d.registry.token()), MOCK_USDG);
        assertFalse(c.newToken);
        assertEq(address(d.mockToken), address(0));
        assertEq(c.maxWeight, 1000e6);
        assertEq(d.registry.MAX_WEIGHT(), 1000e6);
        assertEq(d.registry.IDENTITY(), IDENTITY);
        assertEq(d.registry.UNBOND(), 2 days);
        assertEq(address(d.adjudicator.registry()), address(d.registry));
        assertEq(d.adjudicator.NET_VETO(), 1 days);
        assertEq(address(d.lens.votes()), address(d.votes));
        assertEq(address(d.reputation.reputation()), REPUTATION);
        // The script's copies of the contract constants.
        assertEq(d.votes.ROUND(), 18 hours);
        assertEq(d.votes.PANEL_LAG(), 70 minutes);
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
        c.drandPeriod = 30; // not quicknet
        vm.expectRevert(bytes("drand values are not quicknet"));
        script.check(c);

        c = script.config();
        c.drandSampleRound = 1000001; // the sample signature is for 1,000,000
        vm.expectRevert(
            bytes("the drand sample beacon does not verify on this chain (EIP-2537 precompiles)")
        );
        script.check(c);

        c = script.config();
        c.identity = address(0xBEEF);
        vm.expectRevert(bytes("SEER_8004_IDENTITY has no code"));
        script.check(c);
    }

    /// SEER_NET_TOKEN unset or "new": the script deploys a new MockUSDG and every
    /// contract uses it. Set in memory (an env change would leak into other tests).
    function test_fork_newMockToken() public {
        (address t, bool fresh) = script.parseToken("new");
        assertTrue(fresh);
        assertEq(t, address(0));
        (t, fresh) = script.parseToken("");
        assertTrue(fresh);
        (t, fresh) = script.parseToken(vm.toString(MOCK_USDG));
        assertFalse(fresh);
        assertEq(t, MOCK_USDG);

        DeploySeerNet.Config memory c = script.config();
        c.token = address(0);
        c.newToken = true;
        script.check(c);
        DeploySeerNet.Deployed memory d = script.deploy(c);
        assertTrue(address(d.mockToken) != address(0));
        assertTrue(address(d.mockToken) != MOCK_USDG);
        assertEq(address(d.registry.token()), address(d.mockToken));
        assertEq(address(d.payouts.token()), address(d.mockToken));
        assertEq(d.mockToken.decimals(), 6);
        assertEq(d.mockToken.symbol(), "USDG");
        assertEq(d.mockToken.name(), "Mock USDG");
    }

    function test_fork_checkRefusesBadWeightCap() public {
        DeploySeerNet.Config memory c = script.config();
        c.maxWeight = c.minStake - 1;
        vm.expectRevert(bytes("SEER_MAX_WEIGHT must be 0 or at least SEER_MIN_STAKE"));
        script.check(c);
        c.maxWeight = 0;
        script.check(c);
    }

    /// SEER_DRAND_TEST=1 takes a local test key (fork tests only). The config is set
    /// in memory here: an env change would leak into the other tests.
    function test_fork_drandTestKey() public {
        DeploySeerNet.Config memory c = script.config();
        c.drandTest = true;
        c.drandPk = DrandTestKey.PK;
        c.drandGenesis = uint64(block.timestamp - 1 days);
        c.drandPeriod = 3;
        c.drandSampleRound = DrandTestKey.NOBLE_ROUND;
        c.drandSampleSig = DrandTestKey.NOBLE_SIG;
        script.check(c);
        DeploySeerNet.Deployed memory d = script.deploy(c);
        assertEq(keccak256(d.panel.publicKey()), keccak256(DrandTestKey.PK));
        c.allowTestAttester = false;
        c.attester = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;
        vm.expectRevert(
            bytes("SEER_DRAND_TEST needs a chain other than 46630, or SEER_ALLOW_TEST_ATTESTER=1")
        );
        script.check(c);
    }
}
