// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title ISeerNetPayouts
/// @notice What SeerNetVotes calls on SeerNetPayouts. Only the bound votes may.
interface ISeerNetPayouts {
    error NotDeployer();
    error AlreadyBound();

    /// @notice A bounty payment (how: 0 approve, 1 EIP-3009, 2 Permit2).
    struct BountyIn {
        uint96 bounty;
        bytes32 specHash;
        uint64 resolveAfter; // as the creator sent it (0 = the deadline)
        uint8 how;
    }

    /// @notice Pulls the bounty of a new network market.
    function pullBounty(
        address market,
        address creator,
        address payer,
        BountyIn calldata b,
        bytes calldata pay
    ) external;

    /// @notice Pulls the challenge bond from `from` and returns it.
    function pullBond(address market, address from) external returns (uint96 bond);

    /// @notice Locks seats[i] * LOCK of each member in the registry.
    function lockSeats(address market, address[] calldata owners, uint8[] calldata seats)
        external;

    /// @notice Slashes `amount` of a proven leaker. Half goes to `reporter`, half to
    ///         the market's money. Returns the reporter's part.
    function leak(address market, address owner, address reporter, uint96 amount)
        external
        returns (uint96 reward);

    /// @notice One strike in the registry (a no-show).
    function strike(address owner) external;
}
