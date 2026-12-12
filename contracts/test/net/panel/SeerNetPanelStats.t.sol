// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {PanelBase} from "test/net/panel/PanelBase.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";

/// @notice Draw frequency against stake. LOCK is small here (1 USDG), so no owner
///         reaches its seat cap and each seat is a plain weighted draw. Each draw is
///         one market with k = 250 seats from one test-key beacon; the seed differs
///         per market, so the seats are independent draws.
contract SeerNetPanelStatsTest is PanelBase {
    uint64 internal SLOT;

    function setUp() public override {
        MIN = 100e6;
        LOCK = 1e6;
        super.setUp();
        SLOT = T0 + 2 days;
    }

    /// Counts seats per agent over `draws` draws of k seats.
    function _count(uint256 n, uint256 draws, uint8 k)
        internal
        returns (uint256[] memory c)
    {
        c = new uint256[](n);
        vm.warp(SLOT - 1 hours);
        _syncAll(); // senior: into the tree
        bytes memory sig = _beacon(SLOT);
        for (uint256 d; d < draws; ++d) {
            address mk = address(uint160(0x7000 + d));
            (address[] memory mem, uint8[] memory seats) =
                stub.draw(mk, 0, k, 1, SLOT, SLOT, sig);
            uint256 sum;
            for (uint256 i; i < mem.length; ++i) {
                sum += seats[i];
                for (uint256 j; j < n; ++j) {
                    if (mem[i] == agents[j]) c[j] += seats[i];
                }
            }
            assertEq(sum, k); // nobody is capped
            sig = ""; // cached
        }
    }

    /// |count - N p| <= z * sqrt(N p (1 - p)), in integers: (count - Np)^2 * W^2 <=
    /// z^2 * N * w (W - w), with p = w / W.
    function _within(uint256 count, uint256 total, uint256 w, uint256 W, uint256 z)
        internal
        pure
    {
        int256 diff = int256(count * W) - int256(total * w);
        uint256 lhs = uint256(diff * diff);
        uint256 rhs = z * z * total * w * (W - w);
        require(lhs <= rhs, "draw frequency outside the bound");
    }

    /// Stakes 1:2:3:4:10, 20,000 seats: each agent's count is within 4 sigma of
    /// seats * stake / total.
    function test_frequency_1_2_3_4_10() public {
        uint96[5] memory units = [uint96(1), 2, 3, 4, 10];
        for (uint256 i; i < 5; ++i) {
            agents.push(_agent(i));
            _join(agents[i], units[i] * 100e6);
        }
        uint256[] memory c = _count(5, 80, 250);
        uint256 total;
        for (uint256 i; i < 5; ++i) {
            emit log_named_uint(
                string.concat("stake units ", vm.toString(uint256(units[i])), ", seats"),
                c[i]
            );
            total += c[i];
        }
        assertEq(total, 20_000);
        for (uint256 i; i < 5; ++i) {
            _within(c[i], total, units[i], 20, 4);
        }
    }

    /// Random stakes for 4 agents, 4,000 seats: within 5 sigma.
    /// forge-config: default.fuzz.runs = 24
    function testFuzz_frequencyFollowsStake(uint64[4] memory raw) public {
        uint256 W;
        uint256[4] memory w;
        for (uint256 i; i < 4; ++i) {
            w[i] = bound(raw[i], 1, 50); // in units of 100 USDG
            W += w[i];
            agents.push(_agent(i));
            _join(agents[i], uint96(w[i] * 100e6));
        }
        uint256[] memory c = _count(4, 16, 250);
        assertEq(panel.total(), W * 100e6);
        for (uint256 i; i < 4; ++i) {
            _within(c[i], 4000, w[i], W, 5);
        }
    }
}
