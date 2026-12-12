// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {StakeTree} from "src/net/lib/StakeTree.sol";

contract TreeHarness {
    using StakeTree for StakeTree.Tree;

    StakeTree.Tree internal t;

    constructor() {
        t.init();
    }

    function set(address o, uint256 v) external {
        t.set(o, v);
    }

    function total() external view returns (uint256) {
        return t.total();
    }

    function stakeOf(address o) external view returns (uint256) {
        return t.stakeOf(o);
    }

    function draw(uint256 r) external view returns (address) {
        return t.draw(r);
    }

    function startOf(address o) external view returns (uint256) {
        return t.startOf(o);
    }

    function nodes() external view returns (uint256) {
        return t.nodes.length;
    }

    /// Hits per owner when r sweeps [0, total): must equal each weight.
    function sweep(address[] calldata owners)
        external
        view
        returns (uint256[] memory hits)
    {
        hits = new uint256[](owners.length);
        uint256 tot = t.total();
        for (uint256 r; r < tot; ++r) {
            address o = t.draw(r);
            uint256 i;
            while (i < owners.length && owners[i] != o) ++i;
            require(i < owners.length, "unknown owner");
            ++hits[i];
        }
    }
}

/// @notice StakeTree (the Kleros SortitionTrees port, K = 4): totals, updates,
///         removals with slot reuse, and exact draw ranges. Each sweep tries every
///         r in [0, total) and checks that each owner gets exactly its weight.
contract StakeTreeTest is Test {
    TreeHarness internal h;
    address[] internal owners;

    function setUp() public {
        h = new TreeHarness();
        for (uint256 i; i < 40; ++i) {
            owners.push(address(uint160(0x1000 + i)));
        }
    }

    function _check(uint256 n) internal view {
        address[] memory os = new address[](n);
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            os[i] = owners[i];
            sum += h.stakeOf(owners[i]);
        }
        assertEq(h.total(), sum);
        uint256[] memory hits = h.sweep(os);
        for (uint256 i; i < n; ++i) {
            uint256 w = h.stakeOf(os[i]);
            assertEq(hits[i], w);
            // startOf is the first r of the owner's range.
            if (w != 0) {
                uint256 st = h.startOf(os[i]);
                assertEq(h.draw(st), os[i]);
                assertEq(h.draw(st + w - 1), os[i]);
                if (st != 0) assertTrue(h.draw(st - 1) != os[i]);
                if (st + w < h.total()) assertTrue(h.draw(st + w) != os[i]);
            }
        }
    }

    function test_empty() public view {
        assertEq(h.total(), 0);
        assertEq(h.stakeOf(owners[0]), 0);
        assertEq(h.nodes(), 1);
    }

    function test_setUpdateRemove() public {
        h.set(owners[0], 5);
        h.set(owners[1], 3);
        assertEq(h.total(), 8);
        assertEq(h.draw(0), owners[0]);
        assertEq(h.draw(4), owners[0]);
        assertEq(h.draw(5), owners[1]);
        assertEq(h.draw(7), owners[1]);
        h.set(owners[0], 2); // down
        assertEq(h.total(), 5);
        h.set(owners[1], 10); // up
        assertEq(h.total(), 12);
        h.set(owners[0], 0); // remove
        assertEq(h.total(), 10);
        assertEq(h.stakeOf(owners[0]), 0);
        assertEq(h.draw(0), owners[1]);
        assertEq(h.draw(9), owners[1]);
        h.set(owners[2], 0); // removing an absent owner does nothing
        assertEq(h.total(), 10);
        _check(3);
    }

    /// The fifth leaf moves a leaf down (node 1 becomes a sum node); draws stay exact.
    function test_leafMovesDown() public {
        for (uint256 i; i < 9; ++i) {
            h.set(owners[i], i + 1);
            _check(i + 1);
        }
        assertEq(h.total(), 45);
    }

    /// A removed leaf's slot is used again: the node count does not grow.
    function test_slotReuse() public {
        for (uint256 i; i < 6; ++i) {
            h.set(owners[i], 10);
        }
        uint256 n = h.nodes();
        h.set(owners[2], 0);
        h.set(owners[6], 7);
        assertEq(h.nodes(), n);
        _check(7);
    }

    /// Random set, update and remove steps on up to 40 owners (a tree of depth 3):
    /// the total and every owner's draw range stay exact.
    function testFuzz_exactRanges(uint256 seed) public {
        uint256 steps = 30 + seed % 50;
        for (uint256 s; s < steps; ++s) {
            uint256 r = uint256(keccak256(abi.encode(seed, s)));
            address o = owners[r % 40];
            uint256 v = (r >> 8) % 4 == 0 ? 0 : (r >> 16) % 25;
            h.set(o, v);
        }
        _check(40);
    }
}
