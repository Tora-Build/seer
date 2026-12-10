// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";
import {SeerNetReputation} from "src/net/SeerNetReputation.sol";
import {IReputationRegistry} from "src/net/IReputationRegistry.sol";

interface IFactoryBufferNet {
    function invalidationBuffer() external view returns (uint64);
}

interface IReputationIdentity {
    function getIdentityRegistry() external view returns (address);
}

/**
 * @notice Deploy the Seer agent network: SeerAgentRegistry, SeerNetAdjudicator (it
 *         creates SeerNetVotes), SeerNetLens and, when an ERC-8004 reputation
 *         registry is set, SeerNetReputation. It binds SeerNetVotes as the only
 *         slasher of the registry, so no admin is left.
 *
 *  Every address comes from the environment. There are no keys in this file. Sign
 *  with your own wallet (--ledger, --trezor, --account or --interactive).
 *
 *   SEER_NET_TOKEN=<address> SEER_MARKET_FACTORY=<address> SEER_ATTESTER=<address> \
 *   SEER_GUARDIAN=<address> SEER_FEE_RECIPIENT=<address> SEER_CHAIN_ID=46630 \
 *   forge script script/DeploySeerNet.s.sol \
 *     --rpc-url https://rpc.testnet.chain.robinhood.com \
 *     --sender <address> --interactive --broadcast
 *
 * Required environment (no defaults):
 *   SEER_CHAIN_ID        the chain you mean to deploy on. The script stops on any
 *                        other chain.
 *   SEER_NET_TOKEN       stake, bounty and bond token. 46630 testnet: Mock USDG
 *                        0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83 (approve and
 *                        Permit2 paths only), or real USDG
 *                        0x7E955252E15c84f5768B83c41a71F9eba181802F (EIP-3009 too).
 *   SEER_MARKET_FACTORY  node A MarketFactory.
 *   SEER_ATTESTER        IMD's oracle signing key. On 46630 another key needs
 *                        SEER_ALLOW_TEST_ATTESTER=1 (fork tests only).
 *   SEER_GUARDIAN        may veto an answer. The zero address needs
 *                        SEER_ALLOW_NO_GUARDIAN=1.
 *   SEER_FEE_RECIPIENT   the adjudicator's resolution recipient.
 *
 * Optional environment (defaults in brackets):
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
 *   SEER_COOL_OFF [7 days]. Amounts are in token units (USDG has 6 decimals).
 *
 * Permit2 is a constant in the contracts (0x000000000022D473030F116dDEE9F6B43aC78BA3,
 * the same on every chain). The script checks that it has code.
 *
 * After it runs, the node admin must call
 * MarketFactory.setAdjudicatorAllowed(<SeerNetAdjudicator>, true).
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

    struct Config {
        uint256 chainId;
        address token;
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
        bool allowNoGuardian;
        bool allowTestAttester;
    }

    struct Deployed {
        SeerAgentRegistry registry;
        SeerNetAdjudicator adjudicator;
        SeerNetVotes votes;
        SeerNetLens lens;
        SeerNetReputation reputation;
    }

    function config() public view returns (Config memory c) {
        c.chainId = vm.envUint("SEER_CHAIN_ID");
        c.token = vm.envAddress("SEER_NET_TOKEN");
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
        c.allowNoGuardian = vm.envOr("SEER_ALLOW_NO_GUARDIAN", false);
        c.allowTestAttester = vm.envOr("SEER_ALLOW_TEST_ATTESTER", false);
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

        console2.log("SeerAgentRegistry  ", address(d.registry));
        console2.log("SeerNetAdjudicator ", address(d.adjudicator));
        console2.log("SeerNetVotes       ", address(d.votes));
        console2.log("SeerNetLens        ", address(d.lens));
        console2.log("SeerNetReputation  ", address(d.reputation));
        console2.log("token              ", c.token);
        console2.log("market factory     ", c.marketFactory);
        console2.log("attester           ", c.attester);
        console2.log("guardian (0=none)  ", c.guardian);
        console2.log("fee recipient      ", c.recipient);
        console2.log("8004 identity      ", c.identity);
        console2.log("8004 reputation    ", c.reputation);
        console2.log("vetoSeconds        ", uint256(c.vetoSeconds));
        console2.log("challengeWindow    ", uint256(c.challengeWindow));
        console2.log("profileHash");
        console2.logBytes32(d.adjudicator.profileHash());
        // Agents scan NetOpened logs from here (seer-agent config.toml from_block).
        console2.log("from_block (agents)", block.number);
        if (address(d.reputation) != address(0)) {
            console2.log(
                "ERC-8004 readers: getSummary(agentId, [SeerNetReputation], \"seerResolve\", \"\")"
            );
        }
        console2.log(
            "Next: the node admin calls setAdjudicatorAllowed(<SeerNetAdjudicator>, true)."
        );
    }

    /// @notice The checks run() does before it deploys. Public so tests can call it.
    function check(Config memory c) public view {
        require(
            block.chainid == c.chainId,
            "wrong chain: SEER_CHAIN_ID does not match the RPC"
        );
        require(c.token.code.length != 0, "SEER_NET_TOKEN has no code");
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
        // The unbond must cover a whole vote: a lock is never released before claims.
        require(c.unbond >= 1 days, "SEER_UNBOND is too short");
        uint256 buffer = IFactoryBufferNet(c.marketFactory).invalidationBuffer();
        // V4 rule (configureMarket): the public has time to commit.
        require(
            buffer >= CREATOR_WINDOW + c.vetoSeconds + SETTLE_MARGIN + MIN_PUBLIC_TIME,
            "the factory's invalidation buffer is too short for SEER_VETO_SECONDS"
        );
        // Network rule: a round, its window, a challenge with a re-vote and one more
        // window, and the settle margin all fit before the timeout.
        require(
            buffer >= 2 * ROUND + 2 * uint256(c.challengeWindow) + SETTLE_MARGIN,
            "the factory's invalidation buffer is too short for SEER_CHALLENGE_SECONDS"
        );
    }

    /// @dev Called by run() under broadcast, and by tests directly.
    function deploy(Config memory c) public returns (Deployed memory d) {
        d.registry = new SeerAgentRegistry(
            IERC20(c.token),
            c.identity,
            c.minStake,
            c.lock,
            c.seniority,
            c.unbond,
            c.strikeLimit,
            c.strikeWindow,
            c.coolOff
        );
        d.adjudicator = new SeerNetAdjudicator(
            c.marketFactory,
            c.vetoSeconds,
            c.guardian,
            c.recipient,
            c.attester,
            c.maxValidity,
            c.challengeWindow,
            d.registry
        );
        d.votes = d.adjudicator.votes();
        address[] memory s = new address[](1);
        s[0] = address(d.votes);
        d.registry.bindSlashers(s);
        d.lens = new SeerNetLens(d.votes);
        if (c.reputation != address(0)) {
            d.reputation =
                new SeerNetReputation(d.votes, IReputationRegistry(c.reputation));
        }
    }
}
