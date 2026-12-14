// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {ISeerNetVotes, INetAdjudicator} from "src/net/ISeerNetVotes.sol";
import {IERC3009} from "src/net/IERC3009.sol";
import {IPermit2} from "src/net/IPermit2.sol";

/**
 * @title SeerNetPayouts
 * @notice The money of the Seer agent network for one SeerNetVotes: bounties,
 *         challenge bonds, the registry locks of drawn seats, slashes, rewards and
 *         claims. It is the only slasher of the SeerAgentRegistry. It is a separate
 *         contract so that SeerNetVotes stays under 24,576 bytes.
 *
 *  Money of one market: `collected` (the bounty, slashed seats, a lost bond) and
 *  `paid`; `reward` and `rewardPaid` for the IMD committer and a right challenger
 *  (claimReward has the split; a challenger that revealed the answer it challenged
 *  gets no part of it; with no taker, the whole slash goes to `collected`). Every
 *  payout keeps paid <= collected, so each market is solvent alone. Payouts are
 *  pull claims; a failed transfer in one claim never blocks another.
 *
 *  Locks: a draw locks seats * LOCK of each member (held). Locks of later rounds
 *  add up. The first claim of an owner slashes what its vote loses and unlocks the
 *  rest. Claims call the registry, so they revert in a frozen window (retry after
 *  it).
 *
 *  Winner share, per seat: collected * seats / (lastFin - minusSeats), where
 *  lastFin is the seats whose latest reveal is the final outcome and minusSeats
 *  the seats of attested-majority owners that switched to it (not winners).
 */
contract SeerNetPayouts is ISeerNetPayouts, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint8 public constant PAY_APPROVE = 0;
    uint8 public constant PAY_3009 = 1;
    uint8 public constant PAY_PERMIT2 = 2;
    /// @notice After the market timeout, winners have this long before a reclaim
    ///         can take money they did not claim.
    uint64 public constant CLAIM_WINDOW = 30 days;
    /// @notice A right challenger's part of the reward when an IMD answer settled
    ///         the market, in basis points of 10,000. The IMD committer gets the
    ///         rest (and the rounding unit). A challenger that revealed the
    ///         challenged answer in its round (selfChallenge) gets no part, with
    ///         or without an IMD answer.
    uint16 public constant CHALLENGER_SHARE_BPS = 5000;
    /// @notice The challenge bond is a tenth of the bounty, from BOND_MIN_LOCKS
    ///         to BOND_MAX_LOCKS times LOCK.
    uint96 public constant BOND_MIN_LOCKS = 1;
    uint96 public constant BOND_MAX_LOCKS = 5;

    IPermit2 public constant PERMIT2 =
        IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    bytes32 public constant BOUNTY_AUTH_TAG = keccak256("SeerBounty");
    bytes32 public constant BOUNTY_WITNESS_TYPEHASH = keccak256(
        "SeerBounty(address market,bytes32 resolutionSpecHash,uint64 resolveAfter)"
    );
    string internal constant BOUNTY_WITNESS_TYPE = "SeerBounty witness)SeerBounty(address market,bytes32 resolutionSpecHash,uint64 resolveAfter)"
        "TokenPermissions(address token,uint256 amount)";

    // Results (the SeerNetVotes C_* codes).
    uint8 internal constant C_PAYOUT = 0;
    uint8 internal constant C_WIN = 1;
    uint8 internal constant C_WRONG = 2;
    uint8 internal constant C_MISSED = 3;
    uint8 internal constant C_REVERSED = 5;
    uint8 internal constant C_LEAKED = 6;

    /// Position flags.
    uint8 public constant P_SEATED = 1; // holds or held a lock on the market
    uint8 public constant P_CLAIMED = 2; // the first claim is done
    uint8 public constant P_WINNER = 4; // its latest reveal is the final outcome

    /// SeerNetVotes F_REVEALED: the latest commit is revealed.
    uint8 internal constant F_REVEALED = 4;

    /// @notice EIP-3009 fields in openNet's `pay` (how = PAY_3009).
    struct Auth3009 {
        uint256 validAfter;
        uint256 validBefore;
        bytes32 salt;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice The money of one market.
    struct Money {
        uint96 bounty; // what the creator paid in
        uint96 collected; // bounty plus slashed seats plus a lost bond
        uint96 paid; // paid out of `collected` (winners and reclaims)
        uint96 reward; // for the IMD committer and a right challenger (claimReward)
        uint96 rewardPaid; // all reward paid (both parts)
        uint96 bond; // 0 once it went to `collected` or back (claimBond)
        bool bondDone; // the bond is settled
        uint16 minusSeats; // seats in lastFin that are not winners
        uint96 challengerPaid; // the challenger's part of rewardPaid
        bool selfChallenge; // the challenger revealed the answer it challenged
    }

    /// @notice One owner on one market.
    struct Position {
        uint96 held; // locked in the registry for this market
        uint96 paid; // share paid to this owner
        uint8 flags; // P_*
        uint8 seats; // winner seats
    }

    ISeerAgentRegistry public immutable registry;
    IERC20 public immutable token;
    uint96 public immutable LOCK;
    address public immutable deployer;
    /// @notice The vote book (bound once by the deployer).
    ISeerNetVotes public votes;
    INetAdjudicator public adjudicator;

    mapping(address market => Money) internal _money;
    mapping(address market => mapping(address owner => Position)) internal _pos;

    constructor(ISeerAgentRegistry registry_) {
        registry = registry_;
        token = registry_.token();
        LOCK = registry_.LOCK();
        deployer = msg.sender;
    }

    modifier onlyVotes() {
        if (msg.sender != address(votes) || msg.sender == address(0)) {
            revert ISeerNet.NotVotes();
        }
        _;
    }

    /// @notice The deployer binds the vote book one time. It must use this contract.
    function bindVotes(address v) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(votes) != address(0)) revert AlreadyBound();
        if (v.code.length == 0 || ISeerNetVotes(v).payouts() != address(this)) {
            revert ISeerNet.BadConfig();
        }
        votes = ISeerNetVotes(v);
        adjudicator = ISeerNetVotes(v).adjudicator();
    }

    // ---------------------------------------------------------------- votes

    /// @inheritdoc ISeerNetPayouts
    function pullBounty(
        address market,
        address creator,
        address payer,
        BountyIn calldata b,
        bytes calldata pay
    ) external onlyVotes {
        uint96 bounty = b.bounty;
        Money storage mo = _money[market];
        mo.bounty = bounty;
        mo.collected = bounty;
        uint256 before = token.balanceOf(address(this));
        if (b.how == PAY_APPROVE) {
            if (payer != creator) revert ISeerNet.NotCreator();
            if (bounty != 0) token.safeTransferFrom(creator, address(this), bounty);
        } else if (b.how == PAY_3009) {
            Auth3009 memory a = abi.decode(pay, (Auth3009));
            _pull3009(
                creator,
                bounty,
                a,
                bountyNonce(market, b.specHash, b.resolveAfter, bounty, a.salt)
            );
        } else if (b.how == PAY_PERMIT2) {
            _pullPermit2(
                creator, bounty, pay, bountyWitness(market, b.specHash, b.resolveAfter)
            );
        } else {
            revert ISeerNet.BadPayment();
        }
        // The token must really move the bounty (no fee-on-transfer surprise).
        if (token.balanceOf(address(this)) - before != bounty) {
            revert ISeerNet.BadPayment();
        }
    }

    /// @dev EIP-3009 receiveWithAuthorization (to == this contract, so nobody can
    ///      front-run it into another action), with the nonce bound to the config.
    function _pull3009(address creator, uint96 bounty, Auth3009 memory a, bytes32 nonce)
        private
    {
        IERC3009(address(token))
            .receiveWithAuthorization(
                creator,
                address(this),
                bounty,
                a.validAfter,
                a.validBefore,
                nonce,
                a.v,
                a.r,
                a.s
            );
    }

    /// @dev Permit2 permitWitnessTransferFrom with the SeerBounty witness.
    function _pullPermit2(
        address creator,
        uint96 bounty,
        bytes calldata pay,
        bytes32 witness
    ) private {
        (uint256 nonce, uint256 dl, bytes memory sig) =
            abi.decode(pay, (uint256, uint256, bytes));
        PERMIT2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom(
                IPermit2.TokenPermissions(address(token), bounty), nonce, dl
            ),
            IPermit2.SignatureTransferDetails(address(this), bounty),
            creator,
            witness,
            BOUNTY_WITNESS_TYPE,
            sig
        );
    }

    /// @inheritdoc ISeerNetPayouts
    function pullBond(address market, address from)
        external
        onlyVotes
        returns (uint96 bond)
    {
        bond = bondOf(market);
        Money storage mo = _money[market];
        mo.bond = bond;
        mo.selfChallenge = _backedAnswer(market, from);
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), bond);
        if (token.balanceOf(address(this)) - before != bond) {
            revert ISeerNet.BadPayment();
        }
    }

    /// @dev The challenger `ch`, or the owner of `ch` if it is an operator, revealed
    ///      the challenged answer in the round that gave it. Read at the challenge:
    ///      that round's reveals are final then, and a later operator change has no
    ///      effect.
    function _backedAnswer(address market, address ch) internal view returns (bool) {
        try registry.resolve(ch) returns (address o) {
            ch = o;
        } catch {} // not an agent: it holds no seat
        ISeerNet.NetMarket memory n = votes.netMarket(market);
        ISeerNet.Vote memory v = votes.voteOf(market, ch);
        return v.flags & F_REVEALED != 0 && v.round == n.ansRound
            && v.outcome == n.netOutcome;
    }

    /// @inheritdoc ISeerNetPayouts
    function lockSeats(address market, address[] calldata owners, uint8[] calldata seats)
        external
        onlyVotes
    {
        for (uint256 i; i < owners.length; ++i) {
            uint96 amount = seats[i] * LOCK;
            Position storage p = _pos[market][owners[i]];
            p.held += amount;
            p.flags |= P_SEATED;
            registry.lock(owners[i], amount);
        }
    }

    /// @inheritdoc ISeerNetPayouts
    function leak(address market, address owner, address reporter, uint96 amount)
        external
        onlyVotes
        returns (uint96 reward)
    {
        _pos[market][owner].held -= amount;
        reward = amount / 2;
        _money[market].collected += amount - reward;
        registry.slash(owner, amount);
        registry.strike(owner);
        token.safeTransfer(reporter, reward);
    }

    /// @inheritdoc ISeerNetPayouts
    function strike(address owner) external onlyVotes {
        registry.strike(owner);
    }

    // ---------------------------------------------------------------- claims

    /// @notice Pull claim for one owner, once the market is final and no round is
    ///         open. Anyone may call it; money goes to the owner. The first claim
    ///         judges the owner's vote (SeerNetVotes._classify), per seat:
    ///          - missed reveal: its seats are slashed into this market's money,
    ///            plus a strike;
    ///          - the final outcome: a win in the track record, and a share of the
    ///            market's money for each seat;
    ///          - the attested answer that the final outcome reversed: its seats
    ///            are slashed (half to the reward, half to the market's money), a
    ///            lost vote and a strike. When nobody can take the reward (no
    ///            IMD answer and no right challenge that is not a
    ///            selfChallenge), all of the cut goes to the market's money;
    ///          - another valid outcome (an honest minority, C_WRONG): no pay, a
    ///            lost vote in the track record, no slash and NO strike. A strike
    ///            would push independent agents to copy the expected majority or
    ///            to skip; the seat lock and the 2/3 rule already make a lazy vote
    ///            cost the share it does not win;
    ///          - no-show, TOO_EARLY, an earlier round, or a timeout: unlock only.
    ///         Strikes stay for a missed reveal (an unrevealed or invalid vote), a
    ///         reversed attested majority, a leak and a no-show. It also applies
    ///         one strike for each no-show round not struck yet.
    ///         The rest of the lock is released. A winner may call again to take
    ///         its share of later money.
    function claim(address market, address owner)
        external
        nonReentrant
        returns (uint96 pay)
    {
        Money storage mo = _money[market];
        ISeerNetVotes.Book memory b = _sync(market, mo);
        Position storage p = _pos[market][owner];
        uint8 f = p.flags;
        ISeerNetVotes.Judgement memory j;
        uint96 cut;
        uint96 rel;
        if (f & (P_SEATED | P_CLAIMED) == P_SEATED) {
            j = votes.judge(market, owner, b.fin);
            cut = j.slashSeats * LOCK;
            if (cut > p.held) cut = p.held;
            rel = p.held - cut;
            p.held = 0;
            f |= P_CLAIMED;
            if (j.result == C_WIN) {
                f |= P_WINNER;
                p.seats = j.seats;
            } else if (j.result == C_MISSED) {
                mo.collected += cut;
            } else if (j.result == C_REVERSED || j.result == C_LEAKED) {
                // Half to the reward when someone can take it, else all of the
                // cut to the market's money (the winners, or the creator).
                uint96 half = _rewardTaken(market, mo, b) ? cut / 2 : 0;
                mo.reward += half;
                mo.collected += cut - half;
                // An attested-majority owner that switched to F is not a winner:
                // winners share among fewer seats (they may claim again).
                if (j.minus) mo.minusSeats += j.seats;
            }
            p.flags = f;
        } else {
            j.result = C_PAYOUT;
        }
        if (f & P_WINNER != 0) {
            uint256 w = b.lastFin - mo.minusSeats;
            uint256 share = uint256(mo.collected) * p.seats / w;
            uint256 owed = share > p.paid ? share - p.paid : 0;
            uint256 left = mo.collected - mo.paid;
            pay = uint96(owed < left ? owed : left);
            p.paid += pay;
            mo.paid += pay;
            j.seats = p.seats;
        }
        if (j.result == C_PAYOUT && pay == 0) revert ISeerNet.NothingToClaim();
        emit ISeerNet.Claimed(market, owner, pay, j.result, j.seats);

        if (j.result != C_PAYOUT) {
            if (cut != 0) registry.slash(owner, cut);
            uint8 r = j.result;
            if (r == C_WIN || r == C_WRONG || r == C_REVERSED) {
                registry.tally(owner, r == C_WIN);
            }
            uint256 strikes = j.strikes;
            // No strike for C_WRONG (an honest minority): see the NatSpec above.
            if (r == C_MISSED || r == C_REVERSED) ++strikes;
            // A leak of a later commit by a reversed attested majority.
            if (r == C_LEAKED && cut != 0) {
                registry.tally(owner, false);
                ++strikes;
            }
            for (uint256 i; i < strikes; ++i) {
                registry.strike(owner);
            }
            if (rel != 0) registry.unlock(owner, rel);
        }
        if (pay != 0) token.safeTransfer(owner, pay);
    }

    /// @notice Sends the market's money that is not paid out to the creator. Anyone
    ///         may call it, and it has no hook (ERC-8183 claimRefund style). Allowed
    ///         once the market is final with no winner seat, and in every case
    ///         after the timeout plus CLAIM_WINDOW (a fixed upper bound).
    function reclaimBounty(address market) external nonReentrant returns (uint96 amount) {
        Money storage mo = _money[market];
        ISeerNetVotes.Book memory b = votes.book(market);
        if (b.done) _settleBond(market, mo, b);
        if (block.timestamp < reclaimAt(market)) {
            if (!b.done || (b.fin != 0 && b.lastFin > mo.minusSeats)) {
                revert ISeerNet.NotFinal();
            }
        }
        amount = mo.collected - mo.paid;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        mo.paid = mo.collected;
        emit ISeerNet.BountyReclaimed(market, b.creator, amount);
        token.safeTransfer(b.creator, amount);
    }

    /// @notice Pays the reward (half of each reversed-majority slash). A challenge
    ///         is right when the final outcome differs from the answer it
    ///         challenged (as for the bond).
    ///          - IMD answer settled the market, right challenge: the challenger
    ///            gets CHALLENGER_SHARE_BPS (rounded down), the committer of that
    ///            IMD request the rest (the rounding unit too). When the
    ///            challenger (or the owner of its operator address) revealed the
    ///            challenged answer in its round (selfChallenge), the challenger
    ///            gets nothing and the committer gets all. So the challenger
    ///            wallet itself cannot take back half of its own slash. It does
    ///            not stop a majority owner that challenges from another wallet
    ///            (code cannot link two wallets). The bond rules do not change;
    ///          - IMD answer, no challenge or a wrong one: all to the committer;
    ///          - no IMD answer, right challenge that is not a selfChallenge: all
    ///            to the challenger;
    ///          - else NotRewarded. In that case the reward is 0: claim sends
    ///            the whole cut to the market's money (see _rewardTaken).
    ///         The committer's part needs its `requestId` (checked here). With
    ///         another requestId, only a right challenger's part is paid (else
    ///         NotRewarded). Anyone may call it; money goes to its owners. Each
    ///         part is cumulative (part of `reward` minus paid), so a call after
    ///         later claims pays the new reward, and the two parts always add up
    ///         to `reward` with no unit lost or paid twice.
    function claimReward(address market, bytes32 requestId)
        external
        nonReentrant
        returns (uint96 amount)
    {
        Money storage mo = _money[market];
        ISeerNetVotes.Book memory b = _sync(market, mo);
        address ch = b.challenger;
        // The same test as _settleBond (a timeout has no slash, so no reward).
        // A self-challenge gets no part, with or without an IMD answer.
        bool right = ch != address(0) && b.fin != b.netOutcome && !mo.selfChallenge;
        uint96 reward = mo.reward;
        uint96 chPart;
        address com;
        uint32 rank = adjudicator.answerRankOf(market);
        if (rank != 0) {
            if (
                adjudicator.commitRank(market, requestId) == rank
                    && adjudicator.spent(market, requestId)
            ) com = adjudicator.committerOf(market, requestId);
            if (right) {
                chPart = uint96(uint256(reward) * CHALLENGER_SHARE_BPS / 10_000);
            }
        } else if (right) {
            chPart = reward;
        }
        if (com == address(0) && !right) revert ISeerNet.NotRewarded();
        uint96 chPaid = mo.challengerPaid;
        uint96 toCh = right ? chPart - chPaid : 0;
        // The committer's part (reward - chPart) minus what it was paid.
        uint96 toCom = com != address(0) ? reward - chPart - (mo.rewardPaid - chPaid) : 0;
        amount = toCh + toCom;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        mo.challengerPaid = chPaid + toCh;
        mo.rewardPaid += amount;
        if (toCom != 0) {
            emit ISeerNet.RewardClaimed(market, com, toCom);
            token.safeTransfer(com, toCom);
        }
        if (toCh != 0) {
            emit ISeerNet.RewardClaimed(market, ch, toCh);
            token.safeTransfer(ch, toCh);
        }
    }

    /// @notice Pays the bond back to the challenger when the final outcome differs
    ///         from the challenged answer, or on a timeout. Anyone may call it.
    function claimBond(address market) external nonReentrant returns (uint96 amount) {
        Money storage mo = _money[market];
        ISeerNetVotes.Book memory b = _sync(market, mo);
        amount = mo.bond;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        mo.bond = 0;
        emit ISeerNet.RewardClaimed(market, b.challenger, amount);
        token.safeTransfer(b.challenger, amount);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Someone can take the reward of a final market: an IMD answer settled
    ///      it (its committer), or a right challenge that is not a selfChallenge.
    ///      The same rules as claimReward. After the settle, answerRankOf does not
    ///      change, so each claim of the market gives the same result.
    function _rewardTaken(address market, Money storage mo, ISeerNetVotes.Book memory b)
        internal
        view
        returns (bool)
    {
        if (adjudicator.answerRankOf(market) != 0) return true;
        return b.challenger != address(0) && b.fin != b.netOutcome && !mo.selfChallenge;
    }

    /// @dev Checks the market is final; the first time, it settles the bond.
    function _sync(address market, Money storage mo)
        internal
        returns (ISeerNetVotes.Book memory b)
    {
        b = votes.book(market);
        if (!b.done) revert ISeerNet.NotFinal();
        _settleBond(market, mo, b);
    }

    /// @dev The bond stays in `bond` for the challenger (claimBond) when F differs
    ///      from the challenged answer, else it goes into `collected`.
    function _settleBond(address market, Money storage mo, ISeerNetVotes.Book memory b)
        internal
    {
        if (mo.bond != 0 && !mo.bondDone) {
            mo.bondDone = true;
            bool right = b.fin != b.netOutcome;
            if (!right) {
                mo.collected += mo.bond;
                mo.bond = 0;
            }
            emit ISeerNet.BondSettled(market, b.challenger, right);
        }
    }

    // ---------------------------------------------------------------- views

    /// @notice The bond to challenge a market's network answer: a tenth of the
    ///         bounty, at least LOCK (BOND_MIN_LOCKS) and at most 5 * LOCK
    ///         (BOND_MAX_LOCKS). A challenge forces a 15-seat re-vote, so it costs
    ///         at least one seat lock.
    function bondOf(address market) public view returns (uint96 b) {
        uint256 x = _money[market].bounty / 10;
        uint256 lo = uint256(BOND_MIN_LOCKS) * LOCK;
        uint256 hi = uint256(BOND_MAX_LOCKS) * LOCK;
        if (x < lo) x = lo;
        if (x > hi) x = hi;
        // LOCK <= MIN_STAKE, so 5 * LOCK fits a uint96 for any real token amount.
        b = uint96(x);
    }

    /// @notice The EIP-3009 nonce the creator signs for openNet with how = 1. It
    ///         binds the authorization to this contract, the chain, the market,
    ///         the spec, resolveAfter (as sent), the amount and a salt.
    function bountyNonce(
        address market,
        bytes32 specHash,
        uint64 resolveAfter,
        uint96 amount,
        bytes32 salt
    ) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                BOUNTY_AUTH_TAG,
                address(this),
                block.chainid,
                market,
                specHash,
                resolveAfter,
                amount,
                salt
            )
        );
    }

    /// @notice The Permit2 witness hash the creator signs for openNet with how = 2.
    ///         The amount is in the permit itself.
    function bountyWitness(address market, bytes32 specHash, uint64 resolveAfter)
        public
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encode(BOUNTY_WITNESS_TYPEHASH, market, specHash, resolveAfter)
        );
    }

    /// @notice Time after which reclaimBounty works in every case.
    function reclaimAt(address market) public view returns (uint256) {
        return uint256(adjudicator.getMarketState(market).deadline)
            + ITruthMarket(market).invalidationBuffer() + CLAIM_WINDOW;
    }

    function moneyOf(address market) external view returns (Money memory) {
        return _money[market];
    }

    function positionOf(address market, address owner)
        external
        view
        returns (Position memory)
    {
        return _pos[market][owner];
    }
}
