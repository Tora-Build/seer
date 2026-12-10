// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {KolIMDAdjudicator} from "src/adjudicators/KolIMDAdjudicator.sol";

/**
 * @notice Deploy the KOL markets' adjudicator: KolIMDAdjudicator (profile
 *         "imd-sqf-commit-kol"). An independent operator commits each market's IMD
 *         request during the hour after its deadline; then anyone may. Every
 *         market's panel is 5 agents, quorum 3. Every setting is fixed at
 *         deployment; there is no owner and no setup step.
 *
 *   KOL_OPERATOR=<address> KOL_GUARDIAN=<address> KOL_FEE_RECIPIENT=<address> \
 *   forge script script/DeployKolIMDAdjudicator.s.sol \
 *     --rpc-url https://rpc.testnet.chain.robinhood.com \
 *     --sender <address> --interactive --broadcast
 *
 * Required environment (no defaults):
 *   KOL_OPERATOR       commits each market's request first. A wallet that creates no
 *                      KOL market and is not the guardian.
 *   KOL_GUARDIAN       may veto an answer and allow one retry, on every market. A key
 *                      only you hold; the full zero address = no guardian.
 *   KOL_FEE_RECIPIENT  the adjudicator's resolution recipient.
 *
 * Optional environment (defaults in brackets), as DeployIMDAdjudicator:
 *   SEER_MARKET_FACTORY  node A MarketFactory on 46630 [0x7c807cE7…2C09]
 *   SEER_VETO_SECONDS    veto window [3600]
 *   SEER_MAX_VALIDITY    longest certificate validity in seconds [86400]
 *   SEER_ATTESTER        the oracle signing key [IMD's 0x5598…2982]; on chain 46630 a
 *                        different key needs SEER_ALLOW_TEST_ATTESTER=1 (fork tests only)
 *
 * After it runs, the node admin must call
 * MarketFactory.setAdjudicatorAllowed(<printed address>, true). The pages route new
 * KOL markets to it only once its address and operator are pinned in
 * packages/core/src/kol/kol-config.mjs.
 */
contract DeployKolIMDAdjudicator is Script {
    address constant NODE_A_MARKET_FACTORY = 0x7c807cE75011de0f66Cce10C61bD1FBCF5B72C09;
    address constant IMD_ORACLE_SIGNER = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;
    struct Config {
        address marketFactory;
        address recipient;
        address guardian;
        address attester;
        uint48 vetoSeconds;
        uint64 maxValidity;
        address operator;
    }

    function run() external returns (KolIMDAdjudicator adj) {
        vm.startBroadcast();
        uint256 veto = vm.envOr("SEER_VETO_SECONDS", uint256(3600));
        uint256 validity = vm.envOr("SEER_MAX_VALIDITY", uint256(86400));
        require(veto <= type(uint48).max && validity <= type(uint64).max, "a numeric setting is out of range");
        Config memory c = Config({
            marketFactory: vm.envOr("SEER_MARKET_FACTORY", NODE_A_MARKET_FACTORY),
            recipient: vm.envAddress("KOL_FEE_RECIPIENT"),
            guardian: vm.envAddress("KOL_GUARDIAN"),
            attester: vm.envOr("SEER_ATTESTER", IMD_ORACLE_SIGNER),
            vetoSeconds: uint48(veto),
            maxValidity: uint64(validity),
            operator: vm.envAddress("KOL_OPERATOR")
        });
        if (block.chainid == 46630 && c.attester != IMD_ORACLE_SIGNER) {
            require(vm.envOr("SEER_ALLOW_TEST_ATTESTER", false), "SEER_ATTESTER is not IMD's key on 46630");
        }
        adj = deploy(c);
        vm.stopBroadcast();

        console2.log("KolIMDAdjudicator", address(adj));
        console2.log("operator        ", c.operator);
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
    function deploy(Config memory c) public returns (KolIMDAdjudicator adj) {
        adj = new KolIMDAdjudicator(
            c.marketFactory, c.vetoSeconds, c.guardian, c.recipient, c.attester, c.maxValidity, c.operator
        );
    }
}
