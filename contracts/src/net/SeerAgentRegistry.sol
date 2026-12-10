// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IIdentityRegistry} from "src/net/IIdentityRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";

/**
 * @title SeerAgentRegistry
 * @notice Shared stake registry for the Seer agent network ("pay to stake").
 *
 *  - An agent is keyed by its OWNER (a cold wallet, which can be a contract or a
 *    Safe). The owner holds the money. An optional OPERATOR (hot key) acts for the
 *    owner in votes. The operator can never move money.
 *  - An address is never both an owner and an operator.
 *  - The network adjudicators are the slashers. The deployer binds them one time.
 *    After that, there is no admin.
 *  - A slasher locks exactly LOCK for each vote. A slasher can unlock or slash only
 *    its own locks. Slashed tokens go to the slasher, which splits them.
 *  - Strikes use a sliding window. STRIKE_LIMIT strikes in any STRIKE_WINDOW start
 *    a cool-off of COOL_OFF. An agent that cools off cannot take a new lock.
 *  - Exit: requestExit, then withdraw after UNBOND when no stake is locked.
 *    Strike times and the cool-off stay with the owner address after withdraw, so a
 *    rejoin does not clear them.
 */
contract SeerAgentRegistry is ISeerAgentRegistry, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Data for one agent, keyed by owner.
    struct Agent {
        uint96 stake; // all stake, locked part included
        uint96 locked; // sum of the locks of all slashers
        uint64 joinedAt; // 0 = not joined
        uint64 exitAt; // 0 = active
        uint64 coolUntil; // no new lock before this time
        address op; // active operator (hot key), 0 = none
        address pendingOp; // proposed operator, 0 = none
        uint256 agentId; // ERC-8004 agent id, 0 = none
    }

    /// @notice Ring of the most recent strike times. 0 = empty slot.
    struct Strikes {
        uint64[8] at;
        uint8 next;
    }

    // ---------------------------------------------------------------- settings

    /// @inheritdoc ISeerAgentRegistry
    IERC20 public immutable token;
    /// @notice ERC-8004 IdentityRegistry. 0 = no agent id check.
    address public immutable IDENTITY;
    /// @notice Smallest stake of an active agent.
    uint96 public immutable MIN_STAKE;
    /// @notice Amount that one lock takes.
    uint96 public immutable LOCK;
    /// @notice Time from join until the agent can take a vote.
    uint64 public immutable SENIORITY;
    /// @notice Time from requestExit until withdraw.
    uint64 public immutable UNBOND;
    /// @notice Strikes in one window that start a cool-off (1 to 8).
    uint8 public immutable STRIKE_LIMIT;
    /// @notice Length of the sliding strike window.
    uint64 public immutable STRIKE_WINDOW;
    /// @notice Length of a cool-off.
    uint64 public immutable COOL_OFF;
    /// @notice The address that can call bindSlashers one time.
    address public immutable deployer;

    // ---------------------------------------------------------------- state

    mapping(address owner => Agent) public agents;
    mapping(address op => address owner) public ownerOfOp;
    mapping(address account => bool) public slasher;
    bool public bound;
    mapping(address by => mapping(address owner => uint96)) public lockedBy;
    /// @notice Sum of the stake of all agents.
    uint256 public totalStake;

    mapping(address owner => Strikes) internal _strikes;

    // ---------------------------------------------------------------- modifiers

    modifier onlySlasher() {
        if (!slasher[msg.sender]) revert NotSlasher();
        _;
    }

    modifier onlyJoined(address owner) {
        if (agents[owner].joinedAt == 0) revert NotJoined();
        _;
    }

    // ---------------------------------------------------------------- constructor

    constructor(
        IERC20 token_,
        address identity_,
        uint96 minStake_,
        uint96 lock_,
        uint64 seniority_,
        uint64 unbond_,
        uint8 strikeLimit_,
        uint64 strikeWindow_,
        uint64 coolOff_
    ) {
        if (address(token_) == address(0)) revert ZeroAddress();
        if (lock_ == 0 || lock_ > minStake_) revert BadConfig();
        if (strikeLimit_ == 0 || strikeLimit_ > 8) revert BadConfig();
        token = token_;
        IDENTITY = identity_;
        MIN_STAKE = minStake_;
        LOCK = lock_;
        SENIORITY = seniority_;
        UNBOND = unbond_;
        STRIKE_LIMIT = strikeLimit_;
        STRIKE_WINDOW = strikeWindow_;
        COOL_OFF = coolOff_;
        deployer = msg.sender;
    }

    // ---------------------------------------------------------------- owner

    /// @notice Joins as an owner with `amount` of stake. Approve the token first.
    /// @param agentId ERC-8004 agent id that the caller holds, or 0 for none.
    /// @param uri Free text for off-chain tools (for example an agent card URL).
    function join(uint96 amount, uint256 agentId, string calldata uri)
        external
        nonReentrant
    {
        Agent storage a = agents[msg.sender];
        if (a.joinedAt != 0) revert AlreadyJoined();
        if (ownerOfOp[msg.sender] != address(0)) revert IsOperator();
        if (amount < MIN_STAKE) revert StakeTooLow();
        _checkIdentity(agentId);

        a.stake = amount;
        a.joinedAt = uint64(block.timestamp);
        a.agentId = agentId;
        totalStake += amount;
        emit Joined(msg.sender, amount, agentId, uri);

        token.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Adds `amount` to the caller's stake. Approve the token first.
    function topUp(uint96 amount) external nonReentrant onlyJoined(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        Agent storage a = agents[msg.sender];
        a.stake += amount;
        totalStake += amount;
        emit ToppedUp(msg.sender, amount, a.stake);

        token.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Proposes `newOp` as the operator. `newOp` must call acceptOperator.
    function setOperator(address newOp) external onlyJoined(msg.sender) {
        if (
            newOp == address(0) || newOp == msg.sender || ownerOfOp[newOp] != address(0)
                || agents[newOp].joinedAt != 0
        ) revert BadOperator();
        agents[msg.sender].pendingOp = newOp;
        emit OperatorProposed(msg.sender, newOp);
    }

    /// @notice The proposed operator accepts. The old operator loses its power.
    function acceptOperator(address owner) external {
        Agent storage a = agents[owner];
        if (msg.sender != a.pendingOp || msg.sender == address(0)) {
            revert NotPendingOperator();
        }
        // Check again: the address can have become an op or an owner since the proposal.
        if (ownerOfOp[msg.sender] != address(0) || agents[msg.sender].joinedAt != 0) {
            revert BadOperator();
        }
        address old = a.op;
        if (old != address(0)) {
            delete ownerOfOp[old];
            emit OperatorRemoved(owner, old);
        }
        a.op = msg.sender;
        a.pendingOp = address(0);
        ownerOfOp[msg.sender] = owner;
        emit OperatorSet(owner, msg.sender);
    }

    /// @notice Removes the operator and the proposed operator at once (for example
    ///         after a key theft).
    function removeOperator() external onlyJoined(msg.sender) {
        Agent storage a = agents[msg.sender];
        address old = a.op;
        address pending = a.pendingOp;
        if (old == address(0) && pending == address(0)) revert NoOperator();
        a.op = address(0);
        a.pendingOp = address(0);
        if (old != address(0)) {
            delete ownerOfOp[old];
            emit OperatorRemoved(msg.sender, old);
        }
        if (pending != address(0)) emit PendingOperatorCleared(msg.sender, pending);
    }

    /// @notice Sets the ERC-8004 agent id (0 = none).
    function setAgentId(uint256 agentId) external onlyJoined(msg.sender) {
        _checkIdentity(agentId);
        agents[msg.sender].agentId = agentId;
        emit AgentIdSet(msg.sender, agentId);
    }

    /// @notice Withdraws stake above MIN_STAKE + locked. Only while active.
    function withdrawFree(uint96 amount) external nonReentrant onlyJoined(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        Agent storage a = agents[msg.sender];
        if (a.exitAt != 0) revert NotActive();
        if (amount > a.stake || a.stake - amount < uint256(MIN_STAKE) + a.locked) {
            revert StakeTooLow();
        }
        a.stake -= amount;
        totalStake -= amount;
        emit FreeWithdrawn(msg.sender, amount, a.stake);

        token.safeTransfer(msg.sender, amount);
    }

    /// @notice Starts the exit. The agent is no longer eligible and takes no new lock.
    function requestExit() external onlyJoined(msg.sender) {
        Agent storage a = agents[msg.sender];
        if (a.exitAt != 0) revert NotActive();
        a.exitAt = uint64(block.timestamp);
        emit ExitRequested(msg.sender, a.exitAt);
    }

    /// @notice Pays all stake to the owner and deletes the agent. Needs UNBOND after
    ///         requestExit and no locked stake. The strike times and coolUntil stay.
    function withdraw() external nonReentrant onlyJoined(msg.sender) {
        Agent storage a = agents[msg.sender];
        if (a.exitAt == 0) revert NotExiting();
        if (block.timestamp < uint256(a.exitAt) + UNBOND) revert Unbonding();
        if (a.locked != 0) revert StakeLocked();

        uint96 amount = a.stake;
        uint64 cool = a.coolUntil;
        address op = a.op;
        if (op != address(0)) delete ownerOfOp[op];
        delete agents[msg.sender];
        // Keep the cool-off for a rejoin. _strikes also stays.
        if (cool != 0) agents[msg.sender].coolUntil = cool;
        totalStake -= amount;
        emit Withdrawn(msg.sender, amount);

        if (amount != 0) token.safeTransfer(msg.sender, amount);
    }

    // ---------------------------------------------------------------- deployer

    /// @notice Binds the slashers. The deployer calls it one time. Then no admin is left.
    function bindSlashers(address[] calldata s) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (bound) revert AlreadyBound();
        if (s.length == 0) revert BadConfig();
        bound = true;
        for (uint256 i; i < s.length; ++i) {
            if (s[i] == address(0)) revert ZeroAddress();
            slasher[s[i]] = true;
        }
        emit SlashersBound(s);
    }

    // ---------------------------------------------------------------- slasher

    /// @inheritdoc ISeerAgentRegistry
    function lock(address owner) external onlySlasher onlyJoined(owner) {
        Agent storage a = agents[owner];
        if (a.exitAt != 0) revert NotActive();
        if (block.timestamp < a.coolUntil) revert CoolingOff();
        if (a.stake - a.locked < LOCK) revert NoFreeStake();
        a.locked += LOCK;
        lockedBy[msg.sender][owner] += LOCK;
        emit Locked(owner, msg.sender, LOCK);
    }

    /// @inheritdoc ISeerAgentRegistry
    function unlock(address owner, uint96 amount) external onlySlasher {
        uint96 own = lockedBy[msg.sender][owner];
        if (amount > own) revert OverLock();
        lockedBy[msg.sender][owner] = own - amount;
        agents[owner].locked -= amount;
        emit Unlocked(owner, msg.sender, amount);
    }

    /// @inheritdoc ISeerAgentRegistry
    function slash(address owner, uint96 amount) external nonReentrant onlySlasher {
        uint96 own = lockedBy[msg.sender][owner];
        if (amount > own) revert OverLock();
        Agent storage a = agents[owner];
        lockedBy[msg.sender][owner] = own - amount;
        a.locked -= amount;
        a.stake -= amount;
        totalStake -= amount;
        emit Slashed(owner, msg.sender, amount);

        if (amount != 0) token.safeTransfer(msg.sender, amount);
    }

    /// @inheritdoc ISeerAgentRegistry
    /// @dev Pulls first, then adds. Works after requestExit. Reverts on an agent that
    ///      is not joined, so no money lands on a deleted agent (use isJoined first).
    ///      If the stake cannot hold `amount` (uint96 overflow), the tokens go from
    ///      the slasher to the owner's wallet. So a large stake cannot block a payout.
    function credit(address owner, uint96 amount)
        external
        nonReentrant
        onlySlasher
        onlyJoined(owner)
    {
        Agent storage a = agents[owner];
        if (uint256(a.stake) + amount > type(uint96).max) {
            emit CreditedToWallet(owner, msg.sender, amount);
            token.safeTransferFrom(msg.sender, owner, amount);
            return;
        }
        if (amount != 0) {
            token.safeTransferFrom(msg.sender, address(this), amount);
        }
        a.stake += amount;
        totalStake += amount;
        emit Credited(owner, msg.sender, amount);
    }

    /// @inheritdoc ISeerAgentRegistry
    function strike(address owner) external onlySlasher onlyJoined(owner) {
        Strikes storage s = _strikes[owner];
        s.at[s.next] = uint64(block.timestamp);
        s.next = uint8((uint256(s.next) + 1) % STRIKE_LIMIT);

        uint8 n = _countStrikes(owner);
        Agent storage a = agents[owner];
        if (n >= STRIKE_LIMIT) {
            a.coolUntil = uint64(block.timestamp) + COOL_OFF;
            delete _strikes[owner];
        }
        emit Struck(owner, n, a.coolUntil);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc ISeerAgentRegistry
    function resolve(address caller) external view returns (address owner) {
        if (agents[caller].joinedAt != 0) return caller;
        owner = ownerOfOp[caller];
        if (owner == address(0)) revert NotAgent();
    }

    /// @inheritdoc ISeerAgentRegistry
    function isJoined(address owner) external view returns (bool) {
        return agents[owner].joinedAt != 0;
    }

    /// @inheritdoc ISeerAgentRegistry
    function eligible(address owner, uint64 deadline) external view returns (bool) {
        Agent storage a = agents[owner];
        return a.joinedAt != 0 && a.exitAt == 0 && a.stake >= MIN_STAKE
            && a.stake - a.locked >= LOCK && uint256(a.joinedAt) + SENIORITY <= deadline
            && block.timestamp >= a.coolUntil;
    }

    /// @inheritdoc ISeerAgentRegistry
    function freeStake(address owner) external view returns (uint96) {
        Agent storage a = agents[owner];
        return a.stake - a.locked;
    }

    /// @inheritdoc ISeerAgentRegistry
    function strikesInWindow(address owner) external view returns (uint8) {
        return _countStrikes(owner);
    }

    /// @notice The stored strike times (ring of STRIKE_LIMIT slots, 0 = empty).
    function strikeTimes(address owner) external view returns (uint64[8] memory) {
        return _strikes[owner].at;
    }

    // ---------------------------------------------------------------- internal

    function _checkIdentity(uint256 agentId) internal view {
        if (agentId != 0 && IDENTITY != address(0)) {
            if (IIdentityRegistry(IDENTITY).ownerOf(agentId) != msg.sender) {
                revert NotIdentityOwner();
            }
        }
    }

    /// @dev Counts the stored strikes in [now - STRIKE_WINDOW, now].
    function _countStrikes(address owner) internal view returns (uint8 n) {
        Strikes storage s = _strikes[owner];
        uint8 limit = STRIKE_LIMIT;
        for (uint256 i; i < limit; ++i) {
            uint64 t = s.at[i];
            if (t != 0 && block.timestamp - t <= STRIKE_WINDOW) ++n;
        }
    }
}
