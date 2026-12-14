// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/*
 * Port of the Kleros v2 SortitionTrees library:
 *   https://github.com/kleros/kleros-v2/blob/aedcc5ce/contracts/src/libraries/SortitionTrees.sol
 * Changes: one tree with a fixed fan-out K = 4, no courts, the ID is the owner
 * address, and draw takes a number below the total (the caller hashes the seed).
 *
 * MIT License
 *
 * Copyright (c) 2021 Kleros
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

/// @title StakeTree
/// @notice A sum tree of stake. Each leaf holds one owner's weight; each inner
///         node holds the sum of its children. set is O(log4 n) writes, draw reads
///         at most 4 * log4 n nodes. A draw with a uniform number below the total
///         picks each owner with a chance of weight / total.
library StakeTree {
    /// @notice Children per node.
    uint256 internal constant K = 4;

    struct Tree {
        uint256[] stack; // free leaf positions, kept to keep the tree balanced
        uint256[] nodes; // node 0 is the root (the total)
        mapping(bytes32 id => uint256 node) idToNode; // 0 = no leaf
        mapping(uint256 node => bytes32 id) nodeToId;
    }

    /// @notice Makes the root. Call once before any other function.
    function init(Tree storage t) internal {
        if (t.nodes.length == 0) t.nodes.push(0);
    }

    /// @notice The sum of all weights.
    function total(Tree storage t) internal view returns (uint256) {
        return t.nodes[0];
    }

    /// @notice The weight of `owner` (0 = not in the tree).
    function stakeOf(Tree storage t, address owner) internal view returns (uint256) {
        uint256 i = t.idToNode[_id(owner)];
        return i == 0 ? 0 : t.nodes[i];
    }

    /// @notice The owner whose range holds `r`. `r` must be below total().
    function draw(Tree storage t, uint256 r) internal view returns (address) {
        uint256 i;
        uint256 len = t.nodes.length;
        while (K * i + 1 < len) {
            for (uint256 c = 1; c <= K; ++c) {
                uint256 j = K * i + c;
                uint256 v = t.nodes[j];
                if (r >= v) {
                    r -= v;
                } else {
                    i = j;
                    break;
                }
            }
        }
        return address(uint160(uint256(t.nodeToId[i])));
    }

    /// @notice The sum of the weights before `owner`'s range in draw order (the
    ///         lowest r that draws `owner`). `owner` must be in the tree.
    function startOf(Tree storage t, address owner) internal view returns (uint256 s) {
        uint256 i = t.idToNode[_id(owner)];
        while (i != 0) {
            uint256 p = (i - 1) / K;
            for (uint256 j = K * p + 1; j < i; ++j) {
                s += t.nodes[j];
            }
            i = p;
        }
    }

    /// @notice Sets the weight of `owner` (0 removes it).
    function set(Tree storage t, address owner, uint256 value) internal {
        bytes32 id = _id(owner);
        uint256 i = t.idToNode[id];
        if (i == 0) {
            if (value == 0) return;
            if (t.stack.length == 0) {
                i = t.nodes.length;
                t.nodes.push(value);
                // The first child of a leaf: the leaf moves down, its node becomes
                // a sum node.
                if (i != 1 && (i - 1) % K == 0) {
                    uint256 parent = i / K;
                    bytes32 parentId = t.nodeToId[parent];
                    uint256 moved = i + 1;
                    t.nodes.push(t.nodes[parent]);
                    delete t.nodeToId[parent];
                    t.idToNode[parentId] = moved;
                    t.nodeToId[moved] = parentId;
                }
            } else {
                i = t.stack[t.stack.length - 1];
                t.stack.pop();
                t.nodes[i] = value;
            }
            t.idToNode[id] = i;
            t.nodeToId[i] = id;
            _up(t, i, true, value);
        } else if (value == 0) {
            uint256 old = t.nodes[i];
            t.nodes[i] = 0;
            t.stack.push(i);
            delete t.idToNode[id];
            delete t.nodeToId[i];
            _up(t, i, false, old);
        } else {
            uint256 old = t.nodes[i];
            if (value != old) {
                t.nodes[i] = value;
                if (value > old) _up(t, i, true, value - old);
                else _up(t, i, false, old - value);
            }
        }
    }

    function _up(Tree storage t, uint256 i, bool plus, uint256 v) private {
        while (i != 0) {
            i = (i - 1) / K;
            t.nodes[i] = plus ? t.nodes[i] + v : t.nodes[i] - v;
        }
    }

    function _id(address owner) private pure returns (bytes32) {
        return bytes32(uint256(uint160(owner)));
    }
}
