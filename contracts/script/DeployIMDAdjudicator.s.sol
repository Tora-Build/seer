// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";

/**
 * @notice Deploy Seer's adjudicator for UC1 and UC2: SeerIMDAdjudicator, one
 *         committed IMD request per market (profile "imd-sqf-commit"). Every setting
 *         is fixed at deployment; there is no owner and no setup step. Each
 *         market's resolver is its creator, so there is no resolver setting.
 *         Profile V3 adds the bell (an early YES) to each market that chooses it at
 *         creation: its type config ends with bool bell. A bell answer has a 1-day
 *         veto window.
 *
 *   SEER_GUARDIAN=<address> forge script script/DeployIMDAdjudicator.s.sol \
 *     --rpc-url https://rpc.testnet.chain.robinhood.com \
 *     --sender <address> --interactive --broadcast
 *
 * Required environment:
 *   SEER_GUARDIAN        may veto an answer and allow one retry, on every market.
 *                        A key only you hold, not a market creator; the full zero
 *                        address = no guardian. There is no default:
 *                        a public key here would let anyone veto any market.
 *
 * Optional environment (defaults in brackets):
 *   SEER_MARKET_FACTORY  node A MarketFactory on 46630 [0x7c807cE7…2C09]
 *   SEER_FEE_RECIPIENT   the adjudicator's resolution recipient [broadcaster]
 *   SEER_VETO_SECONDS    veto window [3600]
 *   SEER_MAX_VALIDITY    longest certificate validity in seconds [86400]
 *   SEER_ATTESTER        the oracle signing key [IMD's 0x5598…2982]; on chain 46630 a
 *                        different key needs SEER_ALLOW_TEST_ATTESTER=1 (fork tests only)
 *
 * The panel size and quorum are not here: each market's creator sets them (panel 2
 * to 100, quorum 2 to the panel).
 *
 * The attester is IMD's oracle signing key. After it runs, the node admin must
 * call MarketFactory.setAdjudicatorAllowed(<printed address>, true).
 */
contract DeployIMDAdjudicator is Script {
    address constant NODE_A_MARKET_FACTORY = 0x7c807cE75011de0f66Cce10C61bD1FBCF5B72C09;
    address constant IMD_ORACLE_SIGNER = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;
    struct Config {
        address marketFactory;
        address recipient;
        address guardian;
        address attester;
        uint48 vetoSeconds;
        uint64 maxValidity;
    }

    function run() external returns (SeerIMDAdjudicator adj) {
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        uint256 veto = vm.envOr("SEER_VETO_SECONDS", uint256(3600));
        uint256 validity = vm.envOr("SEER_MAX_VALIDITY", uint256(86400));
        require(veto <= type(uint48).max && validity <= type(uint64).max, "a numeric setting is out of range");
        Config memory c = Config({
            marketFactory: vm.envOr("SEER_MARKET_FACTORY", NODE_A_MARKET_FACTORY),
            recipient: vm.envOr("SEER_FEE_RECIPIENT", me),
            guardian: vm.envAddress("SEER_GUARDIAN"),
            attester: vm.envOr("SEER_ATTESTER", IMD_ORACLE_SIGNER),
            vetoSeconds: uint48(veto),
            maxValidity: uint64(validity)
        });
        if (block.chainid == 46630 && c.attester != IMD_ORACLE_SIGNER) {
            require(vm.envOr("SEER_ALLOW_TEST_ATTESTER", false), "SEER_ATTESTER is not IMD's key on 46630");
        }
        adj = deploy(c);
        vm.stopBroadcast();

        console2.log("SeerIMDAdjudicator", address(adj));
        console2.log("fee recipient   ", c.recipient);
        console2.log("guardian (0=none)", c.guardian);
        console2.log("attester        ", c.attester);
        console2.log("maxValidity     ", uint256(c.maxValidity));
        console2.log("vetoSeconds     ", uint256(c.vetoSeconds));
        console2.log("profileHash");
        console2.logBytes32(adj.profileHash());
        console2.log("Next: the node admin calls setAdjudicatorAllowed(<address>, true).");
    }

    /// @dev Called by run() under broadcast, and by tests directly.
    function deploy(Config memory c) public returns (SeerIMDAdjudicator adj) {
        adj = new SeerIMDAdjudicator(
            c.marketFactory, c.vetoSeconds, c.guardian, c.recipient, c.attester, c.maxValidity
        );
    }
}
