// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {DrandBeacon} from "src/net/lib/DrandBeacon.sol";

/// @notice A local drand-like test key. The tests sign any round with the EIP-2537
///         G1MSM precompile (0x0c): sig = SK * H(round), H from DrandBeacon. So no
///         fixtures and no ffi are needed. DrandBeacon.t.sol checks one of these
///         signatures against the noble curves library (script/drand-vectors.mjs), so the
///         helper and noble agree; the real quicknet vectors check H itself.
library DrandTestKey {
    /// @notice Not a secret: tests only.
    uint256 internal constant SK =
        0x5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed;
    /// @notice SK * G2 (EIP-2537 encoding), from script/drand-vectors.mjs.
    bytes internal constant PK = hex"000000000000000000000000000000000e4236a57c5f2c7711c1a7a016ed641416bdee346536b8f034104630b0ae68da354e4e399186023d15e64728f77b6590"
        hex"0000000000000000000000000000000004c6d2c5e292d0bb7c49581d718a90620263150e7b679987c83eccbe048a2b7b368982a4077c10dc10b5169799be7981"
        hex"000000000000000000000000000000000e356d13fce9e68493da772fc4075f60986c65bb796a5c9a14aecf035d42ce16348d939ec8116da29a0d0e179b9f25fc"
        hex"000000000000000000000000000000000bddcc4a57a7edc0a69feb578a2f698bf4cf8e7af6a7eff0c189295c494da39957055bf0d6566b058ff97d8cad4500a5";
    /// @notice noble's signature of round 1234 with SK (script/drand-vectors.mjs).
    uint64 internal constant NOBLE_ROUND = 1234;
    bytes internal constant NOBLE_SIG = hex"000000000000000000000000000000000928a25d4c3160cff82a88d2351fc3c56a8e604a1bbdc3516e3f6766afcb14edc26d678b9f1ef95176a5128f47772509"
        hex"000000000000000000000000000000000591a96900c29474392f58f9c40a2441f54f4879a536e7733ab1d6e451188a2f17968c92a3fc39384ff8910dffbf05a9";

    /// @notice The test key's beacon of `round` (128 bytes, G1).
    function sign(uint64 round) internal view returns (bytes memory sig) {
        bytes memory input = bytes.concat(DrandBeacon.hashToG1(round), bytes32(SK));
        sig = new bytes(128);
        bool ok;
        assembly ("memory-safe") {
            ok := staticcall(gas(), 0x0c, add(input, 0x20), 160, add(sig, 0x20), 128)
        }
        require(ok, "G1MSM failed");
    }
}
