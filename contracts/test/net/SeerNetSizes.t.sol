// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {NetBase} from "test/net/NetBase.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice Size gates with margin under EIP-170 (24,576 runtime bytes) and EIP-3860
///         (49,152 initcode bytes). SeerNetAdjudicator's initcode holds the votes
///         initcode, so it has its own gate.
contract SeerNetSizesTest is NetBase {
    function test_sizes() public {
        SeerNetPanel rp = new SeerNetPanel(
            address(reg),
            DrandTestKey.PK,
            uint64(block.timestamp) - 1 days,
            3,
            DrandTestKey.NOBLE_ROUND,
            DrandTestKey.NOBLE_SIG
        );
        assertLe(address(votes).code.length, 23_000, "SeerNetVotes runtime");
        assertLe(address(adj).code.length, 23_500, "SeerNetAdjudicator runtime");
        assertLe(address(reg).code.length, 23_500, "SeerAgentRegistry runtime");
        assertLe(address(payouts).code.length, 23_500, "SeerNetPayouts runtime");
        assertLe(address(lens).code.length, 23_500, "SeerNetLens runtime");
        assertLe(address(rp).code.length, 23_500, "SeerNetPanel runtime");
        assertLe(
            type(SeerNetAdjudicator).creationCode.length,
            48_000,
            "SeerNetAdjudicator initcode"
        );
        assertLe(type(SeerNetVotes).creationCode.length, 24_000, "SeerNetVotes initcode");
        assertLe(
            type(SeerAgentRegistry).creationCode.length,
            24_000,
            "SeerAgentRegistry initcode"
        );
        assertLe(type(SeerNetPanel).creationCode.length, 24_000, "SeerNetPanel initcode");
        assertLe(
            type(SeerNetPayouts).creationCode.length, 24_000, "SeerNetPayouts initcode"
        );
    }
}
