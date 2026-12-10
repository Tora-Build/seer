// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Script, console2} from "forge-std/Script.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";
import {TwoSidesIMDAdjudicatorV3} from "src/adjudicators/TwoSidesIMDAdjudicatorV3.sol";
import {KolIMDAdjudicatorV3} from "src/adjudicators/KolIMDAdjudicatorV3.sol";

interface IOldKolAdjudicator {
    function operator() external view returns (address);
}

interface IFactoryBuffer {
    function invalidationBuffer() external view returns (uint64);
}

/**
 * @notice Deploy the adjudicators that fix the 2026-12-08 audit: SeerIMDAdjudicatorV4,
 *         TwoSidesIMDAdjudicatorV3 and KolIMDAdjudicatorV3. The live adjudicators
 *         stay deployed and unchanged for the markets that use them.
 *
 *  Every address comes from the environment. There are no address defaults and no
 *  keys in this file. Sign with your own wallet (--ledger, --trezor or
 *  --interactive). This script never reads a private key.
 *
 *   SEER_MARKET_FACTORY=<address> SEER_ATTESTER=<address> SEER_GUARDIAN=<address> \
 *   SEER_FEE_RECIPIENT=<address> KOL_FEE_RECIPIENT=<address> KOL_OPERATOR=<address> \
 *   KOL_OLD_ADJUDICATOR=<address> \
 *   forge script script/DeployAuditAdjudicators.s.sol \
 *     --rpc-url https://rpc.testnet.chain.robinhood.com \
 *     --sender <address> --interactive --broadcast
 *
 * Required environment (no defaults):
 *   SEER_MARKET_FACTORY  node A MarketFactory.
 *   SEER_ATTESTER        IMD's oracle signing key. On 46630 a key other than IMD's
 *                        known key needs SEER_ALLOW_TEST_ATTESTER=1 (fork tests only).
 *   SEER_GUARDIAN        may veto an answer, on every market of the three contracts.
 *                        A key only you hold. The zero address (no guardian) needs
 *                        SEER_ALLOW_NO_GUARDIAN=1: without a guardian nothing checks
 *                        a wrong bell YES (F-111).
 *   SEER_FEE_RECIPIENT   resolution recipient of the Seer and two-sides contracts.
 *
 * Required with DEPLOY_KOL only (unset with DEPLOY_KOL=false):
 *   KOL_FEE_RECIPIENT    resolution recipient of the KOL contract.
 *   KOL_OPERATOR         F-48: a FRESH operator wallet, used only by the KOL
 *                        operator job. Not the guardian, not a fee recipient, and not
 *                        the live KolIMDAdjudicator's operator.
 *   KOL_OLD_ADJUDICATOR  the live KolIMDAdjudicator, to check that KOL_OPERATOR
 *                        is new. The full zero address skips the check; unset is
 *                        refused, so the check is never skipped by mistake.
 *
 * Optional environment (defaults in brackets):
 *   SEER_VETO_SECONDS    veto window of a committed answer [3600]
 *   SEER_MAX_VALIDITY    longest certificate validity in seconds [86400]
 *   DEPLOY_SEER, DEPLOY_TWO_SIDES, DEPLOY_KOL   which contracts to deploy [all true]
 *
 * After it runs, the node admin must call
 * MarketFactory.setAdjudicatorAllowed(<printed address>, true) for each address.
 */
contract DeployAuditAdjudicators is Script {
    /// @dev Used only to check SEER_ATTESTER on chain 46630, never as a default.
    address constant IMD_ORACLE_SIGNER_46630 = 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982;
    /// @dev Copies of SeerIMDAdjudicatorV4's constants (the test checks they match).
    uint256 constant CREATOR_WINDOW = 12 hours;
    uint256 constant SETTLE_MARGIN = 1 days;
    uint256 constant MIN_PUBLIC_TIME = 1 days;

    struct Config {
        address marketFactory;
        address attester;
        address guardian;
        address seerRecipient;
        address kolRecipient;
        address kolOperator;
        address kolOld;
        uint48 vetoSeconds;
        uint64 maxValidity;
        bool seer;
        bool twoSides;
        bool kol;
        bool allowNoGuardian;
    }

    struct Deployed {
        SeerIMDAdjudicatorV4 seer;
        TwoSidesIMDAdjudicatorV3 twoSides;
        KolIMDAdjudicatorV3 kol;
    }

    function run() external returns (Deployed memory d) {
        uint256 veto = vm.envOr("SEER_VETO_SECONDS", uint256(3600));
        uint256 validity = vm.envOr("SEER_MAX_VALIDITY", uint256(86400));
        require(
            veto <= type(uint48).max && validity <= type(uint64).max,
            "a numeric setting is out of range"
        );
        Config memory c = Config({
            marketFactory: vm.envAddress("SEER_MARKET_FACTORY"),
            attester: vm.envAddress("SEER_ATTESTER"),
            guardian: vm.envAddress("SEER_GUARDIAN"),
            seerRecipient: vm.envAddress("SEER_FEE_RECIPIENT"),
            // Needed only with DEPLOY_KOL (check() refuses zero then): unset is zero.
            kolRecipient: vm.envOr("KOL_FEE_RECIPIENT", address(0)),
            kolOperator: vm.envOr("KOL_OPERATOR", address(0)),
            kolOld: vm.envOr("KOL_OLD_ADJUDICATOR", address(0)),
            vetoSeconds: uint48(veto),
            maxValidity: uint64(validity),
            seer: vm.envOr("DEPLOY_SEER", true),
            twoSides: vm.envOr("DEPLOY_TWO_SIDES", true),
            kol: vm.envOr("DEPLOY_KOL", true),
            allowNoGuardian: vm.envOr("SEER_ALLOW_NO_GUARDIAN", false)
        });
        if (block.chainid == 46630 && c.attester != IMD_ORACLE_SIGNER_46630) {
            require(
                vm.envOr("SEER_ALLOW_TEST_ATTESTER", false),
                "SEER_ATTESTER is not IMD's key on 46630"
            );
        }
        if (c.kol) {
            require(
                vm.envExists("KOL_OLD_ADJUDICATOR"),
                "KOL_OLD_ADJUDICATOR is unset: the live KOL adjudicator, or the zero address to skip the check"
            );
        }
        check(c);
        vm.startBroadcast();
        d = deploy(c);
        vm.stopBroadcast();

        if (c.seer) {
            _log("SeerIMDAdjudicatorV4    ", address(d.seer), d.seer.profileHash());
        }
        if (c.twoSides) {
            _log(
                "TwoSidesIMDAdjudicatorV3", address(d.twoSides), d.twoSides.profileHash()
            );
        }
        if (c.kol) {
            _log("KolIMDAdjudicatorV3     ", address(d.kol), d.kol.profileHash());
            console2.log("KOL operator            ", c.kolOperator);
            console2.log("KOL fee recipient       ", c.kolRecipient);
        }
        console2.log("market factory          ", c.marketFactory);
        console2.log("attester                ", c.attester);
        console2.log("guardian (0=none)       ", c.guardian);
        console2.log("Seer fee recipient      ", c.seerRecipient);
        console2.log("vetoSeconds             ", uint256(c.vetoSeconds));
        console2.log("maxValidity             ", uint256(c.maxValidity));
        console2.log(
            "Next: the node admin calls setAdjudicatorAllowed(<address>, true) for each."
        );
    }

    /// @notice The checks run() does before it deploys. Public so tests can call it.
    function check(Config memory c) public view {
        require(c.marketFactory.code.length != 0, "SEER_MARKET_FACTORY has no code");
        require(c.attester != address(0), "SEER_ATTESTER is zero");
        require(c.seerRecipient != address(0), "SEER_FEE_RECIPIENT is zero");
        require(
            c.guardian != address(0) || c.allowNoGuardian,
            "SEER_GUARDIAN is zero: set SEER_ALLOW_NO_GUARDIAN=1 to deploy with no guardian"
        );
        // Each market must leave the public time to commit (configureMarket checks it
        // too). Fail here, not on every createMarket.
        require(
            uint256(IFactoryBuffer(c.marketFactory).invalidationBuffer())
                >= uint256(CREATOR_WINDOW) + c.vetoSeconds + SETTLE_MARGIN + MIN_PUBLIC_TIME,
            "the factory's invalidation buffer is too short for SEER_VETO_SECONDS"
        );
        if (!c.kol) return;
        require(c.kolRecipient != address(0), "KOL_FEE_RECIPIENT is zero");
        require(
            c.kolOperator != address(0) && c.kolOperator != c.guardian
                && c.kolOperator != c.kolRecipient && c.kolOperator != c.seerRecipient,
            "KOL_OPERATOR must be its own wallet"
        );
        if (c.kolOld != address(0)) {
            require(
                IOldKolAdjudicator(c.kolOld).operator() != c.kolOperator,
                "KOL_OPERATOR is the old operator: use a fresh key (F-48)"
            );
        }
    }

    /// @dev Called by run() under broadcast, and by tests directly.
    function deploy(Config memory c) public returns (Deployed memory d) {
        if (c.seer) {
            d.seer = new SeerIMDAdjudicatorV4(
                c.marketFactory,
                c.vetoSeconds,
                c.guardian,
                c.seerRecipient,
                c.attester,
                c.maxValidity
            );
        }
        if (c.twoSides) {
            d.twoSides = new TwoSidesIMDAdjudicatorV3(
                c.marketFactory,
                c.vetoSeconds,
                c.guardian,
                c.seerRecipient,
                c.attester,
                c.maxValidity
            );
        }
        if (c.kol) {
            d.kol = new KolIMDAdjudicatorV3(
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

    function _log(string memory name, address at, bytes32 profile) private pure {
        console2.log(name, at);
        console2.log("  profileHash");
        console2.logBytes32(profile);
    }
}
