// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @notice IdentityMD Oracle v2 wire format, as published by IMD.
/// @dev No Sooth-specific fields are added to the signed message. UUIDs occupy
///      the leftmost 16 bytes of requestId/panelJobId. answer is ABI encoded.
library IMDAttestation {
    struct Certificate {
        bytes32 requestId;
        uint256 chainId;
        bytes32 questionHash;
        uint8 answerType;
        bytes answer;
        uint256 figure;
        uint64 fromBlock;
        uint64 toBlock;
        bytes32 blockHash;
        bytes32 panelJobId;
        uint16 panelSize;
        uint16 quorum;
        uint16 agreed;
        uint64 issuedAt;
        uint64 expiresAt;
    }

    bytes32 internal constant TYPEHASH = keccak256(
        "OracleAttestation(bytes32 requestId,uint256 chainId,bytes32 questionHash,uint8 answerType,bytes answer,uint256 figure,uint64 fromBlock,uint64 toBlock,bytes32 blockHash,bytes32 panelJobId,uint16 panelSize,uint16 quorum,uint16 agreed,uint64 issuedAt,uint64 expiresAt)"
    );

    /// @notice Hash the exact IMD struct using EIP-712 dynamic-bytes hashing.
    function structHash(Certificate memory cert) internal pure returns (bytes32) {
        // Split into static words to avoid stack-too-deep without changing encoding.
        bytes memory first = abi.encode(
            TYPEHASH,
            cert.requestId,
            cert.chainId,
            cert.questionHash,
            cert.answerType,
            keccak256(cert.answer),
            cert.figure,
            cert.fromBlock
        );
        bytes memory last = abi.encode(
            cert.toBlock,
            cert.blockHash,
            cert.panelJobId,
            cert.panelSize,
            cert.quorum,
            cert.agreed,
            cert.issuedAt,
            cert.expiresAt
        );
        return keccak256(bytes.concat(first, last));
    }
}
