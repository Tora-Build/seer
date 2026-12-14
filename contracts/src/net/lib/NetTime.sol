// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title NetTime
/// @notice Draw slots of the Seer agent network. A panel is drawn only at a slot
///         start (a whole UTC hour). In a slot that has a due draw, the stake
///         registry is frozen from the slot start until the draw is done or
///         DRAW_WINDOW ends. The drand beacon of the draw comes DRAW_DELAY after the
///         slot start, so nobody knows it while stake can still change.
library NetTime {
    /// @notice Length of one draw slot.
    uint64 internal constant SLOT = 1 hours;
    /// @notice Gap from the slot start to the beacon round of the draw.
    uint64 internal constant DRAW_DELAY = 60;
    /// @notice A draw is allowed in [beacon time, slot + DRAW_WINDOW).
    uint64 internal constant DRAW_WINDOW = 10 minutes;

    /// @notice The first slot at or after t.
    function slotOf(uint256 t) internal pure returns (uint64) {
        return uint64((t + SLOT - 1) / SLOT * SLOT);
    }

    /// @notice The first slot strictly after t.
    function nextSlot(uint256 t) internal pure returns (uint64) {
        return uint64((t / SLOT + 1) * SLOT);
    }
}
