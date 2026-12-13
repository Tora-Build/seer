// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title ISeerAgentRegistry
/// @notice The stake registry of the Seer agent network. The network adjudicators
///         (the slashers) use this interface.
/// @dev An agent is keyed by its OWNER (the cold wallet). An optional OPERATOR (hot
///      key) acts for the owner in votes. The operator can never move money.
interface ISeerAgentRegistry {
    // ---------------------------------------------------------------- errors

    error BadConfig();
    error ZeroAmount();
    error ZeroAddress();
    error AlreadyJoined();
    error NotJoined();
    error IsOperator();
    error StakeTooLow();
    error NotIdentityOwner();
    error BadOperator();
    error NotPendingOperator();
    error NoOperator();
    error NotActive();
    error NotExiting();
    error Unbonding();
    error StakeLocked();
    error NotDeployer();
    error AlreadyBound();
    error NotSlasher();
    error NoFreeStake();
    error CoolingOff();
    error OverLock();
    error NotAgent();
    error Expired();
    error BadSignature();
    error Frozen();
    error BadPanel();
    /// @notice An EIP-3009 pull did not move the full amount (for example a used
    ///         nonce on a Paxos token, which returns with no transfer).
    error NotPaid();

    // ---------------------------------------------------------------- events

    event Joined(address indexed owner, uint96 stake, uint256 agentId, string uri);
    event ToppedUp(address indexed owner, uint96 amount, uint96 stake);
    event OperatorProposed(address indexed owner, address indexed op);
    event OperatorSet(address indexed owner, address indexed op);
    event OperatorRemoved(address indexed owner, address indexed op);
    event PendingOperatorCleared(address indexed owner, address indexed op);
    event AgentIdSet(address indexed owner, uint256 agentId);
    event ExitRequested(address indexed owner, uint64 exitAt);
    event Withdrawn(address indexed owner, uint96 amount);
    event FreeWithdrawn(address indexed owner, uint96 amount, uint96 stake);
    event Locked(address indexed owner, address indexed slasher, uint96 amount);
    event Unlocked(address indexed owner, address indexed slasher, uint96 amount);
    event Slashed(address indexed owner, address indexed slasher, uint96 amount);
    event Credited(address indexed owner, address indexed slasher, uint96 amount);
    event CreditedToWallet(address indexed owner, address indexed slasher, uint96 amount);
    event Struck(address indexed owner, uint8 strikes, uint64 coolUntil);
    event SlashersBound(address[] slashers, address panel);
    event Tallied(address indexed owner, bool correct, uint32 votes, uint32 wins);

    // ---------------------------------------------------------------- slasher

    /// @notice Locks `amount` of the owner's free stake for the caller (seats
    ///         times LOCK). Open in a frozen window: only panel draws lock.
    function lock(address owner, uint96 amount) external;

    /// @notice Releases `amount` of the caller's own lock on the owner.
    function unlock(address owner, uint96 amount) external;

    /// @notice Takes `amount` of the caller's own lock on the owner and sends it to
    ///         the caller.
    function slash(address owner, uint96 amount) external;

    /// @notice Pulls `amount` from the caller and adds it to the owner's stake.
    ///         Reverts if the owner is not joined (check isJoined first). If the stake
    ///         cannot hold `amount`, the tokens go to the owner's wallet.
    function credit(address owner, uint96 amount) external;

    /// @notice Records a strike. Enough strikes in the window start a cool-off.
    function strike(address owner) external;

    /// @notice Adds one counted vote to the owner's track record. `correct` is true
    ///         if the vote matched the final outcome. The record stays after withdraw.
    function tally(address owner, bool correct) external;

    // ---------------------------------------------------------------- views

    /// @notice Returns the owner for a caller: the caller if it is an owner, else
    ///         the owner that the caller is the operator for. Reverts if neither.
    function resolve(address caller) external view returns (address owner);

    /// @notice True if the owner has joined and has not withdrawn.
    function isJoined(address owner) external view returns (bool);

    /// @notice Sends the owner's draw weight to the panel again (anyone). Use it
    ///         once the owner is SENIORITY old, and after a cool-off ends; every
    ///         other change syncs itself.
    function sync(address owner) external;

    /// @notice The panel that holds the stake tree (0 until bindSlashers).
    function panel() external view returns (address);

    /// @notice The draw weight last sent to the panel: the stake, capped at
    ///         MAX_WEIGHT (0 = no cap), while the owner is joined for SENIORITY or
    ///         longer, not exiting, not cooling and at MIN_STAKE or more, else 0.
    function weightOf(address owner) external view returns (uint96);

    /// @notice True if the owner can take one seat (LOCK) for a vote with this
    ///         deadline.
    function eligible(address owner, uint64 deadline) external view returns (bool);

    /// @notice Stake that is not locked.
    function freeStake(address owner) external view returns (uint96);

    /// @notice Number of strikes in the last STRIKE_WINDOW.
    function strikesInWindow(address owner) external view returns (uint8);

    /// @notice The owner's track record: counted votes, correct votes, and strikes
    ///         in the window. An adjudicator can use it for a per-market minimum.
    function trackRecord(address owner)
        external
        view
        returns (uint32 votes, uint32 wins, uint8 strikes);

    /// @notice Amount that slasher `by` holds locked on `owner`.
    function lockedBy(address by, address owner) external view returns (uint96);

    /// @notice True if the address is a bound slasher.
    function slasher(address account) external view returns (bool);

    /// @notice The stake token. A slasher approves it before `credit`.
    function token() external view returns (IERC20);

    function LOCK() external view returns (uint96);
    function MIN_STAKE() external view returns (uint96);
    function SENIORITY() external view returns (uint64);
    function MAX_WEIGHT() external view returns (uint96);
}
