// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {DeployIMDAdjudicator} from "script/DeployIMDAdjudicator.s.sol";

/// @dev Pins the envelope the Seer app builds in JavaScript.
///      The app tests check the same constants.
contract Uc1BindingTest is Test {
    function envelopeOf(string memory sqf, uint64 c, uint64 f, uint64 t) external pure returns (string memory) {
        return IMDSemanticBinding.envelope(sqf, c, f, t);
    }

    // Short SQF: quotes, a backslash, a tab, a control byte, non-ASCII.
    string constant SHORT =
        unicode"§question Will \"ETH\" close above 3,000 USD — on 2026-10-19?\n§rule YES if > 3000\\USD;\tNO otherwise\u0001.\n§deadline 2026-10-19T00:00:00Z";

    function test_shortEnvelopeHash() public view {
        bytes32 h = keccak256(bytes(this.envelopeOf(SHORT, 1, 23_000_000, 23_000_000)));
        assertEq(h, 0x607732957b77d4791afb3843a7bee85d6e18a48c748b90c0805bd26bb710527b);
    }

    // Long SQF: forces several 512-byte chunks, with a 3-byte character on a boundary.
    function longSqf() internal pure returns (string memory s) {
        s = unicode"§question Long?\n";
        for (uint256 i; i < 40; ++i) s = string.concat(s, unicode"§note line ", vm.toString(i), unicode" with € and “quotes” and a 🦊.\n");
    }

    function test_longEnvelopeHash() public view {
        bytes32 h = keccak256(bytes(this.envelopeOf(longSqf(), 1, 100, 105)));
        assertEq(h, 0x41f998c63bcd07a0e05b3d713322ab9248acefb1f8bea7c100bffc7672e405fb);
    }

    function test_deployScriptSetsProfile() public {
        DeployIMDAdjudicator s = new DeployIMDAdjudicator();
        address me = address(s);
        SeerIMDAdjudicator adj = s.deploy(
            DeployIMDAdjudicator.Config(address(0xF00D), me, address(0), 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982, 3600, 86400)
        );
        assertTrue(adj.profileFrozen());
        assertEq(adj.MIN_PANEL_SIZE(), 2);
        assertEq(adj.MAX_PANEL_SIZE(), 100);
        assertEq(adj.attester(), 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982);
        assertEq(adj.guardian(), address(0));
        assertFalse(adj.isGuardian(address(0)));
        assertEq(adj.resolutionRecipient(), me);
    }

    function test_deployScriptWithSeparateGuardian() public {
        DeployIMDAdjudicator s = new DeployIMDAdjudicator();
        address me = address(s);
        SeerIMDAdjudicator adj = s.deploy(
            DeployIMDAdjudicator.Config(address(0xF00D), me, address(0xBEEF), 0x5598Aa9146215Bc13eb26f2c692Ad1461Fd32982, 3600, 86400)
        );
        assertTrue(adj.isGuardian(address(0xBEEF)));
    }
}
