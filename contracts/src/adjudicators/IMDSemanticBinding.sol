// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @notice Deterministic IMD envelope derived from an exact, unnormalized SQF witness.
library IMDSemanticBinding {
    bytes32 internal constant BINDING_ID = keccak256("SOOTH_IMD_SQF_CHUNKS_UTF8_512_V1");
    uint256 internal constant MAX_ENVELOPE_BYTES = 15_000;
    uint64 internal constant MAX_SAFE_INTEGER = (1 << 53) - 1;
    string internal constant QUESTION =
        "Resolve the original Sooth Question Format (SQF) document in definitions using the reconstruction, context, outcomes, and timing instructions. Return one uint256.";
    string internal constant CONTEXT =
        "chainId and window identify source context only. They do not replace the original SQF sources, observation period, data cutoff, timezone, or resolution conditions.";
    string internal constant OUTCOMES =
        "Apply the original SQF rules and sources in full. Return 0 for NO, 1 for YES, or 2 only when the original rules explicitly require INVALID. Unless the original rules explicitly prescribe an outcome for that condition, missing evidence, timeout, disagreement, or inability to answer is not an outcome; report inability instead of guessing.";
    string internal constant RECONSTRUCTION =
        "Reconstruct the complete original SQF by concatenating definitions.sqf_0001, definitions.sqf_0002, and subsequent consecutively numbered sqf_ entries in ascending numeric order, without separators. Preserve every character, whitespace, rule, and metadata field. Apply the complete reconstructed document.";
    string internal constant TIMING =
        "Preserve the original SQF observation period, data cutoff, timezone, and resolution conditions exactly. Do not answer before its required observation and cutoff have completed. Do not substitute the source block window or request time for the original SQF timing.";

    error InvalidSourceContext();
    error InvalidUTF8();
    error InvalidSQF();
    error EnvelopeTooLarge();

    function questionHash(
        string memory sqf,
        uint64 sourceChainId,
        uint64 fromBlock,
        uint64 toBlock
    ) internal pure returns (bytes32) {
        return keccak256(bytes(envelope(sqf, sourceChainId, fromBlock, toBlock)));
    }

    function envelope(
        string memory sqf,
        uint64 sourceChainId,
        uint64 fromBlock,
        uint64 toBlock
    ) internal pure returns (string memory) {
        require(
            sourceChainId > 0 && sourceChainId <= MAX_SAFE_INTEGER && fromBlock <= toBlock
                && toBlock <= MAX_SAFE_INTEGER,
            InvalidSourceContext()
        );
        bytes memory raw = bytes(sqf);
        require(raw.length != 0, InvalidSQF());
        require(raw.length <= MAX_ENVELOPE_BYTES, EnvelopeTooLarge());
        // Every nonfinal chunk has at least 509 bytes (a scalar uses at most four).
        bytes[] memory parts = new bytes[](raw.length / 509 + 3);
        parts[0] = bytes(
            string.concat(
                '{"answerType":"uint256","chainId":',
                Strings.toString(sourceChainId),
                ',"definitions":{"context":"',
                CONTEXT,
                '","outcomes":"',
                OUTCOMES,
                '","reconstruction":"',
                RECONSTRUCTION,
                '"'
            )
        );
        uint256 count = 1;
        uint256 total = parts[0].length;
        for (uint256 start; start < raw.length;) {
            uint256 end;
            (parts[count], end) = _chunk(raw, start, count);
            total += parts[count++].length;
            require(total <= MAX_ENVELOPE_BYTES, EnvelopeTooLarge());
            start = end;
        }
        parts[count] = bytes(
            string.concat(
                ',"timing":"',
                TIMING,
                '"},"evidence":"panel","question":"',
                QUESTION,
                '","v":1,"window":{"fromBlock":',
                Strings.toString(fromBlock),
                ',"toBlock":',
                Strings.toString(toBlock),
                "}}"
            )
        );
        total += parts[count++].length;
        require(total <= MAX_ENVELOPE_BYTES, EnvelopeTooLarge());
        bytes memory result = new bytes(total);
        uint256 offset;
        for (uint256 i; i < count; ++i) {
            bytes memory part = parts[i];
            assembly ("memory-safe") {
                mcopy(add(add(result, 32), offset), add(part, 32), mload(part))
            }
            offset += part.length;
        }
        return string(result);
    }

    function _chunk(bytes memory raw, uint256 start, uint256 number)
        private
        pure
        returns (bytes memory encoded, uint256 end)
    {
        end = start;
        while (end < raw.length) {
            uint256 width = _scalarWidth(raw, end);
            if (end + width - start > 512) break;
            end += width;
        }
        bytes memory chunk = new bytes(end - start);
        assembly ("memory-safe") {
            mcopy(add(chunk, 32), add(add(raw, 32), start), sub(end, start))
        }
        // The input byte limit permits fewer than 100 chunks.
        encoded = bytes(
            string.concat(
                ',"sqf_',
                number < 10 ? "000" : "00",
                Strings.toString(number),
                '":"',
                Strings.escapeJSON(string(chunk)),
                '"'
            )
        );
    }

    /// @dev Strict Unicode scalar UTF-8: no overlong, surrogate, or out-of-range encodings.
    function _scalarWidth(bytes memory raw, uint256 at)
        private
        pure
        returns (uint256 width)
    {
        uint8 first = uint8(raw[at]);
        if (first < 0x80) return 1;
        if (first >= 0xc2 && first <= 0xdf) width = 2;
        else if (first >= 0xe0 && first <= 0xef) width = 3;
        else if (first >= 0xf0 && first <= 0xf4) width = 4;
        else revert InvalidUTF8();
        require(at + width <= raw.length, InvalidUTF8());
        uint8 second = uint8(raw[at + 1]);
        require(
            (first != 0xe0 || second >= 0xa0) && (first != 0xed || second < 0xa0)
                && (first != 0xf0 || second >= 0x90) && (first != 0xf4 || second < 0x90),
            InvalidUTF8()
        );
        for (uint256 i = 1; i < width; ++i) {
            uint8 next = uint8(raw[at + i]);
            require(next >= 0x80 && next <= 0xbf, InvalidUTF8());
        }
    }
}
