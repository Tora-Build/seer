// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title IIdentityRegistry
/// @notice The part of the ERC-8004 IdentityRegistry that Seer reads. An agent id is
///         an ERC-721 token.
interface IIdentityRegistry {
    /// @notice Returns the wallet that holds the agent id. Reverts if the id does not exist.
    function ownerOf(uint256 agentId) external view returns (address);
}
