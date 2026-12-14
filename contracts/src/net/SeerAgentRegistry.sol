// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Nonces} from "@openzeppelin/contracts/utils/Nonces.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {
    SignatureChecker
} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {IIdentityRegistry} from "src/net/IIdentityRegistry.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {IERC3009} from "src/net/IERC3009.sol";
import {IPermit2} from "src/net/IPermit2.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";

/**
 * @title SeerAgentRegistry
 * @notice Shared stake registry for the Seer agent network ("pay to stake").
 *
 *  - An agent is keyed by its OWNER (a cold wallet, which can be a contract or a
 *    Safe). The owner holds the money. An optional OPERATOR (hot key) acts for the
 *    owner in votes. The operator can never move money.
 *  - An address is never both an owner and an operator.
 *  - The network payouts contract is the slasher. The deployer binds it and the
 *    panel one time. After that, there is no admin.
 *  - Draw weight: an agent's stake, capped at MAX_WEIGHT (0 = no cap), while it is
 *    joined for SENIORITY or longer, not exiting, not cooling off and at MIN_STAKE
 *    or more; else 0. Each change of the weight is sent to the panel's stake tree
 *    (SeerNetPanel.setStake). When the agent is SENIORITY old, and after a
 *    cool-off ends, anyone calls sync to put the agent in the tree. The cap only
 *    limits the chance to be drawn. It does not limit the stake, the locks or the
 *    seats an owner can take in one draw (free stake / LOCK), and lock() never
 *    reads it.
 *  - Freeze: in a slot with a due panel draw, the panel is frozen for up to
 *    10 minutes. Then every call that can change a weight or free stake reverts
 *    with Frozen (join, top-up, withdraw, exit, credit, slash, strike, unlock,
 *    sync). lock, resolve, the operator calls and the views stay open.
 *  - A slasher locks seats * LOCK for each drawn panel seat. A slasher can unlock
 *    or slash only its own locks. Slashed tokens go to the slasher, which splits
 *    them.
 *  - Strikes use a sliding window. STRIKE_LIMIT strikes in any STRIKE_WINDOW start
 *    a cool-off of COOL_OFF. An agent that cools off cannot take a new lock.
 *  - Exit: requestExit, then withdraw after UNBOND when no stake is locked.
 *    Strike times, the cool-off and the track record stay with the owner address
 *    after withdraw, so a rejoin does not clear them.
 *  - Three ways to pay stake in: plain approve, EIP-3009 receiveWithAuthorization
 *    (real USDG), and Permit2 permitWitnessTransferFrom (any ERC-20). With the two
 *    signed ways, a relayer can send the transaction for the owner. The owner's
 *    signature binds the action (operator, agentId, amount), so a relayer cannot
 *    change it.
 *  - The owner can also set or remove the operator with an EIP-712 signature
 *    (ECDSA or ERC-1271, through OZ SignatureChecker).
 *  - All money paths (withdrawFree, requestExit, withdraw) use msg.sender as the
 *    owner. An operator is never an owner, so the operator key cannot use them.
 */
contract SeerAgentRegistry is ISeerAgentRegistry, ReentrancyGuard, EIP712, Nonces {
    using SafeERC20 for IERC20;

    /// @notice Data for one agent, keyed by owner.
    struct Agent {
        uint96 stake; // all stake, locked part included
        uint96 locked; // sum of the locks of all slashers
        uint64 joinedAt; // 0 = not joined
        uint64 exitAt; // 0 = active
        uint64 coolUntil; // no new lock before this time
        uint96 weight; // draw weight last sent to the panel
        address op; // active operator (hot key), 0 = none
        address pendingOp; // proposed operator, 0 = none
        uint256 agentId; // ERC-8004 agent id, 0 = none
    }

    /// @notice Counted votes and correct votes. Written by the slashers.
    struct Record {
        uint32 votes;
        uint32 wins;
    }

    /// @notice Signature fields for EIP-3009 receiveWithAuthorization.
    struct Auth {
        uint256 validAfter;
        uint256 validBefore;
        bytes32 salt; // makes the bound nonce unique
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice Ring of the most recent strike times. 0 = empty slot.
    struct Strikes {
        uint64[8] at;
        uint8 next;
    }

    // ---------------------------------------------------------------- constants

    /// @notice Uniswap Permit2. Same address on all chains.
    IPermit2 public constant PERMIT2 =
        IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3);

    /// @notice Permit2 witness for a join. The cold owner signs the stake, the
    ///         operator and the agent id in one message.
    bytes32 public constant STAKE_WITNESS_TYPEHASH =
        keccak256("SeerStake(address operator,uint256 agentId,uint256 amount)");
    string internal constant STAKE_WITNESS_TYPE = "SeerStake witness)SeerStake(address operator,uint256 agentId,uint256 amount)"
        "TokenPermissions(address token,uint256 amount)";

    /// @notice Permit2 witness for a top-up.
    bytes32 public constant TOPUP_WITNESS_TYPEHASH =
        keccak256("SeerTopUp(uint256 amount)");
    string internal constant TOPUP_WITNESS_TYPE = "SeerTopUp witness)SeerTopUp(uint256 amount)"
        "TokenPermissions(address token,uint256 amount)";

    /// @notice Tags that bind an EIP-3009 nonce to one action.
    bytes32 public constant JOIN_AUTH_TAG = keccak256("SeerJoin");
    bytes32 public constant TOPUP_AUTH_TAG = keccak256("SeerTopUp");

    /// @notice EIP-712 types for owner signatures on this registry.
    bytes32 public constant SET_OPERATOR_TYPEHASH = keccak256(
        "SetOperator(address owner,address operator,uint256 nonce,uint256 deadline)"
    );
    bytes32 public constant REMOVE_OPERATOR_TYPEHASH =
        keccak256("RemoveOperator(address owner,uint256 nonce,uint256 deadline)");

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
    /// @notice Largest draw weight of one owner (0 = no cap). More stake than this
    ///         gives no more chance to be drawn.
    uint96 public immutable MAX_WEIGHT;
    /// @notice The address that can call bindSlashers one time.
    address public immutable deployer;

    // ---------------------------------------------------------------- state

    mapping(address owner => Agent) public agents;
    mapping(address op => address owner) public ownerOfOp;
    mapping(address account => bool) public slasher;
    bool public bound;
    /// @inheritdoc ISeerAgentRegistry
    address public panel;
    mapping(address by => mapping(address owner => uint96)) public lockedBy;
    /// @notice Sum of the stake of all agents.
    uint256 public totalStake;

    mapping(address owner => Strikes) internal _strikes;
    mapping(address owner => Record) internal _records;

    // ---------------------------------------------------------------- modifiers

    modifier onlySlasher() {
        if (!slasher[msg.sender]) revert NotSlasher();
        _;
    }

    modifier onlyJoined(address owner) {
        if (agents[owner].joinedAt == 0) revert NotJoined();
        _;
    }

    /// @dev No weight or free stake may change while a panel draw is due.
    modifier notFrozen() {
        address p = panel;
        if (p != address(0) && ISeerNetPanel(p).frozen()) revert Frozen();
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
        uint64 coolOff_,
        uint96 maxWeight_
    ) EIP712("SeerAgentRegistry", "1") {
        if (address(token_) == address(0)) revert ZeroAddress();
        if (lock_ == 0 || lock_ > minStake_) revert BadConfig();
        if (strikeLimit_ == 0 || strikeLimit_ > 8) revert BadConfig();
        if (maxWeight_ != 0 && maxWeight_ < minStake_) revert BadConfig();
        token = token_;
        IDENTITY = identity_;
        MIN_STAKE = minStake_;
        LOCK = lock_;
        SENIORITY = seniority_;
        UNBOND = unbond_;
        STRIKE_LIMIT = strikeLimit_;
        STRIKE_WINDOW = strikeWindow_;
        COOL_OFF = coolOff_;
        MAX_WEIGHT = maxWeight_;
        deployer = msg.sender;
    }

    // ---------------------------------------------------------------- owner

    /// @notice Joins as an owner with `amount` of stake. Approve the token first.
    /// @param agentId ERC-8004 agent id that the caller holds, or 0 for none.
    /// @param uri Free text for off-chain tools (for example an agent card URL).
    function join(uint96 amount, uint256 agentId, string calldata uri)
        external
        nonReentrant
        notFrozen
    {
        _join(msg.sender, amount, agentId, uri);
        token.safeTransferFrom(msg.sender, address(this), amount);
        _sync(msg.sender);
    }

    /// @notice Joins `owner` with an EIP-3009 authorization (real USDG). Anyone can
    ///         send it. The owner signs ReceiveWithAuthorization(from = owner,
    ///         to = this registry, value = amount, nonce = joinNonce(...)).
    /// @param operator Hot key to propose, or 0. If the caller is this operator, it
    ///        is set at once (the caller accepts by sending the transaction).
    function joinWithAuthorization(
        address owner,
        uint96 amount,
        uint256 agentId,
        address operator,
        Auth calldata auth
    ) external nonReentrant notFrozen {
        _join(owner, amount, agentId, "");
        _bindOperator(owner, operator);
        _receive(
            owner, amount, joinNonce(owner, operator, agentId, amount, auth.salt), auth
        );
        _sync(owner);
    }

    /// @notice Joins `owner` with a Permit2 signature. Anyone can send it. The owner
    ///         signs PermitWitnessTransferFrom with spender = this registry, the
    ///         token, `amount`, and the witness SeerStake{operator, agentId, amount}.
    /// @param operator Hot key to propose, or 0. If the caller is this operator, it
    ///        is set at once.
    function joinWithPermit2(
        address owner,
        uint96 amount,
        uint256 agentId,
        address operator,
        uint256 nonce,
        uint256 deadline,
        bytes calldata sig
    ) external nonReentrant notFrozen {
        _join(owner, amount, agentId, "");
        _bindOperator(owner, operator);
        bytes32 witness = keccak256(
            abi.encode(STAKE_WITNESS_TYPEHASH, operator, agentId, uint256(amount))
        );
        _permit2(owner, amount, nonce, deadline, witness, STAKE_WITNESS_TYPE, sig);
        _sync(owner);
    }

    /// @notice Adds `amount` to the caller's stake. Approve the token first.
    function topUp(uint96 amount) external nonReentrant notFrozen {
        _topUp(msg.sender, amount);
        token.safeTransferFrom(msg.sender, address(this), amount);
        _sync(msg.sender);
    }

    /// @notice Adds `amount` to `owner`'s stake with an EIP-3009 authorization.
    ///         The nonce is topUpNonce(owner, amount, salt). Anyone can send it.
    function topUpWithAuthorization(address owner, uint96 amount, Auth calldata auth)
        external
        nonReentrant
        notFrozen
    {
        _topUp(owner, amount);
        _receive(owner, amount, topUpNonce(owner, amount, auth.salt), auth);
        _sync(owner);
    }

    /// @notice Adds `amount` to `owner`'s stake with a Permit2 signature and the
    ///         witness SeerTopUp{amount}. Anyone can send it.
    function topUpWithPermit2(
        address owner,
        uint96 amount,
        uint256 nonce,
        uint256 deadline,
        bytes calldata sig
    ) external nonReentrant notFrozen {
        _topUp(owner, amount);
        bytes32 witness = keccak256(abi.encode(TOPUP_WITNESS_TYPEHASH, uint256(amount)));
        _permit2(owner, amount, nonce, deadline, witness, TOPUP_WITNESS_TYPE, sig);
        _sync(owner);
    }

    /// @notice Proposes `newOp` as the operator. `newOp` must call acceptOperator.
    function setOperator(address newOp) external onlyJoined(msg.sender) {
        _proposeOperator(msg.sender, newOp);
    }

    /// @notice Proposes `newOp` for `owner` with the owner's EIP-712 signature of
    ///         SetOperator(owner, operator, nonce, deadline). Anyone can send it. If
    ///         the caller is `newOp`, it is set at once.
    /// @param sig ECDSA signature, or ERC-1271 data if the owner is a contract.
    function setOperatorBySig(
        address owner,
        address newOp,
        uint256 deadline,
        bytes calldata sig
    ) external onlyJoined(owner) {
        _checkOwnerSig(
            owner,
            keccak256(
                abi.encode(
                    SET_OPERATOR_TYPEHASH, owner, newOp, _useNonce(owner), deadline
                )
            ),
            deadline,
            sig
        );
        _bindOperator(owner, newOp);
    }

    /// @notice The proposed operator accepts. The old operator loses its power.
    function acceptOperator(address owner) external {
        if (msg.sender != agents[owner].pendingOp || msg.sender == address(0)) {
            revert NotPendingOperator();
        }
        _acceptOperator(owner, msg.sender);
    }

    /// @notice Removes the operator and the proposed operator at once (for example
    ///         after a key theft).
    function removeOperator() external onlyJoined(msg.sender) {
        _removeOperator(msg.sender);
    }

    /// @notice Same as removeOperator, with the owner's EIP-712 signature of
    ///         RemoveOperator(owner, nonce, deadline). Anyone can send it, so a cold
    ///         owner with no gas can still cut off a stolen operator key.
    function removeOperatorBySig(address owner, uint256 deadline, bytes calldata sig)
        external
        onlyJoined(owner)
    {
        _checkOwnerSig(
            owner,
            keccak256(
                abi.encode(REMOVE_OPERATOR_TYPEHASH, owner, _useNonce(owner), deadline)
            ),
            deadline,
            sig
        );
        _removeOperator(owner);
    }

    /// @notice Uses up the caller's current signature nonce. This cancels a
    ///         SetOperator or RemoveOperator signature that is not sent yet.
    function useNonce() external {
        _useNonce(msg.sender);
    }

    /// @notice Sets the ERC-8004 agent id (0 = none).
    function setAgentId(uint256 agentId) external onlyJoined(msg.sender) {
        _checkIdentity(msg.sender, agentId);
        agents[msg.sender].agentId = agentId;
        emit AgentIdSet(msg.sender, agentId);
    }

    /// @notice Withdraws stake above MIN_STAKE + locked. Only while active.
    function withdrawFree(uint96 amount)
        external
        nonReentrant
        notFrozen
        onlyJoined(msg.sender)
    {
        if (amount == 0) revert ZeroAmount();
        Agent storage a = agents[msg.sender];
        if (a.exitAt != 0) revert NotActive();
        if (amount > a.stake || a.stake - amount < uint256(MIN_STAKE) + a.locked) {
            revert StakeTooLow();
        }
        a.stake -= amount;
        totalStake -= amount;
        emit FreeWithdrawn(msg.sender, amount, a.stake);
        _sync(msg.sender);

        token.safeTransfer(msg.sender, amount);
    }

    /// @notice Starts the exit. The agent is no longer eligible and takes no new lock.
    function requestExit() external notFrozen onlyJoined(msg.sender) {
        Agent storage a = agents[msg.sender];
        if (a.exitAt != 0) revert NotActive();
        a.exitAt = uint64(block.timestamp);
        emit ExitRequested(msg.sender, a.exitAt);
        _sync(msg.sender);
    }

    /// @notice Pays all stake to the owner and deletes the agent. Needs UNBOND after
    ///         requestExit and no locked stake. The strike times and coolUntil stay.
    /// @dev The weight is already 0 (requestExit synced it).
    function withdraw() external nonReentrant notFrozen onlyJoined(msg.sender) {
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

    /// @notice Binds the slashers and the panel (its registry must be this
    ///         contract). The deployer calls it one time. Then no admin is left.
    function bindSlashers(address[] calldata s, address panel_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (bound) revert AlreadyBound();
        if (s.length == 0) revert BadConfig();
        if (panel_.code.length == 0 || ISeerNetPanel(panel_).registry() != address(this))
        {
            revert BadPanel();
        }
        bound = true;
        panel = panel_;
        for (uint256 i; i < s.length; ++i) {
            if (s[i] == address(0)) revert ZeroAddress();
            slasher[s[i]] = true;
        }
        emit SlashersBound(s, panel_);
    }

    // ---------------------------------------------------------------- slasher

    /// @inheritdoc ISeerAgentRegistry
    /// @dev The weight counts locked stake too, so a lock needs no sync.
    function lock(address owner, uint96 amount) external onlySlasher onlyJoined(owner) {
        if (amount == 0) revert ZeroAmount();
        Agent storage a = agents[owner];
        if (a.exitAt != 0) revert NotActive();
        if (block.timestamp < a.coolUntil) revert CoolingOff();
        if (a.stake - a.locked < amount) revert NoFreeStake();
        a.locked += amount;
        lockedBy[msg.sender][owner] += amount;
        emit Locked(owner, msg.sender, amount);
    }

    /// @inheritdoc ISeerAgentRegistry
    function unlock(address owner, uint96 amount) external notFrozen onlySlasher {
        uint96 own = lockedBy[msg.sender][owner];
        if (amount > own) revert OverLock();
        lockedBy[msg.sender][owner] = own - amount;
        agents[owner].locked -= amount;
        emit Unlocked(owner, msg.sender, amount);
    }

    /// @inheritdoc ISeerAgentRegistry
    function slash(address owner, uint96 amount)
        external
        nonReentrant
        notFrozen
        onlySlasher
    {
        uint96 own = lockedBy[msg.sender][owner];
        if (amount > own) revert OverLock();
        Agent storage a = agents[owner];
        lockedBy[msg.sender][owner] = own - amount;
        a.locked -= amount;
        a.stake -= amount;
        totalStake -= amount;
        emit Slashed(owner, msg.sender, amount);
        _sync(owner);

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
        notFrozen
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
        _sync(owner);
    }

    /// @inheritdoc ISeerAgentRegistry
    function strike(address owner) external notFrozen onlySlasher onlyJoined(owner) {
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
        _sync(owner);
    }

    /// @inheritdoc ISeerAgentRegistry
    function tally(address owner, bool correct) external onlySlasher {
        Record storage r = _records[owner];
        uint32 votes = r.votes + 1;
        uint32 wins = correct ? r.wins + 1 : r.wins;
        r.votes = votes;
        r.wins = wins;
        emit Tallied(owner, correct, votes, wins);
    }

    /// @inheritdoc ISeerAgentRegistry
    function sync(address owner) external notFrozen {
        _sync(owner);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc ISeerAgentRegistry
    function weightOf(address owner) external view returns (uint96) {
        return agents[owner].weight;
    }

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

    /// @inheritdoc ISeerAgentRegistry
    function trackRecord(address owner)
        external
        view
        returns (uint32 votes, uint32 wins, uint8 strikes)
    {
        Record storage r = _records[owner];
        return (r.votes, r.wins, _countStrikes(owner));
    }

    /// @notice The EIP-3009 nonce for joinWithAuthorization. It binds the
    ///         authorization to this registry, this chain and the join fields.
    function joinNonce(
        address owner,
        address operator,
        uint256 agentId,
        uint96 amount,
        bytes32 salt
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                JOIN_AUTH_TAG,
                address(this),
                block.chainid,
                owner,
                operator,
                agentId,
                amount,
                salt
            )
        );
    }

    /// @notice The EIP-3009 nonce for topUpWithAuthorization.
    function topUpNonce(address owner, uint96 amount, bytes32 salt)
        public
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(TOPUP_AUTH_TAG, address(this), block.chainid, owner, amount, salt)
        );
    }

    /// @notice The EIP-712 domain separator for owner signatures.
    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice The stored strike times (ring of STRIKE_LIMIT slots, 0 = empty).
    function strikeTimes(address owner) external view returns (uint64[8] memory) {
        return _strikes[owner].at;
    }

    // ---------------------------------------------------------------- internal

    function _checkIdentity(address owner, uint256 agentId) internal view {
        if (agentId != 0 && IDENTITY != address(0)) {
            if (IIdentityRegistry(IDENTITY).ownerOf(agentId) != owner) {
                revert NotIdentityOwner();
            }
        }
    }

    /// @dev Writes a new agent. The caller pulls the tokens after this.
    function _join(address owner, uint96 amount, uint256 agentId, string memory uri)
        internal
    {
        if (owner == address(0)) revert ZeroAddress();
        Agent storage a = agents[owner];
        if (a.joinedAt != 0) revert AlreadyJoined();
        if (ownerOfOp[owner] != address(0)) revert IsOperator();
        if (amount < MIN_STAKE) revert StakeTooLow();
        _checkIdentity(owner, agentId);

        a.stake = amount;
        a.joinedAt = uint64(block.timestamp);
        a.agentId = agentId;
        totalStake += amount;
        emit Joined(owner, amount, agentId, uri);
    }

    /// @dev Adds to the stake. The caller pulls the tokens after this.
    function _topUp(address owner, uint96 amount) internal onlyJoined(owner) {
        if (amount == 0) revert ZeroAmount();
        Agent storage a = agents[owner];
        a.stake += amount;
        totalStake += amount;
        emit ToppedUp(owner, amount, a.stake);
    }

    /// @dev Pulls with EIP-3009. The token checks the owner's signature and the
    ///      nonce, and that this registry is the payee. A Paxos token (USDG) does not
    ///      revert on a used nonce: it returns with no transfer. So the balance must
    ///      grow by `amount`, else the call reverts (no stake without the tokens).
    function _receive(address owner, uint96 amount, bytes32 nonce, Auth calldata auth)
        internal
    {
        uint256 before = token.balanceOf(address(this));
        IERC3009(address(token))
            .receiveWithAuthorization(
                owner,
                address(this),
                amount,
                auth.validAfter,
                auth.validBefore,
                nonce,
                auth.v,
                auth.r,
                auth.s
            );
        if (token.balanceOf(address(this)) - before != amount) revert NotPaid();
    }

    /// @dev Pulls with Permit2. Permit2 checks the owner's signature (ECDSA or
    ///      ERC-1271), the nonce, the deadline, the witness, and that this registry
    ///      is the spender.
    function _permit2(
        address owner,
        uint96 amount,
        uint256 nonce,
        uint256 deadline,
        bytes32 witness,
        string memory witnessType,
        bytes calldata sig
    ) internal {
        PERMIT2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom(
                IPermit2.TokenPermissions(address(token), amount), nonce, deadline
            ),
            IPermit2.SignatureTransferDetails(address(this), amount),
            owner,
            witness,
            witnessType,
            sig
        );
    }

    /// @dev Checks an owner signature (ECDSA or ERC-1271) on this registry's domain.
    function _checkOwnerSig(
        address owner,
        bytes32 structHash,
        uint256 deadline,
        bytes calldata sig
    ) internal view {
        if (block.timestamp > deadline) revert Expired();
        if (!SignatureChecker.isValidSignatureNow(
                owner, _hashTypedDataV4(structHash), sig
            )) {
            revert BadSignature();
        }
    }

    /// @dev Proposes `op` (0 = do nothing). If the caller is `op`, it accepts now.
    function _bindOperator(address owner, address op) internal {
        if (op == address(0)) return;
        _proposeOperator(owner, op);
        if (msg.sender == op) _acceptOperator(owner, op);
    }

    function _proposeOperator(address owner, address newOp) internal {
        if (
            newOp == address(0) || newOp == owner || ownerOfOp[newOp] != address(0)
                || agents[newOp].joinedAt != 0
        ) revert BadOperator();
        agents[owner].pendingOp = newOp;
        emit OperatorProposed(owner, newOp);
    }

    /// @dev `op` must be the pending operator of `owner`.
    function _acceptOperator(address owner, address op) internal {
        // Check again: the address can have become an op or an owner since the proposal.
        if (ownerOfOp[op] != address(0) || agents[op].joinedAt != 0) {
            revert BadOperator();
        }
        Agent storage a = agents[owner];
        address old = a.op;
        if (old != address(0)) {
            delete ownerOfOp[old];
            emit OperatorRemoved(owner, old);
        }
        a.op = op;
        a.pendingOp = address(0);
        ownerOfOp[op] = owner;
        emit OperatorSet(owner, op);
    }

    function _removeOperator(address owner) internal {
        Agent storage a = agents[owner];
        address old = a.op;
        address pending = a.pendingOp;
        if (old == address(0) && pending == address(0)) revert NoOperator();
        a.op = address(0);
        a.pendingOp = address(0);
        if (old != address(0)) {
            delete ownerOfOp[old];
            emit OperatorRemoved(owner, old);
        }
        if (pending != address(0)) emit PendingOperatorCleared(owner, pending);
    }

    /// @dev The draw weight rule.
    ///      An owner joins the tree only once it is SENIORITY old (sync then), so
    ///      new stake can never fill the tree with weight that cannot sit.
    ///      The weight is min(stake, MAX_WEIGHT). MAX_WEIGHT is immutable and every
    ///      stake change syncs, so the tree never holds more than the cap for one
    ///      owner. lock() does not read the weight, so the cap never makes it revert.
    function _weight(Agent storage a) internal view returns (uint96) {
        if (
            a.joinedAt == 0 || a.exitAt != 0 || a.stake < MIN_STAKE
                || block.timestamp < a.coolUntil
                || block.timestamp < uint256(a.joinedAt) + SENIORITY
        ) return 0;
        uint96 cap = MAX_WEIGHT;
        return cap != 0 && a.stake > cap ? cap : a.stake;
    }

    /// @dev Sends a changed weight to the panel. Before the panel is bound, it
    ///      stores nothing (sync later puts the agent in the tree).
    function _sync(address owner) internal {
        address p = panel;
        if (p == address(0)) return;
        Agent storage a = agents[owner];
        uint96 w = _weight(a);
        if (w != a.weight) {
            a.weight = w;
            ISeerNetPanel(p).setStake(owner, w);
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
