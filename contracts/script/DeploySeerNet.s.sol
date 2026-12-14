// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";
import {SeerNetReputation} from "src/net/SeerNetReputation.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {IReputationRegistry} from "src/net/IReputationRegistry.sol";
import {DrandBeacon} from "src/net/lib/DrandBeacon.sol";
import {MockUSDG} from "src/mocks/MockUSDG.sol";

interface IFactoryBufferNet {
    function invalidationBuffer() external view returns (uint64);
}

interface IReputationIdentity {
    function getIdentityRegistry() external view returns (address);
}

/**
 * @notice Deploy the Seer agent network: a new MockUSDG test token when asked,
 *         SeerAgentRegistry, SeerNetPanel (the stake
 *         tree and the drand quicknet check), SeerNetPayouts, SeerNetAdjudicator (it
 *         creates SeerNetVotes), SeerNetLens and, when an ERC-8004 reputation
 *         registry is set, SeerNetReputation. It binds SeerNetPayouts as the only
 *         slasher of the registry, the panel to the registry, and the votes to the
 *         panel and the payouts. Each bind is one time, so no admin is left.
 *
 *  Every address comes from the environment. There are no keys in this file. Sign
 *  with your own wallet (--ledger, --trezor, --account or --interactive).
 *
 *   SEER_NET_TOKEN=new SEER_MARKET_FACTORY=<address> SEER_ATTESTER=<address> \
 *   SEER_GUARDIAN=<address> SEER_FEE_RECIPIENT=<address> SEER_CHAIN_ID=46630 \
 *   forge script script/DeploySeerNet.s.sol \
 *     --rpc-url https://rpc.testnet.chain.robinhood.com \
 *     --sender <address> --interactive --broadcast
 *
 * Required environment (no defaults):
 *   SEER_CHAIN_ID        the chain you mean to deploy on. The script stops on any
 *                        other chain.
 *   SEER_MARKET_FACTORY  node A MarketFactory.
 *   SEER_ATTESTER        IMD's oracle signing key. On 46630 another key needs
 *                        SEER_ALLOW_TEST_ATTESTER=1 (fork tests only).
 *   SEER_GUARDIAN        may veto an answer. The zero address needs
 *                        SEER_ALLOW_NO_GUARDIAN=1.
 *   SEER_FEE_RECIPIENT   the adjudicator's resolution recipient.
 *
 * Optional environment (defaults in brackets):
 *   SEER_NET_TOKEN         stake, bounty and bond token [new]. Unset or "new": the
 *                          script deploys a new MockUSDG first (test token, public
 *                          mint, EIP-2612 and EIP-3009 like real USDG) and prints
 *                          its address. Else an address: real USDG on 46630 is
 *                          0x7E955252E15c84f5768B83c41a71F9eba181802F. The old Mock
 *                          USDG 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83 has no
 *                          EIP-2612 or EIP-3009 (approve and Permit2 only).
 *   SEER_8004_IDENTITY     ERC-8004 IdentityRegistry, checked at join [0 = no check].
 *                          46630: 0x8004A818BFB912233c491871b3d84c89A494BD9e
 *   SEER_8004_REPUTATION   ERC-8004 ReputationRegistry [0 = no SeerNetReputation].
 *                          46630: 0x8004B663056A597Dffe9eCcC1965A193B7388713
 *   SEER_VETO_SECONDS      IMD veto window, the override's safety period [3600]
 *   SEER_MAX_VALIDITY      longest certificate validity in seconds [86400]
 *   SEER_CHALLENGE_SECONDS veto and challenge window of a network answer [86400].
 *                          Use 7200 or more on mainnet.
 *   SEER_MIN_STAKE [100e6], SEER_LOCK [20e6], SEER_SENIORITY [1 day],
 *   SEER_UNBOND [2 days], SEER_STRIKE_LIMIT [3], SEER_STRIKE_WINDOW [30 days],
 *   SEER_COOL_OFF [7 days], SEER_MAX_WEIGHT [1000e6] (largest draw weight of one
 *   owner; 0 = no cap; else at least SEER_MIN_STAKE). Amounts are in token units
 *   (USDG has 6 decimals).
 *
 * drand quicknet (the panel's randomness) is fixed in this file: chain hash, public
 * key, genesis, period and one real beacon (round 1,000,000), all from
 *   https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/info
 *   https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/public/1000000
 * (fetched 2026-12-12; script/drand-vectors.mjs turns them into the EIP-2537 form).
 * The panel constructor verifies the beacon, so a wrong key cannot deploy. For a fork
 * test only, SEER_DRAND_TEST=1 takes SEER_DRAND_PK (256 bytes), SEER_DRAND_GENESIS,
 * SEER_DRAND_PERIOD, SEER_DRAND_SAMPLE_ROUND and SEER_DRAND_SAMPLE_SIG (128 bytes)
 * instead. It needs a chain other than 46630, or SEER_ALLOW_TEST_ATTESTER=1.
 *
 * Permit2 is a constant in the contracts (0x000000000022D473030F116dDEE9F6B43aC78BA3,
 * the same on every chain). The script checks that it has code.
 *
 * After it runs, the node admin must call
 * MarketFactory.setAdjudicatorAllowed(<SeerNetAdjudicator>, true). The script prints
 * the command and never sends it.
 */
contract DeploySeerNet is Script {
    /// @dev Used only to check SEER_ATTESTER on chain 46630, never as a default.
    address constant IMD_ORACLE_SIGNER_46630 = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    /// @dev Copies of the contracts' constants (the dry-run test checks they match).
    uint256 constant CREATOR_WINDOW = 12 hours;
    uint256 constant SETTLE_MARGIN = 1 days;
    uint256 constant MIN_PUBLIC_TIME = 1 days;
    uint256 constant ROUND = 18 hours;
    uint256 constant PANEL_LAG = 70 minutes;
    /// @dev Node A on 46630: the factory and its admin (for the printed command).
    address constant FACTORY_46630 = 0x7c807cE75011de0f66Cce10C61bD1FBCF5B72C09;
    address constant NODE_ADMIN_46630 = 0x826e65B6Bf3561E00d2653046764574389aD23A9;
    /// @dev The 2026-12-10 adjudicator that this network replaces.
    address constant OLD_ADJUDICATOR_46630 = 0x488486d3757c268E09f28455bAE347b5007D6fE8;

    /// @dev drand quicknet (see the header for the source).
    bytes32 constant QUICKNET_CHAIN_HASH =
        0x52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971;
    uint64 constant QUICKNET_GENESIS = 1692803367;
    uint64 constant QUICKNET_PERIOD = 3;
    /// @dev Compressed G2 key, as the info endpoint gives it.
    bytes constant QUICKNET_PK_COMPRESSED =
        hex"83cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d1064510d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a";
    /// @dev The same key, uncompressed (EIP-2537: x.c0, x.c1, y.c0, y.c1).
    bytes constant QUICKNET_PK = hex"000000000000000000000000000000000d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a"
        hex"0000000000000000000000000000000003cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d106451"
        hex"000000000000000000000000000000000e5db2b6bfbb01c867749cadffca88b36c24f3012ba09fc4d3022c5c37dce0f977d3adb5d183c7477c442b1f04515273"
        hex"0000000000000000000000000000000001a714f2edb74119a2f2b0d5a7c75ba902d163700a61bc224ededd8e63aef7be1aaf8e93d7a9718b047ccddb3eb5d68b";
    uint64 constant QUICKNET_SAMPLE_ROUND = 1000000;
    /// @dev Round 1,000,000: compressed 83ad29e4...088abe72, randomness b22aad47...d1440af3.
    bytes constant QUICKNET_SAMPLE_SIG = hex"0000000000000000000000000000000003ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72"
        hex"0000000000000000000000000000000001776ff7408b39c5f6f9fa50746efd7eea17fbb61f2e7b9c849ff0528e5a3deeedd029d0df345199963d75ba93b5a02a";

    struct Config {
        uint256 chainId;
        address token; // 0 with newToken (set by deploy)
        bool newToken; // deploy a new MockUSDG first
        address marketFactory;
        address attester;
        address guardian;
        address recipient;
        address identity;
        address reputation;
        uint48 vetoSeconds;
        uint64 maxValidity;
        uint64 challengeWindow;
        uint96 minStake;
        uint96 lock;
        uint64 seniority;
        uint64 unbond;
        uint8 strikeLimit;
        uint64 strikeWindow;
        uint64 coolOff;
        uint96 maxWeight;
        bool allowNoGuardian;
        bool allowTestAttester;
        // drand
        bool drandTest;
        bytes drandPk;
        uint64 drandGenesis;
        uint64 drandPeriod;
        uint64 drandSampleRound;
        bytes drandSampleSig;
    }

    struct Deployed {
        MockUSDG mockToken; // 0 unless SEER_NET_TOKEN was unset or "new"
        SeerAgentRegistry registry;
        SeerNetPanel panel;
        SeerNetPayouts payouts;
        SeerNetAdjudicator adjudicator;
        SeerNetVotes votes;
        SeerNetLens lens;
        SeerNetReputation reputation;
    }

    function config() public view returns (Config memory c) {
        c.chainId = vm.envUint("SEER_CHAIN_ID");
        (c.token, c.newToken) =
            parseToken(vm.envOr("SEER_NET_TOKEN", string("new")));
        c.marketFactory = vm.envAddress("SEER_MARKET_FACTORY");
        c.attester = vm.envAddress("SEER_ATTESTER");
        c.guardian = vm.envAddress("SEER_GUARDIAN");
        c.recipient = vm.envAddress("SEER_FEE_RECIPIENT");
        c.identity = vm.envOr("SEER_8004_IDENTITY", address(0));
        c.reputation = vm.envOr("SEER_8004_REPUTATION", address(0));
        c.vetoSeconds = uint48(_num("SEER_VETO_SECONDS", 3600, type(uint48).max));
        c.maxValidity = uint64(_num("SEER_MAX_VALIDITY", 86400, type(uint64).max));
        c.challengeWindow =
            uint64(_num("SEER_CHALLENGE_SECONDS", 1 days, type(uint64).max));
        c.minStake = uint96(_num("SEER_MIN_STAKE", 100e6, type(uint96).max));
        c.lock = uint96(_num("SEER_LOCK", 20e6, type(uint96).max));
        c.seniority = uint64(_num("SEER_SENIORITY", 1 days, type(uint64).max));
        c.unbond = uint64(_num("SEER_UNBOND", 2 days, type(uint64).max));
        c.strikeLimit = uint8(_num("SEER_STRIKE_LIMIT", 3, type(uint8).max));
        c.strikeWindow = uint64(_num("SEER_STRIKE_WINDOW", 30 days, type(uint64).max));
        c.coolOff = uint64(_num("SEER_COOL_OFF", 7 days, type(uint64).max));
        c.maxWeight = uint96(_num("SEER_MAX_WEIGHT", 1000e6, type(uint96).max));
        c.allowNoGuardian = vm.envOr("SEER_ALLOW_NO_GUARDIAN", false);
        c.allowTestAttester = vm.envOr("SEER_ALLOW_TEST_ATTESTER", false);
        c.drandTest = vm.envOr("SEER_DRAND_TEST", false);
        if (c.drandTest) {
            c.drandPk = vm.envBytes("SEER_DRAND_PK");
            c.drandGenesis = uint64(vm.envUint("SEER_DRAND_GENESIS"));
            c.drandPeriod = uint64(vm.envUint("SEER_DRAND_PERIOD"));
            c.drandSampleRound = uint64(vm.envUint("SEER_DRAND_SAMPLE_ROUND"));
            c.drandSampleSig = vm.envBytes("SEER_DRAND_SAMPLE_SIG");
        } else {
            c.drandPk = QUICKNET_PK;
            c.drandGenesis = QUICKNET_GENESIS;
            c.drandPeriod = QUICKNET_PERIOD;
            c.drandSampleRound = QUICKNET_SAMPLE_ROUND;
            c.drandSampleSig = QUICKNET_SAMPLE_SIG;
        }
    }

    /// @notice SEER_NET_TOKEN: "" or "new" means deploy a new MockUSDG (token 0),
    ///         else an address.
    function parseToken(string memory t) public pure returns (address, bool) {
        if (bytes(t).length == 0 || keccak256(bytes(t)) == keccak256("new")) {
            return (address(0), true);
        }
        return (vm.parseAddress(t), false);
    }

    function _num(string memory key, uint256 dflt, uint256 max)
        internal
        view
        returns (uint256 v)
    {
        v = vm.envOr(key, dflt);
        require(v <= max, string.concat(key, " is out of range"));
    }

    function run() external returns (Deployed memory d) {
        Config memory c = config();
        check(c);
        vm.startBroadcast();
        d = deploy(c);
        vm.stopBroadcast();

        if (c.newToken) {
            console2.log("MockUSDG (new)     ", address(d.mockToken));
        }
        console2.log("SeerAgentRegistry  ", address(d.registry));
        console2.log("SeerNetPanel       ", address(d.panel));
        console2.log("SeerNetPayouts     ", address(d.payouts));
        console2.log("SeerNetAdjudicator ", address(d.adjudicator));
        console2.log("SeerNetVotes       ", address(d.votes));
        console2.log("SeerNetLens        ", address(d.lens));
        console2.log("SeerNetReputation  ", address(d.reputation));
        console2.log("token              ", address(d.registry.token()));
        console2.log("market factory     ", c.marketFactory);
        console2.log("attester           ", c.attester);
        console2.log("guardian (0=none)  ", c.guardian);
        console2.log("fee recipient      ", c.recipient);
        console2.log("8004 identity      ", c.identity);
        console2.log("8004 reputation    ", c.reputation);
        console2.log("vetoSeconds        ", uint256(c.vetoSeconds));
        console2.log("challengeWindow    ", uint256(c.challengeWindow));
        console2.log("maxWeight (0=none) ", uint256(c.maxWeight));
        console2.log("drand genesis      ", uint256(c.drandGenesis));
        console2.log("drand period       ", uint256(c.drandPeriod));
        if (!c.drandTest) {
            console2.log("drand chain hash (quicknet)");
            console2.logBytes32(QUICKNET_CHAIN_HASH);
        } else {
            console2.log("drand: TEST KEY (SEER_DRAND_TEST=1), not quicknet");
        }
        console2.log("profileHash");
        console2.logBytes32(d.adjudicator.profileHash());
        // Agents scan NetOpened logs from the deploy block (seer-agent config.toml
        // from_block). On an Arbitrum chain block.number is the L1 block, so it is
        // not printed: use the blockNumber of the first receipt in the broadcast file.
        console2.log(
            "from_block (agents): blockNumber of the first receipt in broadcast/DeploySeerNet.s.sol/<chain id>/run-latest.json"
        );
        if (address(d.reputation) != address(0)) {
            console2.log(
                "ERC-8004 readers: getSummary(agentId, [SeerNetReputation], \"seerResolve\", \"\")"
            );
        }
        _printNext(c, address(d.adjudicator));
    }

    /// @dev Prints the node admin's command. This script never sends it.
    function _printNext(Config memory c, address adjudicator) internal pure {
        if (c.marketFactory != FACTORY_46630) {
            console2.log(
                "Next: the node admin calls setAdjudicatorAllowed(<SeerNetAdjudicator>, true)."
            );
            return;
        }
        console2.log(
            string.concat(
                "Next (node admin ",
                vm.toString(NODE_ADMIN_46630),
                " signs, not this script):"
            )
        );
        console2.log(
            string.concat(
                "cast send ",
                vm.toString(FACTORY_46630),
                " \"setAdjudicatorAllowed(address,bool)\" ",
                vm.toString(adjudicator),
                " true --rpc-url https://rpc.testnet.chain.robinhood.com --from ",
                vm.toString(NODE_ADMIN_46630),
                " --ledger"
            )
        );
        console2.log(
            string.concat(
                "Optional, after the new one works: the same call with the 2026-12-10 adjudicator ",
                vm.toString(OLD_ADJUDICATOR_46630),
                " and false."
            )
        );
    }

    /// @notice The checks run() does before it deploys. Public so tests can call it.
    function check(Config memory c) public view {
        require(
            block.chainid == c.chainId,
            "wrong chain: SEER_CHAIN_ID does not match the RPC"
        );
        require(c.newToken || c.token.code.length != 0, "SEER_NET_TOKEN has no code");
        require(PERMIT2.code.length != 0, "Permit2 has no code on this chain");
        require(c.marketFactory.code.length != 0, "SEER_MARKET_FACTORY has no code");
        require(c.attester != address(0), "SEER_ATTESTER is zero");
        require(c.recipient != address(0), "SEER_FEE_RECIPIENT is zero");
        require(
            c.guardian != address(0) || c.allowNoGuardian,
            "SEER_GUARDIAN is zero: set SEER_ALLOW_NO_GUARDIAN=1 to deploy with no guardian"
        );
        if (block.chainid == 46630 && c.attester != IMD_ORACLE_SIGNER_46630) {
            require(c.allowTestAttester, "SEER_ATTESTER is not IMD's key on 46630");
        }
        if (c.identity != address(0)) {
            require(c.identity.code.length != 0, "SEER_8004_IDENTITY has no code");
        }
        if (c.reputation != address(0)) {
            require(c.reputation.code.length != 0, "SEER_8004_REPUTATION has no code");
            if (c.identity != address(0)) {
                require(
                    IReputationIdentity(c.reputation).getIdentityRegistry() == c.identity,
                    "SEER_8004_REPUTATION does not use SEER_8004_IDENTITY"
                );
            }
        }
        require(
            c.vetoSeconds >= 1 hours,
            "SEER_VETO_SECONDS is below the 1 hour safety period"
        );
        require(c.challengeWindow != 0, "SEER_CHALLENGE_SECONDS is zero");
        require(
            c.lock != 0 && c.lock <= c.minStake, "SEER_LOCK must be 1..SEER_MIN_STAKE"
        );
        require(
            c.maxWeight == 0 || c.maxWeight >= c.minStake,
            "SEER_MAX_WEIGHT must be 0 or at least SEER_MIN_STAKE"
        );
        // The unbond must cover a whole vote: a lock is never released before claims.
        require(c.unbond >= 1 days, "SEER_UNBOND is too short");
        if (c.drandTest) {
            require(
                block.chainid != 46630 || c.allowTestAttester,
                "SEER_DRAND_TEST needs a chain other than 46630, or SEER_ALLOW_TEST_ATTESTER=1"
            );
        } else {
            require(
                keccak256(c.drandPk) == keccak256(QUICKNET_PK)
                    && c.drandGenesis == QUICKNET_GENESIS
                    && c.drandPeriod == QUICKNET_PERIOD,
                "drand values are not quicknet"
            );
        }
        // The EIP-2537 precompiles (0x0b, 0x0f, 0x10) must answer: the sample beacon
        // must verify on this chain.
        require(
            DrandBeacon.verify(c.drandSampleRound, c.drandSampleSig, c.drandPk),
            "the drand sample beacon does not verify on this chain (EIP-2537 precompiles)"
        );
        uint256 buffer = IFactoryBufferNet(c.marketFactory).invalidationBuffer();
        // V4 rule (configureMarket): the public has time to commit.
        require(
            buffer >= CREATOR_WINDOW + c.vetoSeconds + SETTLE_MARGIN + MIN_PUBLIC_TIME,
            "the factory's invalidation buffer is too short for SEER_VETO_SECONDS"
        );
        // Network rule: a round (with its panel wait), its window, a challenge with
        // a re-vote (and its panel wait) and one more window, and the settle margin
        // all fit before the timeout.
        require(
            buffer
                >= 2 * (ROUND + PANEL_LAG) + 2 * uint256(c.challengeWindow)
                    + SETTLE_MARGIN,
            "the factory's invalidation buffer is too short for SEER_CHALLENGE_SECONDS"
        );
    }

    /// @dev Called by run() under broadcast, and by tests directly.
    function deploy(Config memory c) public returns (Deployed memory d) {
        address token = c.token;
        if (c.newToken) {
            d.mockToken = new MockUSDG();
            token = address(d.mockToken);
        }
        d.registry = new SeerAgentRegistry(
            IERC20(token),
            c.identity,
            c.minStake,
            c.lock,
            c.seniority,
            c.unbond,
            c.strikeLimit,
            c.strikeWindow,
            c.coolOff,
            c.maxWeight
        );
        d.panel = new SeerNetPanel(
            address(d.registry),
            c.drandPk,
            c.drandGenesis,
            c.drandPeriod,
            c.drandSampleRound,
            c.drandSampleSig
        );
        d.payouts = new SeerNetPayouts(d.registry);
        d.adjudicator = new SeerNetAdjudicator(
            c.marketFactory,
            c.vetoSeconds,
            c.guardian,
            c.recipient,
            c.attester,
            c.maxValidity,
            c.challengeWindow,
            d.registry,
            ISeerNetPanel(address(d.panel)),
            ISeerNetPayouts(address(d.payouts))
        );
        d.votes = d.adjudicator.votes();
        d.payouts.bindVotes(address(d.votes));
        address[] memory v = new address[](1);
        v[0] = address(d.votes);
        d.panel.bindVotes(v);
        address[] memory s = new address[](1);
        s[0] = address(d.payouts);
        d.registry.bindSlashers(s, address(d.panel));
        d.lens = new SeerNetLens(d.votes);
        if (c.reputation != address(0)) {
            d.reputation =
                new SeerNetReputation(d.votes, IReputationRegistry(c.reputation));
        }
    }
}
