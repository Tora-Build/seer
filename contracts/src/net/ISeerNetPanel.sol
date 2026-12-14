// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title ISeerNetPanel
/// @notice The stake tree and the random panel of the Seer agent network.
interface ISeerNetPanel {
    /// @notice One draw of one round of one market.
    struct DrawRec {
        uint64 slot; // slot start of the draw
        uint64 beaconRound; // drand round that seeded it
        uint64 drawnAt; // 0 = not drawn
        uint8 k; // seats asked for
        uint8 filled; // seats drawn
        uint16 tries; // draws from the tree, refused ones included (at most 4k)
    }

    event StakeSet(address indexed owner, uint256 weight, uint256 total);
    event BeaconVerified(uint64 indexed round, bytes32 value);
    event PanelDrawn(
        address indexed votes,
        address indexed market,
        uint8 round,
        uint64 beaconRound,
        address[] members,
        uint8[] seats,
        uint8 filled,
        uint16 tries
    );
    event PanelShort(
        address indexed votes, address indexed market, uint8 round, uint8 filled, uint8 k
    );
    event VotesBound(address[] votes);

    error NotRegistry();
    error NotVotes();
    error NotDeployer();
    error AlreadyBound();
    error BadConfig();
    error DrawClosed();
    error AlreadyDrawn();

    /// @notice The registry calls it on each weight change.
    function setStake(address owner, uint256 weight) external;

    /// @notice A votes contract notes a due draw at `slot` (it freezes the registry
    ///         from the slot start).
    function schedule(uint64 slot) external;

    /// @notice A votes contract draws `k` seats for (market, round). Returns the
    ///         members and their seats, or empty arrays when fewer than `minSeats`
    ///         seats were drawn (a short draw).
    function draw(
        address market,
        uint8 round,
        uint8 k,
        uint8 minSeats,
        uint64 deadline,
        uint64 slot,
        bytes calldata sig
    ) external returns (address[] memory members, uint8[] memory seats);

    /// @notice True while the registry may not change any weight or free stake.
    function frozen() external view returns (bool);

    function registry() external view returns (address);
}
