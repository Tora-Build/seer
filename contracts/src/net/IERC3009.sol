// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title IERC3009
/// @notice The EIP-3009 call that the registry uses. Real USDG on Robinhood testnet
///         (46630) has it, with the EIP-712 domain "Global Dollar", version "1".
/// @dev receiveWithAuthorization needs `to == msg.sender`, so nobody can front-run
///      the transfer into a different action.
interface IERC3009 {
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}
