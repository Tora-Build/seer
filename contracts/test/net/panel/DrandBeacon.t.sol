// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {DrandBeacon} from "src/net/lib/DrandBeacon.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {MockUSDG} from "test/net/Mocks.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev External wrapper of the library, so a revert can be expected.
contract BeaconHarness {
    function check(uint64 round, bytes calldata sig, bytes calldata pk) external view {
        DrandBeacon.check(round, sig, pk);
    }

    function verify(uint64 round, bytes calldata sig, bytes calldata pk)
        external
        view
        returns (bool)
    {
        return DrandBeacon.verify(round, sig, pk);
    }

    function hashToG1(uint64 round) external view returns (bytes memory) {
        return DrandBeacon.hashToG1(round);
    }

    function checkGas(uint64 round, bytes calldata sig, bytes calldata pk)
        external
        view
        returns (uint256 used)
    {
        uint256 g = gasleft();
        DrandBeacon.check(round, sig, pk);
        used = g - gasleft();
    }
}

/// @notice The drand quicknet check on the EIP-2537 precompiles (Prague). Real
///         quicknet beacons (fetched 2026-12-12 from api.drand.sh and checked with
///         the noble curves library, see script/drand-vectors.mjs) verify; any change
///         to the round, the signature, the key or the encoding fails.
contract DrandBeaconTest is Test {
    /// Quicknet public key, EIP-2537 G2 (from the compressed key of /info).
    bytes internal constant PK = hex"000000000000000000000000000000000d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a"
        hex"0000000000000000000000000000000003cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d106451"
        hex"000000000000000000000000000000000e5db2b6bfbb01c867749cadffca88b36c24f3012ba09fc4d3022c5c37dce0f977d3adb5d183c7477c442b1f04515273"
        hex"0000000000000000000000000000000001a714f2edb74119a2f2b0d5a7c75ba902d163700a61bc224ededd8e63aef7be1aaf8e93d7a9718b047ccddb3eb5d68b";
    bytes internal constant SIG_1000000 = hex"0000000000000000000000000000000003ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72"
        hex"0000000000000000000000000000000001776ff7408b39c5f6f9fa50746efd7eea17fbb61f2e7b9c849ff0528e5a3deeedd029d0df345199963d75ba93b5a02a";
    bytes internal constant SIG_34766536 = hex"000000000000000000000000000000000f7b2626e3d726af1e3561f783fbad0d22b579a369f588aec620633854bac9720fceb247c8ca9306ef8742e8b98cbe30"
        hex"0000000000000000000000000000000017322f4f30f1d6f877a2c6fffbd1911c97175320632492c5260f0f0d345f2883d9ee830cea2200141da9190afe94898b";
    /// randomness = sha256(compressed signature), as the drand API gives it.
    bytes internal constant SIG_1000000_COMPRESSED =
        hex"83ad29e4c409f9470fc2ef02f90214df49e02b441a1a241a82d622d9f608ef98fd8b11a029f1bee9d9e83b45088abe72";
    bytes32 internal constant RAND_1000000 =
        0xb22aad4794f7451896f7a371aa46106fd84d919f3f569acd5b2fddf1d1440af3;

    // p, as hi/lo words of the 64-byte encoding.
    uint256 internal constant P_HI = 0x1a0111ea397fe69a4b1ba7b6434bacd7;
    uint256 internal constant P_LO =
        0x64774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;

    BeaconHarness internal h;

    function setUp() public {
        h = new BeaconHarness();
    }

    function test_quicknet_round1000000() public view {
        h.check(1000000, SIG_1000000, PK);
    }

    function test_quicknet_round34766536() public view {
        h.check(34766536, SIG_34766536, PK);
    }

    function test_quicknet_randomnessIsSha256OfSig() public pure {
        assertEq(sha256(SIG_1000000_COMPRESSED), RAND_1000000);
    }

    function test_quicknet_gas() public {
        uint256 used = h.checkGas(1000000, SIG_1000000, PK);
        emit log_named_uint("DrandBeacon.check gas", used);
        assertLt(used, 250_000);
    }

    function test_reverts_wrongRound() public {
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000001, SIG_1000000, PK);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(34766536, SIG_1000000, PK);
    }

    /// A flipped low bit of x leaves the curve (the precompile fails).
    function test_reverts_flippedBit() public {
        bytes memory s = SIG_1000000;
        s[63] ^= 0x01;
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, s, PK);
        bytes memory k = PK;
        k[255] ^= 0x01;
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, SIG_1000000, k);
    }

    /// -sig = (x, p - y) is a valid point with the wrong value.
    function test_reverts_negatedSig() public {
        bytes memory s = _neg(SIG_1000000);
        h.hashToG1(1); // warm
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, s, PK);
    }

    /// x + p in place of x: the precompile refuses an element >= p.
    function test_reverts_notReduced() public {
        bytes memory s = SIG_1000000;
        (uint256 hi, uint256 lo) = _word(s, 0);
        unchecked {
            uint256 nlo = lo + P_LO;
            uint256 nhi = hi + P_HI + (nlo < lo ? 1 : 0);
            _put(s, 0, nhi, nlo);
        }
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, s, PK);
    }

    /// The point at infinity (all zero) is not a beacon.
    function test_reverts_infinity() public {
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, new bytes(128), PK);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, SIG_1000000, new bytes(256));
    }

    /// verify gives false (no revert) for the same bad inputs.
    function test_verify_noRevert() public view {
        assertTrue(h.verify(1000000, SIG_1000000, PK));
        assertFalse(h.verify(1000001, SIG_1000000, PK));
        assertFalse(h.verify(1000000, new bytes(128), PK));
        assertFalse(h.verify(1000000, SIG_1000000_COMPRESSED, PK));
    }

    function test_reverts_badLengths() public {
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, SIG_1000000_COMPRESSED, PK);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(1000000, SIG_1000000, bytes.concat(PK, hex"00"));
    }

    // ─── local test key ─────────────────────────────────────────────

    /// The forge signer (G1MSM precompile, SK * H(round)) gives noble's signature.
    function test_testKey_matchesNoble() public view {
        assertEq(
            keccak256(DrandTestKey.sign(DrandTestKey.NOBLE_ROUND)),
            keccak256(DrandTestKey.NOBLE_SIG)
        );
        h.check(DrandTestKey.NOBLE_ROUND, DrandTestKey.NOBLE_SIG, DrandTestKey.PK);
    }

    /// Any round signed by the test key verifies; under quicknet's key it does not.
    function testFuzz_testKey_signsAnyRound(uint64 round) public {
        bytes memory s = DrandTestKey.sign(round);
        h.check(round, s, DrandTestKey.PK);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        h.check(round, s, PK);
    }

    // ─── panel constructor ──────────────────────────────────────────

    function test_panelConstructor_checksSample() public {
        MockUSDG usdg = new MockUSDG();
        SeerAgentRegistry reg = new SeerAgentRegistry(
            IERC20(address(usdg)),
            address(0),
            100e6,
            20e6,
            1 days,
            2 days,
            3,
            30 days,
            7 days,
            0
        );
        vm.warp(1_800_000_000);
        SeerNetPanel p =
            new SeerNetPanel(address(reg), PK, 1692803367, 3, 1000000, SIG_1000000);
        assertEq(p.beacon(1000000), keccak256(SIG_1000000));
        assertEq(keccak256(p.publicKey()), keccak256(PK));
        // quicknet round 1,000,000 was at genesis + 999,999 * 3
        assertEq(p.beaconTime(1000000), 1692803367 + 999999 * 3);
        vm.expectRevert(DrandBeacon.BadBeacon.selector);
        new SeerNetPanel(address(reg), PK, 1692803367, 3, 1000001, SIG_1000000);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(address(reg), PK, 1692803367, 0, 1000000, SIG_1000000);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(address(reg), PK, 1692803367, 541, 1000000, SIG_1000000);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(address(reg), PK, 0, 3, 1000000, SIG_1000000);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(
            address(reg), PK, uint64(block.timestamp + 1), 3, 1000000, SIG_1000000
        );
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(address(0xBEEF), PK, 1692803367, 3, 1000000, SIG_1000000);
        vm.expectRevert(ISeerNetPanel.BadConfig.selector);
        new SeerNetPanel(address(reg), SIG_1000000, 1692803367, 3, 1000000, SIG_1000000);
    }

    // ─── helpers ────────────────────────────────────────────────────

    function _word(bytes memory b, uint256 off)
        internal
        pure
        returns (uint256 hi, uint256 lo)
    {
        assembly ("memory-safe") {
            hi := mload(add(add(b, 0x20), off))
            lo := mload(add(add(b, 0x40), off))
        }
    }

    function _put(bytes memory b, uint256 off, uint256 hi, uint256 lo) internal pure {
        assembly ("memory-safe") {
            mstore(add(add(b, 0x20), off), hi)
            mstore(add(add(b, 0x40), off), lo)
        }
    }

    /// (x, y) -> (x, p - y).
    function _neg(bytes memory sig) internal pure returns (bytes memory s) {
        s = bytes.concat(sig);
        (uint256 hi, uint256 lo) = _word(s, 64);
        unchecked {
            uint256 nlo = P_LO - lo;
            uint256 nhi = P_HI - hi - (P_LO < lo ? 1 : 0);
            _put(s, 64, nhi, nlo);
        }
    }
}
