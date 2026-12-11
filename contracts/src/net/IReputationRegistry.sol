// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title IReputationRegistry
/// @notice The write of the ERC-8004 ReputationRegistry (v2.0.0) that Seer uses.
///         Checked on chain 46630: proxy 0x8004B663056A597Dffe9eCcC1965A193B7388713,
///         selector 0x3c036a7e is in its implementation. The registry reverts when
///         valueDecimals > 18, |value| > 1e38, or the caller owns or is approved for
///         the agent ("Self-feedback not allowed").
interface IReputationRegistry {
    function giveFeedback(
        uint256 agentId,
        int128 value,
        uint8 valueDecimals,
        string calldata tag1,
        string calldata tag2,
        string calldata endpoint,
        string calldata feedbackURI,
        bytes32 feedbackHash
    ) external;
}
