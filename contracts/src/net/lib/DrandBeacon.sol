// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/*
 * expandMsg, hashToG1 and the pairing check (with the -G2 generator constants) are
 * adapted from randa-mu/bls-solidity (archived, "Experimental, unaudited"):
 *   https://github.com/randa-mu/bls-solidity/blob/11af179a/src/libraries/BLS2.sol
 * Changes: every precompile call and every return length is checked at once; the
 * points are raw EIP-2537 bytes; no compression; one fixed DST (drand quicknet);
 * verify returns false where check reverts.
 *
 * MIT License
 *
 * Copyright (c) 2025 Randamu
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

/// @title DrandBeacon
/// @notice Checks a drand beacon of the "bls-unchained-g1-rfc9380" scheme (quicknet)
///         with the EIP-2537 BLS12-381 precompiles.
///
///  Scheme: m = sha256(round as 8 bytes, big-endian). H = hash_to_curve G1 of m
///  (RFC 9380, expand_message_xmd with SHA-256, DST below). The signature `sig` is
///  on G1 and the public key `pk` on G2. Valid iff e(sig, -G2) * e(H, pk) == 1.
///
///  Encodings (EIP-2537): an Fp element is 64 bytes (16 zero bytes, then 48). A G1
///  point is x || y (128 bytes). A G2 point is x.c0 || x.c1 || y.c0 || y.c1
///  (256 bytes). The precompiles refuse an element >= p, a point off the curve and
///  a point out of the subgroup. So each point has one valid encoding, and the
///  caller cannot grind the value (BLS signatures are unique).
library DrandBeacon {
    error BadBeacon();

    /// @notice The drand quicknet DST (43 bytes).
    bytes internal constant DST = "BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_";

    // EIP-2537 and pre-Prague precompiles.
    uint256 internal constant SHA256 = 0x02;
    uint256 internal constant MODEXP = 0x05;
    uint256 internal constant G1ADD = 0x0b;
    uint256 internal constant PAIRING = 0x0f;
    uint256 internal constant MAP_FP_TO_G1 = 0x10;

    // Field modulus p, as two words (hi has 16 zero bytes in front).
    uint256 internal constant P_HI = 0x1a0111ea397fe69a4b1ba7b6434bacd7;
    uint256 internal constant P_LO =
        0x64774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;

    /// @notice -G2 generator (EIP-2537 encoding). From Randamu BLS2 N_G2_*.
    bytes internal constant NEG_G2 = hex"00000000000000000000000000000000024aa2b2f08f0a91260805272dc51051c6e47ad4fa403b02b4510b647ae3d1770bac0326a805bbefd48056c8c121bdb8"
        hex"0000000000000000000000000000000013e02b6052719f607dacd3a088274f65596bd0d09920b61ab5da61bbdc7f5049334cf11213945d57e5ac7d055d042b7e"
        hex"000000000000000000000000000000000d1b3cc2c7027888be51d9ef691d77bcb679afda66c73f17f9ee3837a55024f78c71363275a75d75d86bab79f74782aa"
        hex"0000000000000000000000000000000013fa4d4a0ad8b1ce186ed5061789213d993923066dddaf1040bc3ff59f825c78df74f2d75467e25e0f55f8a00fa030ed";

    /// @notice Reverts with BadBeacon unless `sig` (128 bytes, G1) is the beacon
    ///         of `round` under `pk` (256 bytes, G2).
    function check(uint64 round, bytes memory sig, bytes memory pk) internal view {
        if (!verify(round, sig, pk)) revert BadBeacon();
    }

    /// @notice True iff `sig` is the beacon of `round` under `pk`. False on a bad
    ///         length, a bad point, a wrong value, or a chain with no EIP-2537.
    function verify(uint64 round, bytes memory sig, bytes memory pk)
        internal
        view
        returns (bool)
    {
        if (sig.length != 128 || pk.length != 256) return false;
        (bool ok, bytes memory h) = _hash(round);
        if (!ok) return false;
        bytes memory input = bytes.concat(sig, NEG_G2, h, pk);
        uint256 res;
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := staticcall(gas(), PAIRING, add(input, 0x20), 768, out, 0x20)
            ok := and(ok, eq(returndatasize(), 0x20))
            res := mload(out)
        }
        return ok && res == 1;
    }

    /// @notice The message point H of `round` (128 bytes, G1).
    function hashToG1(uint64 round) internal view returns (bytes memory h) {
        bool ok;
        (ok, h) = _hash(round);
        if (!ok) revert BadBeacon();
    }

    function _hash(uint64 round) private view returns (bool ok, bytes memory h) {
        bytes memory u = expandMsg(sha256(abi.encodePacked(round)));
        h = new bytes(128);
        ok = true;
        assembly ("memory-safe") {
            let buf := mload(0x40)
            // Two map outputs side by side: [q0 (128) | q1 (128)].
            let q := add(buf, 256)
            for { let i := 0 } lt(i, 2) { i := add(i, 1) } {
                // u_i = bytes[64 i, 64 i + 64) mod p, with MODEXP (exponent 1):
                // [len base 64][len exp 1][len mod 64][base 64][exp 1][mod 64].
                mstore(buf, 64)
                mstore(add(buf, 0x20), 1)
                mstore(add(buf, 0x40), 64)
                mcopy(add(buf, 0x60), add(add(u, 0x20), mul(i, 64)), 64)
                mstore8(add(buf, 0xa0), 1)
                mstore(add(buf, 0xa1), P_HI)
                mstore(add(buf, 0xc1), P_LO)
                ok := and(ok, staticcall(gas(), MODEXP, buf, 225, buf, 64))
                ok := and(ok, eq(returndatasize(), 64))
                // Q_i = MAP_FP_TO_G1(u_i) (it clears the cofactor).
                let qi := add(q, mul(i, 128))
                ok := and(ok, staticcall(gas(), MAP_FP_TO_G1, buf, 64, qi, 128))
                ok := and(ok, eq(returndatasize(), 128))
            }
            // H = Q0 + Q1.
            ok := and(ok, staticcall(gas(), G1ADD, q, 256, add(h, 0x20), 128))
            ok := and(ok, eq(returndatasize(), 128))
        }
    }

    /// @notice RFC 9380 expand_message_xmd with SHA-256, the drand DST, 128 bytes out.
    function expandMsg(bytes32 m) internal pure returns (bytes memory out) {
        bytes memory dstPrime = bytes.concat(DST, bytes1(uint8(DST.length)));
        // msg' = Z_pad(64) || msg || I2OSP(128, 2) || I2OSP(0, 1) || DST'
        bytes32 b0 = sha256(bytes.concat(new bytes(64), m, hex"0080", hex"00", dstPrime));
        bytes32 bi = sha256(bytes.concat(b0, hex"01", dstPrime));
        out = new bytes(128);
        assembly ("memory-safe") {
            mstore(add(out, 0x20), bi)
        }
        for (uint256 i = 2; i <= 4; ++i) {
            bi = sha256(bytes.concat(b0 ^ bi, bytes1(uint8(i)), dstPrime));
            assembly ("memory-safe") {
                mstore(add(out, mul(i, 0x20)), bi)
            }
        }
    }
}
