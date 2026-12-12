// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetVotes} from "src/net/ISeerNetVotes.sol";
import {DrandBeacon} from "src/net/lib/DrandBeacon.sol";
import {NetTime} from "src/net/lib/NetTime.sol";
import {StakeTree} from "src/net/lib/StakeTree.sol";

/// @notice The registry reads the panel uses.
interface IPanelRegistry {
    function agents(address owner)
        external
        view
        returns (
            uint96 stake,
            uint96 locked,
            uint64 joinedAt,
            uint64 exitAt,
            uint64 coolUntil,
            uint96 weight,
            address op,
            address pendingOp,
            uint256 agentId
        );
    function LOCK() external view returns (uint96);
    function MIN_STAKE() external view returns (uint96);
    function SENIORITY() external view returns (uint64);
}

/**
 * @title SeerNetPanel
 * @notice The stake tree and the random panel of the Seer agent network.
 *
 *  - Stake tree: the registry sends each agent's draw weight here (setStake). A
 *    draw picks an owner with a chance of weight / total (StakeTree).
 *  - Randomness: the drand quicknet beacon (BLS12-381, checked on chain with the
 *    EIP-2537 precompiles, DrandBeacon). The public key, genesis and period are
 *    constructor settings; the constructor checks one real (sample) beacon.
 *  - Slots: a votes contract schedules each draw at a slot start (a whole UTC
 *    hour). From the slot start the registry is frozen (frozen()), so no stake can
 *    move after the beacon is public. The beacon round is the first round at or
 *    after slot + DRAW_DELAY. The draw is allowed from the beacon time until
 *    slot + DRAW_WINDOW. The freeze ends when all due draws of the slot are done,
 *    or at slot + DRAW_WINDOW.
 *  - Draw: k seats with replacement. A landing on an owner that cannot take one
 *    more seat takes that owner out of this draw (its range is skipped in the
 *    next tries), so stake that cannot sit never uses up the tries. At most
 *    4 * k tries in all. An owner can sit if: joined, not exiting, stake >=
 *    MIN_STAKE, not cooling at the slot start, joined at least SENIORITY before
 *    the market deadline, room for one more seat, and the votes contract allows
 *    it (canSit).
 *  - Room: an owner's seats in one draw are at most its free stake at the slot
 *    start, in seats (LOCK), divided by the number of draws scheduled for the
 *    slot (floor). So all draws of a slot fit in the owner's free stake, and the
 *    panel of a market does not depend on the order in which the slot's draws
 *    run. With one draw in the slot, this is free stake / LOCK.
 *  - Fewer than minSeats seats: a short draw. No seat is stored.
 *  No admin after the deploy: the deployer binds the votes contracts once.
 */
contract SeerNetPanel is ISeerNetPanel {
    using StakeTree for StakeTree.Tree;

    uint64 public constant SLOT = NetTime.SLOT;
    uint64 public constant DRAW_DELAY = NetTime.DRAW_DELAY;
    uint64 public constant DRAW_WINDOW = NetTime.DRAW_WINDOW;

    IPanelRegistry internal immutable _registry;
    address public immutable deployer;
    /// @notice drand chain genesis time and period (seconds).
    uint64 public immutable GENESIS;
    uint64 public immutable PERIOD;
    uint96 internal immutable LOCK;
    uint96 internal immutable MIN_STAKE;
    uint64 internal immutable SENIORITY;
    // drand public key (G2, EIP-2537): x.c0, x.c1, y.c0, y.c1, each as hi and lo words.
    uint256 internal immutable PK0;
    uint256 internal immutable PK1;
    uint256 internal immutable PK2;
    uint256 internal immutable PK3;
    uint256 internal immutable PK4;
    uint256 internal immutable PK5;
    uint256 internal immutable PK6;
    uint256 internal immutable PK7;

    StakeTree.Tree internal _tree;
    /// @notice Bound votes contracts.
    mapping(address => bool) public isVotes;
    bool public bound;
    /// @notice Due draws per slot (a draw takes one off).
    mapping(uint64 slot => uint32) public pending;
    /// @notice Draws scheduled for each slot (never goes down). Each owner's room
    ///         in one draw is its slot-start free seats divided by this.
    mapping(uint64 slot => uint32) public scheduled;
    /// @dev Seats each owner got in its latest slot: slot << 16 | seats.
    mapping(address owner => uint256) internal _slotSeats;
    /// @notice keccak256 of each verified beacon signature (0 = not verified).
    mapping(uint64 round => bytes32) public beacon;

    mapping(
        address votes => mapping(address market => mapping(uint8 round => DrawRec))
    ) internal _draws;
    /// @dev Members of a full draw, packed: owner | seats << 160.
    mapping(
        address votes => mapping(address market => mapping(uint8 round => uint256[]))
    ) internal _members;

    /// @param pk256 The drand public key (G2, 256 bytes, EIP-2537 encoding).
    /// @param sampleSig128 A real beacon of `sampleRound` (G1, 128 bytes). It must
    ///        verify, so a wrong key cannot be deployed by mistake.
    constructor(
        address registry_,
        bytes memory pk256,
        uint64 genesis,
        uint64 period,
        uint64 sampleRound,
        bytes memory sampleSig128
    ) {
        if (
            registry_.code.length == 0 || pk256.length != 256 || period == 0
                || period > DRAW_WINDOW - DRAW_DELAY || genesis == 0
                || genesis > block.timestamp
        ) revert BadConfig();
        uint256[8] memory w;
        for (uint256 i; i < 8; ++i) {
            uint256 x;
            assembly ("memory-safe") {
                x := mload(add(add(pk256, 0x20), mul(i, 0x20)))
            }
            w[i] = x;
        }
        (PK0, PK1, PK2, PK3, PK4, PK5, PK6, PK7) =
        (w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
        _registry = IPanelRegistry(registry_);
        deployer = msg.sender;
        GENESIS = genesis;
        PERIOD = period;
        LOCK = IPanelRegistry(registry_).LOCK();
        MIN_STAKE = IPanelRegistry(registry_).MIN_STAKE();
        SENIORITY = IPanelRegistry(registry_).SENIORITY();
        _tree.init();
        DrandBeacon.check(sampleRound, sampleSig128, pk256);
        _store(sampleRound, sampleSig128);
    }

    // ---------------------------------------------------------------- binding

    /// @notice The deployer binds the votes contracts one time. Each must use this
    ///         panel.
    function bindVotes(address[] calldata v) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (bound) revert AlreadyBound();
        if (v.length == 0) revert BadConfig();
        bound = true;
        for (uint256 i; i < v.length; ++i) {
            if (v[i].code.length == 0 || ISeerNetVotes(v[i]).panel() != address(this)) {
                revert BadConfig();
            }
            isVotes[v[i]] = true;
        }
        emit VotesBound(v);
    }

    // ---------------------------------------------------------------- registry

    /// @inheritdoc ISeerNetPanel
    function setStake(address owner, uint256 weight) external {
        if (msg.sender != address(_registry)) revert NotRegistry();
        _tree.set(owner, weight);
        emit StakeSet(owner, weight, _tree.total());
    }

    // ---------------------------------------------------------------- votes

    /// @inheritdoc ISeerNetPanel
    function schedule(uint64 slot) external {
        if (!isVotes[msg.sender]) revert NotVotes();
        ++pending[slot];
        ++scheduled[slot];
    }

    /// @notice Verifies and stores a drand beacon (anyone). A draw does it too.
    function verifyBeacon(uint64 round, bytes calldata sig) external returns (bytes32 b) {
        b = beacon[round];
        if (b == 0) {
            DrandBeacon.check(round, sig, _pk());
            b = _store(round, sig);
        }
    }

    /// @dev One draw request.
    struct Req {
        address market;
        uint8 round;
        uint8 k;
        uint8 minSeats;
        uint64 deadline;
        uint64 slot;
        uint64 br; // beacon round
        bytes32 seed;
    }

    /// @inheritdoc ISeerNetPanel
    function draw(
        address market,
        uint8 round,
        uint8 k,
        uint8 minSeats,
        uint64 deadline,
        uint64 slot,
        bytes calldata sig
    ) external returns (address[] memory members, uint8[] memory seats) {
        if (!isVotes[msg.sender]) revert NotVotes();
        Req memory q = Req(market, round, k, minSeats, deadline, slot, 0, 0);
        _begin(q, sig);
        return _finish(q);
    }

    /// @dev Draws, records and emits.
    function _finish(Req memory q)
        internal
        returns (address[] memory members, uint8[] memory seats)
    {
        uint8 filled;
        uint16 tries;
        (members, seats, filled, tries) = _pick(q);
        _draws[msg.sender][q.market][q.round] =
            DrawRec(q.slot, q.br, uint64(block.timestamp), q.k, filled, tries);
        if (filled < q.minSeats || filled == 0) {
            emit PanelShort(msg.sender, q.market, q.round, filled, q.k);
            return (new address[](0), new uint8[](0));
        }
        uint256[] storage list = _members[msg.sender][q.market][q.round];
        for (uint256 i; i < members.length; ++i) {
            list.push(uint256(uint160(members[i])) | uint256(seats[i]) << 160);
            uint256 ss = _slotSeats[members[i]];
            uint256 used = ss >> 16 == q.slot ? uint16(ss) : 0;
            _slotSeats[members[i]] = uint256(q.slot) << 16 | (used + seats[i]);
        }
        emit PanelDrawn(
            msg.sender, q.market, q.round, q.br, members, seats, filled, tries
        );
    }

    /// @dev Window and beacon checks; sets the beacon round and the seed.
    function _begin(Req memory q, bytes calldata sig) internal {
        uint64 slot = q.slot;
        uint64 br = beaconRoundOf(slot);
        if (
            slot % SLOT != 0 || block.timestamp < beaconTime(br)
                || block.timestamp >= uint256(slot) + DRAW_WINDOW
        ) revert DrawClosed();
        if (_draws[msg.sender][q.market][q.round].drawnAt != 0) revert AlreadyDrawn();
        bytes32 b = beacon[br];
        if (b == 0) {
            DrandBeacon.check(br, sig, _pk());
            b = _store(br, sig);
        }
        if (pending[slot] != 0) --pending[slot];
        q.br = br;
        q.seed = keccak256(abi.encode(b, block.chainid, msg.sender, q.market, q.round));
    }

    /// @dev Draw state: owners seen (room cached), and the ranges taken out.
    struct Pick {
        address[] seen;
        uint256[] room; // seats the owner may take in this draw
        uint8[] got;
        uint256 n;
        uint256[] exStart; // ranges out of this draw, sorted by start
        uint256[] exLen;
        uint256 ex;
        uint256 left; // tree total minus the ranges out
    }

    /// @dev The draw loop. Owner data is read once per owner and cached. An
    ///      owner that cannot take one more seat leaves the draw: its range of
    ///      the tree is skipped from then on.
    function _pick(Req memory q)
        internal
        view
        returns (
            address[] memory members,
            uint8[] memory seats,
            uint8 filled,
            uint16 tries
        )
    {
        uint256 max = 4 * uint256(q.k);
        Pick memory p;
        p.left = _tree.total();
        p.seen = new address[](max);
        p.room = new uint256[](max);
        p.got = new uint8[](max);
        p.exStart = new uint256[](max);
        p.exLen = new uint256[](max);
        uint32 ways = scheduled[q.slot];
        while (filled < q.k && tries < max && p.left != 0) {
            uint256 r = uint256(keccak256(abi.encode(q.seed, tries))) % p.left;
            ++tries;
            // Map r over the ranges that are out (in start order).
            for (uint256 j; j < p.ex; ++j) {
                if (r >= p.exStart[j]) r += p.exLen[j];
                else break;
            }
            address o = _tree.draw(r);
            uint256 i;
            while (i < p.n && p.seen[i] != o) ++i;
            if (i == p.n) {
                p.seen[i] = o;
                p.room[i] = _room(o, q, ways);
                ++p.n;
            }
            if (p.got[i] < p.room[i]) {
                ++p.got[i];
                ++filled;
            }
            if (p.got[i] >= p.room[i]) _out(p, o);
        }
        uint256 m;
        for (uint256 i; i < p.n; ++i) {
            if (p.got[i] != 0) ++m;
        }
        members = new address[](m);
        seats = new uint8[](m);
        m = 0;
        for (uint256 i; i < p.n; ++i) {
            if (p.got[i] != 0) {
                members[m] = p.seen[i];
                seats[m++] = p.got[i];
            }
        }
    }

    /// @dev Takes `o`'s range out of the draw (sorted insert).
    function _out(Pick memory p, address o) internal view {
        uint256 st = _tree.startOf(o);
        uint256 len = _tree.stakeOf(o);
        uint256 j = p.ex;
        while (j != 0 && p.exStart[j - 1] > st) {
            p.exStart[j] = p.exStart[j - 1];
            p.exLen[j] = p.exLen[j - 1];
            --j;
        }
        p.exStart[j] = st;
        p.exLen[j] = len;
        ++p.ex;
        p.left -= len;
    }

    /// @dev Seats an owner may take in this draw (0 = cannot sit): its free seats
    ///      at the slot start divided by the draws of the slot, and never more
    ///      than its free seats now.
    function _room(address o, Req memory q, uint32 ways) internal view returns (uint256) {
        (
            uint96 stake,
            uint96 locked,
            uint64 joinedAt,
            uint64 exitAt,
            uint64 coolUntil,,,,
        ) = _registry.agents(o);
        if (
            joinedAt == 0 || exitAt != 0 || stake < MIN_STAKE || coolUntil > q.slot
                || uint256(joinedAt) + SENIORITY > q.deadline || stake < locked
                || !ISeerNetVotes(msg.sender).canSit(q.market, o)
        ) return 0;
        uint256 now_ = (stake - locked) / LOCK;
        uint256 ss = _slotSeats[o];
        // Seats locked by earlier draws of this slot were free at the slot start.
        uint256 atStart = now_ + (ss >> 16 == q.slot ? uint16(ss) : 0);
        uint256 share = atStart / (ways == 0 ? 1 : ways);
        return share < now_ ? share : now_;
    }

    function _store(uint64 round, bytes memory sig) internal returns (bytes32 b) {
        b = keccak256(sig);
        beacon[round] = b;
        emit BeaconVerified(round, b);
    }

    function _pk() internal view returns (bytes memory) {
        return abi.encodePacked(PK0, PK1, PK2, PK3, PK4, PK5, PK6, PK7);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc ISeerNetPanel
    function registry() external view returns (address) {
        return address(_registry);
    }

    /// @notice The drand public key (256 bytes).
    function publicKey() external view returns (bytes memory) {
        return _pk();
    }

    /// @inheritdoc ISeerNetPanel
    function frozen() public view returns (bool) {
        uint64 s = uint64(block.timestamp / SLOT * SLOT);
        return pending[s] != 0 && block.timestamp < uint256(s) + DRAW_WINDOW;
    }

    /// @notice The sum of all draw weights.
    function total() external view returns (uint256) {
        return _tree.total();
    }

    /// @notice An owner's draw weight in the tree.
    function stakeOf(address owner) external view returns (uint256) {
        return _tree.stakeOf(owner);
    }

    /// @notice The beacon round of a slot: the first at or after slot + DRAW_DELAY.
    function beaconRoundOf(uint64 slot) public view returns (uint64) {
        return uint64((uint256(slot) + DRAW_DELAY - GENESIS + PERIOD - 1) / PERIOD + 1);
    }

    /// @notice The time drand publishes `round`.
    function beaconTime(uint64 round) public view returns (uint256) {
        return uint256(GENESIS) + uint256(round - 1) * PERIOD;
    }

    /// @notice One draw of a votes contract: members, seats and the record.
    function panelOf(address votes, address market, uint8 round)
        external
        view
        returns (address[] memory members, uint8[] memory seats, DrawRec memory d)
    {
        uint256[] storage list = _members[votes][market][round];
        members = new address[](list.length);
        seats = new uint8[](list.length);
        for (uint256 i; i < list.length; ++i) {
            members[i] = address(uint160(list[i]));
            seats[i] = uint8(list[i] >> 160);
        }
        d = _draws[votes][market][round];
    }

    /// @notice Seats of `owner` in one draw.
    function seatsOf(address votes, address market, uint8 round, address owner)
        external
        view
        returns (uint8)
    {
        uint256[] storage list = _members[votes][market][round];
        for (uint256 i; i < list.length; ++i) {
            if (address(uint160(list[i])) == owner) return uint8(list[i] >> 160);
        }
        return 0;
    }
}
