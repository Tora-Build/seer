// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title ISeerNetCallback
/// @notice What a market creator's callback recipient may implement. Seer calls it
///         with a gas cap inside try/catch. A failure only emits CallbackFailed, so
///         a bad recipient can never block a challenge or a settlement.
interface ISeerNetCallback {
    /// @notice The market is final. outcome: 1 YES, 2 NO, 3 INVALID (ISeerNet.Outcome).
    ///         evidenceRoot: the digest of the attested answer (0 on a timeout).
    function seerResolved(address market, uint8 outcome, bytes32 evidenceRoot) external;

    /// @notice Someone challenged the network answer. A re-vote round starts.
    function seerChallenged(address market, address challenger) external;
}
