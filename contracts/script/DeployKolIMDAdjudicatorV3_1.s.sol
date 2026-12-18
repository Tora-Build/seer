// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {KolIMDAdjudicatorV3_1} from "src/adjudicators/KolIMDAdjudicatorV3_1.sol";
import {DeployAuditAdjudicators} from "script/DeployAuditAdjudicators.s.sol";

/**
 * @notice Deploy KolIMDAdjudicatorV3_1 (KOL markets with Two sides). The older KOL
 *         adjudicators stay deployed and unchanged for the markets that use them.
 *
 *  Every address comes from the environment. There are no address defaults and no
 *  keys in this file. Sign with your own wallet (--ledger, --trezor or
 *  --interactive). This script never reads a private key.
 *
 *   SEER_MARKET_FACTORY=<address> SEER_ATTESTER=<address> SEER_GUARDIAN=<address> \
 *   KOL_FEE_RECIPIENT=<address> KOL_OPERATOR=<address> KOL_OLD_ADJUDICATOR=<address> \
 *   forge script script/DeployKolIMDAdjudicatorV3_1.s.sol \
 *     --rpc-url <rpc> --sender <address> --interactive --broadcast
 *
 * Required environment (no defaults):
 *   SEER_MARKET_FACTORY  node A MarketFactory.
 *   SEER_ATTESTER        IMD's oracle signing key. On 46630 a key other than IMD's
 *                        known key needs SEER_ALLOW_TEST_ATTESTER=1 (fork tests only).
 *   SEER_GUARDIAN        may veto an answer. The zero address (no guardian) needs
 *                        SEER_ALLOW_NO_GUARDIAN=1.
 *   KOL_FEE_RECIPIENT    resolution recipient.
 *   KOL_OPERATOR         F-48: a FRESH operator wallet, used only by the KOL operator
 *                        job. Not the guardian, not the fee recipient, and not the
 *                        live KolIMDAdjudicator's operator.
 *   KOL_OLD_ADJUDICATOR  the live KolIMDAdjudicator, to check that KOL_OPERATOR is
 *                        new. The zero address skips the check; unset is refused.
 *
 * Optional environment (defaults in brackets):
 *   SEER_VETO_SECONDS    veto window of a committed answer [3600]
 *   SEER_MAX_VALIDITY    longest certificate validity in seconds [86400]
 *
 * After it runs, the node admin must call
 * MarketFactory.setAdjudicatorAllowed(<printed address>, true).
 */
contract DeployKolIMDAdjudicatorV3_1 is Script {
    /// @dev Used only to check SEER_ATTESTER on chain 46630, never as a default.
    address constant IMD_ORACLE_SIGNER_46630 = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;

    function run() external returns (KolIMDAdjudicatorV3_1 kol) {
        uint256 veto = vm.envOr("SEER_VETO_SECONDS", uint256(3600));
        uint256 validity = vm.envOr("SEER_MAX_VALIDITY", uint256(86400));
        require(
            veto <= type(uint48).max && validity <= type(uint64).max,
            "a numeric setting is out of range"
        );
        require(
            vm.envExists("KOL_OLD_ADJUDICATOR"),
            "KOL_OLD_ADJUDICATOR is unset: the live KOL adjudicator, or the zero address to skip the check"
        );
        DeployAuditAdjudicators.Config memory c = config(
            vm.envAddress("SEER_MARKET_FACTORY"),
            vm.envAddress("SEER_ATTESTER"),
            vm.envAddress("SEER_GUARDIAN"),
            vm.envAddress("KOL_FEE_RECIPIENT"),
            vm.envAddress("KOL_OPERATOR"),
            vm.envAddress("KOL_OLD_ADJUDICATOR"),
            uint48(veto),
            uint64(validity),
            vm.envOr("SEER_ALLOW_NO_GUARDIAN", false)
        );
        if (block.chainid == 46630 && c.attester != IMD_ORACLE_SIGNER_46630) {
            require(
                vm.envOr("SEER_ALLOW_TEST_ATTESTER", false),
                "SEER_ATTESTER is not IMD's key on 46630"
            );
        }
        check(c);
        vm.startBroadcast();
        kol = deploy(c);
        vm.stopBroadcast();

        console2.log("KolIMDAdjudicatorV3_1   ", address(kol));
        console2.log("  profileHash");
        console2.logBytes32(kol.profileHash());
        console2.log("KOL operator            ", c.kolOperator);
        console2.log("KOL fee recipient       ", c.kolRecipient);
        console2.log("market factory          ", c.marketFactory);
        console2.log("attester                ", c.attester);
        console2.log("guardian (0=none)       ", c.guardian);
        console2.log("vetoSeconds             ", uint256(c.vetoSeconds));
        console2.log("maxValidity             ", uint256(c.maxValidity));
        console2.log("Next: the node admin calls setAdjudicatorAllowed(<address>, true).");
    }

    /// @notice The audit script's config with only the KOL contract on. The KOL fee
    ///         recipient also fills the Seer recipient field, which check() needs.
    function config(
        address marketFactory,
        address attester,
        address guardian,
        address kolRecipient,
        address kolOperator,
        address kolOld,
        uint48 vetoSeconds,
        uint64 maxValidity,
        bool allowNoGuardian
    ) public pure returns (DeployAuditAdjudicators.Config memory) {
        return DeployAuditAdjudicators.Config({
            marketFactory: marketFactory,
            attester: attester,
            guardian: guardian,
            seerRecipient: kolRecipient,
            kolRecipient: kolRecipient,
            kolOperator: kolOperator,
            kolOld: kolOld,
            vetoSeconds: vetoSeconds,
            maxValidity: maxValidity,
            seer: false,
            twoSides: false,
            kol: true,
            allowNoGuardian: allowNoGuardian
        });
    }

    /// @notice The audit script's checks (factory buffer, guardian, a fresh operator).
    function check(DeployAuditAdjudicators.Config memory c) public {
        new DeployAuditAdjudicators().check(c);
    }

    /// @dev Called by run() under broadcast, and by tests directly.
    function deploy(DeployAuditAdjudicators.Config memory c)
        public
        returns (KolIMDAdjudicatorV3_1)
    {
        return new KolIMDAdjudicatorV3_1(
            c.marketFactory,
            c.vetoSeconds,
            c.guardian,
            c.kolRecipient,
            c.attester,
            c.maxValidity,
            c.kolOperator
        );
    }
}
