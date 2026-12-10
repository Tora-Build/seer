// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {IERC3009} from "src/net/IERC3009.sol";
import {IPermit2} from "src/net/IPermit2.sol";

/// @notice The parts of SeerNetAdjudicator that SeerNetVotes uses.
interface INetAdjudicator {
    function getMarketState(address market)
        external
        view
        returns (IAdjudicator.MarketState memory);
    function netLimit(address market) external view returns (uint256);
    function attestNet(address market, uint8 outcome, bytes32 digest) external;
    function netAnswerOf(address market)
        external
        view
        returns (uint8 state, uint8 outcome, bool overturned);
    function canSettle(address market) external view returns (bool);
    function isFinalized(address market) external view returns (bool);
    function resultFor(address market) external view returns (bytes32);
}

/**
 * @title SeerNetVotes
 * @notice The vote book of the Seer agent network for one SeerNetAdjudicator. The
 *         adjudicator creates it in its constructor, and it is a slasher of the
 *         shared SeerAgentRegistry. Agents send all their calls here. It is a
 *         separate contract so that both contracts stay under 24,576 bytes.
 *
 *  Round r of a market:
 *   - commit phase  [roundStart, roundStart + COMMIT_PHASE)
 *   - reveal phase  [roundStart + COMMIT_PHASE, roundStart + ROUND)
 *   - then anyone may call finalize.
 *  Round 0 starts at the market deadline. A TOO_EARLY supermajority opens the next
 *  round at the finalize time, at most MAX_ROUND times. After that, a TOO_EARLY
 *  supermajority gives INVALID.
 *
 *  Time rule: in a round that starts before resolveAfter, a vote may be YES, NO
 *  or TOO_EARLY. In a round that starts at or after resolveAfter, YES, NO or
 *  INVALID.
 *
 *  Money of one market: `collected` (the bounty plus the slashed locks of this
 *  market) and `paid`. Every payout keeps paid <= collected, so each market is
 *  solvent alone. Payouts are pull claims.
 *
 *  No ERC-8004 call is on any path here.
 */
contract SeerNetVotes is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- constants

    uint64 public constant COMMIT_PHASE = 12 hours;
    uint64 public constant REVEAL_PHASE = 6 hours;
    uint64 public constant ROUND = COMMIT_PHASE + REVEAL_PHASE;
    /// @notice Rounds are 0..MAX_ROUND, so at most MAX_ROUND TOO_EARLY reopens.
    uint8 public constant MAX_ROUND = 2;
    /// @notice Smallest number of reveals for a network answer.
    uint16 public constant QUORUM = 3;
    uint256 public constant MAX_QUESTION = 8139;
    uint8 public constant MAX_CLARIFICATIONS = 8;
    /// @notice resolveAfter is at most this long after the deadline.
    uint64 public constant MAX_RESOLVE_DELAY = 3 days;
    /// @notice After the market timeout, winners have this long before a reclaim
    ///         can take money they did not claim.
    uint64 public constant CLAIM_WINDOW = 30 days;

    uint8 internal constant V4_ACTIVE = 1;
    uint8 internal constant V4_SETTLED = 4;

    uint8 public constant F_LOCKED = 1; // holds a registry lock for this market
    uint8 public constant F_COMMITTED = 2;
    uint8 public constant F_REVEALED = 4;
    uint8 public constant F_SLASHED = 8; // proven leak: barred from this market
    uint8 public constant F_WINNER = 16; // revealed the final outcome

    uint8 public constant PAY_APPROVE = 0;
    uint8 public constant PAY_3009 = 1;
    uint8 public constant PAY_PERMIT2 = 2;

    /// Claimed(result)
    uint8 internal constant C_PAYOUT = 0; // a later share only
    uint8 internal constant C_WIN = 1;
    uint8 internal constant C_WRONG = 2;
    uint8 internal constant C_MISSED = 3;
    uint8 internal constant C_NEUTRAL = 4;

    IPermit2 public constant PERMIT2 = IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3);
    bytes32 public constant BOUNTY_AUTH_TAG = keccak256("SeerBounty");
    bytes32 public constant BOUNTY_WITNESS_TYPEHASH = keccak256(
        "SeerBounty(address market,bytes32 resolutionSpecHash,uint64 resolveAfter)"
    );
    string internal constant BOUNTY_WITNESS_TYPE = "SeerBounty witness)SeerBounty(address market,bytes32 resolutionSpecHash,uint64 resolveAfter)"
        "TokenPermissions(address token,uint256 amount)";

    // ---------------------------------------------------------------- types

    /// @notice EIP-3009 fields in openNet's `pay` (how = PAY_3009).
    struct Auth3009 {
        uint256 validAfter;
        uint256 validBefore;
        bytes32 salt;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    // ---------------------------------------------------------------- settings

    /// @notice The adjudicator that created this contract.
    INetAdjudicator public immutable adjudicator;
    /// @notice The shared stake registry. This contract is one of its slashers.
    ISeerAgentRegistry public immutable registry;
    /// @notice The registry's stake token. Bounties use it too.
    IERC20 public immutable token;
    /// @notice Stake locked for each vote (registry LOCK).
    uint96 public immutable LOCK;

    // ---------------------------------------------------------------- state

    mapping(address market => ISeerNet.NetMarket) internal _markets;
    mapping(address market => mapping(address owner => ISeerNet.Vote)) internal _votes;
    /// @dev Owners that took a lock on a market, in order.
    mapping(address market => address[]) internal _voters;

    constructor(ISeerAgentRegistry registry_) {
        adjudicator = INetAdjudicator(msg.sender);
        registry = registry_;
        token = registry_.token();
        LOCK = registry_.LOCK();
    }

    // ---------------------------------------------------------------- open

    /// @notice The creator opens the network path of a market before its deadline
    ///         and pays the bounty in (0 is allowed):
    ///          - how 0 (approve): the creator sends; approve this contract first.
    ///          - how 1 (EIP-3009): pay = abi.encode(Auth3009). Anyone sends.
    ///          - how 2 (Permit2): pay = abi.encode(nonce, deadline, signature).
    ///            Witness SeerBounty(market, resolutionSpecHash, resolveAfter).
    ///            Anyone sends.
    function openNet(
        address market,
        ISeerNet.NetConfig calldata cfg,
        uint8 how,
        bytes calldata pay
    ) external nonReentrant {
        IAdjudicator.MarketState memory st = adjudicator.getMarketState(market);
        ISeerNet.NetMarket storage n = _markets[market];
        if (st.phase != V4_ACTIVE || n.state != 0) revert ISeerNet.NotOpenable();
        if (block.timestamp >= st.deadline) revert ISeerNet.WrongPhase();
        ITruthMarket t = ITruthMarket(market);
        bytes32 qh = keccak256(cfg.question);
        if (cfg.question.length > MAX_QUESTION || qh != t.questionHash()) {
            revert ISeerNet.BadQuestion();
        }
        uint64 ra = cfg.resolveAfter == 0 ? st.deadline : cfg.resolveAfter;
        if (
            ra < st.deadline || ra > st.deadline + MAX_RESOLVE_DELAY
                || uint256(st.deadline) + ROUND >= adjudicator.netLimit(market)
        ) revert ISeerNet.BadTimes();
        address creator = t.creator();

        n.creator = creator;
        n.state = uint8(ISeerNet.NetState.VOTING);
        n.roundStart = st.deadline;
        n.resolveAfter = ra;
        n.bounty = cfg.bounty;
        n.collected = cfg.bounty;
        n.questionHash = qh;
        n.resolutionSpecHash = cfg.resolutionSpecHash;
        emit ISeerNet.NetOpened(
            market, qh, cfg.resolutionSpecHash, ra, cfg.bounty, cfg.question
        );

        uint256 before = token.balanceOf(address(this));
        if (how == PAY_APPROVE) {
            if (msg.sender != creator) revert ISeerNet.NotCreator();
            if (cfg.bounty != 0) token.safeTransferFrom(creator, address(this), cfg.bounty);
        } else if (how == PAY_3009) {
            _pull3009(market, creator, cfg, pay);
        } else if (how == PAY_PERMIT2) {
            _pullPermit2(market, creator, cfg, pay);
        } else {
            revert ISeerNet.BadPayment();
        }
        // The token must really move the bounty (no fee-on-transfer surprise).
        if (token.balanceOf(address(this)) - before != cfg.bounty) {
            revert ISeerNet.BadPayment();
        }
    }

    /// @dev EIP-3009 receiveWithAuthorization (to == this contract, so nobody can
    ///      front-run it into another action), with the nonce bound to the config.
    function _pull3009(
        address market,
        address creator,
        ISeerNet.NetConfig calldata cfg,
        bytes calldata pay
    ) private {
        Auth3009 memory a = abi.decode(pay, (Auth3009));
        IERC3009(address(token))
            .receiveWithAuthorization(
                creator,
                address(this),
                cfg.bounty,
                a.validAfter,
                a.validBefore,
                bountyNonce(
                    market, cfg.resolutionSpecHash, cfg.resolveAfter, cfg.bounty, a.salt
                ),
                a.v,
                a.r,
                a.s
            );
    }

    /// @dev Permit2 permitWitnessTransferFrom with the SeerBounty witness.
    function _pullPermit2(
        address market,
        address creator,
        ISeerNet.NetConfig calldata cfg,
        bytes calldata pay
    ) private {
        (uint256 nonce, uint256 dl, bytes memory sig) =
            abi.decode(pay, (uint256, uint256, bytes));
        PERMIT2.permitWitnessTransferFrom(
            IPermit2.PermitTransferFrom(
                IPermit2.TokenPermissions(address(token), cfg.bounty), nonce, dl
            ),
            IPermit2.SignatureTransferDetails(address(this), cfg.bounty),
            creator,
            bountyWitness(market, cfg.resolutionSpecHash, cfg.resolveAfter),
            BOUNTY_WITNESS_TYPE,
            sig
        );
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
        return keccak256(abi.encode(BOUNTY_WITNESS_TYPEHASH, market, specHash, resolveAfter));
    }

    /// @notice The creator adds a clarification before the deadline (so before the
    ///         first commit). Each one changes clarificationsRoot, which every
    ///         commit hash includes. At most MAX_CLARIFICATIONS.
    function postClarification(address market, bytes32 textHash, string calldata uri)
        external
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (msg.sender != n.creator) revert ISeerNet.NotCreator();
        // Round 0 starts at the deadline and no round has started yet.
        if (
            n.round != 0 || block.timestamp >= n.roundStart
                || n.clarifications >= MAX_CLARIFICATIONS
        ) revert ISeerNet.ClarificationsClosed();
        uint8 i = n.clarifications++;
        n.clarificationsRoot = keccak256(abi.encode(n.clarificationsRoot, i, textHash));
        emit ISeerNet.ClarificationPosted(market, i, textHash, uri, uint64(block.timestamp));
    }

    // ---------------------------------------------------------------- votes

    /// @notice Commit a vote in the commit phase. h = commitHashOf(owner, market,
    ///         outcome, evidenceHash, salt). The caller is the owner or its
    ///         operator. The first commit on a market checks eligible() and then
    ///         locks LOCK in the registry. A vote in a later round uses that lock.
    function commitVote(address market, bytes32 h) external {
        ISeerNet.NetMarket storage n = _markets[market];
        IAdjudicator.MarketState memory st = adjudicator.getMarketState(market);
        if (n.state != uint8(ISeerNet.NetState.VOTING) || st.phase != V4_ACTIVE) {
            revert ISeerNet.WrongPhase();
        }
        if (block.timestamp < n.roundStart || block.timestamp >= n.roundStart + COMMIT_PHASE)
        {
            revert ISeerNet.WrongPhase();
        }
        if (h == bytes32(0)) revert ISeerNet.NoCommit();
        address owner = registry.resolve(msg.sender);
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 f = v.flags;
        if (f & F_SLASHED != 0) revert ISeerNet.Barred();
        if (f & F_COMMITTED != 0) {
            if (v.round == n.round) revert ISeerNet.AlreadyCommitted();
            if (f & F_REVEALED == 0) revert ISeerNet.MissedReveal();
        }
        if (f & F_LOCKED == 0) {
            if (!registry.eligible(owner, st.deadline)) revert ISeerNet.NotEligible();
            registry.lock(owner);
            _voters[market].push(owner);
            f |= F_LOCKED;
        }
        v.commitHash = h;
        v.round = n.round;
        v.outcome = 0;
        v.flags = (f | F_COMMITTED) & ~F_REVEALED;
        emit ISeerNet.VoteCommitted(market, owner, n.round, h);
    }

    /// @notice Reveal in the reveal phase of the commit's round. The owner or its
    ///         operator may reveal. Outcome: 1 YES, 2 NO, 3 INVALID, 4 TOO_EARLY.
    function revealVote(
        address market,
        uint8 outcome,
        bytes32 evidenceHash,
        bytes32 salt,
        string calldata evidenceURI
    ) external {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        address owner = registry.resolve(msg.sender);
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 f = v.flags;
        if (f & F_COMMITTED == 0 || f & F_REVEALED != 0 || v.round != n.round) {
            revert ISeerNet.NoCommit();
        }
        uint256 rs = uint256(n.roundStart) + COMMIT_PHASE;
        if (block.timestamp < rs || block.timestamp >= rs + REVEAL_PHASE) {
            revert ISeerNet.WrongPhase();
        }
        if (!allowed(outcome, n.roundStart, n.resolveAfter)) {
            revert ISeerNet.OutcomeNotAllowed();
        }
        if (_hash(owner, market, n, outcome, evidenceHash, salt) != v.commitHash) {
            revert ISeerNet.BadReveal();
        }
        v.flags = f | F_REVEALED;
        v.outcome = outcome;
        ++n.tally[outcome];
        ++n.revealed;
        emit ISeerNet.VoteRevealed(market, owner, n.round, outcome);
        emit ISeerNet.EvidenceSubmitted(market, owner, evidenceHash, evidenceURI);
    }

    /// @notice Anyone who knows a vote's secret in its commit phase proves a leak.
    ///         The leaker loses its lock, gets a strike and is barred from this
    ///         market. The reporter gets half; the other half goes to this market's
    ///         money (winners, or the creator if none).
    function reportLeak(
        address market,
        address owner,
        uint8 outcome,
        bytes32 evidenceHash,
        bytes32 salt
    ) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 f = v.flags;
        if (f & F_COMMITTED == 0 || f & F_REVEALED != 0 || v.round != n.round) {
            revert ISeerNet.NoCommit();
        }
        if (block.timestamp >= uint256(n.roundStart) + COMMIT_PHASE) {
            revert ISeerNet.WrongPhase();
        }
        if (_hash(owner, market, n, outcome, evidenceHash, salt) != v.commitHash) {
            revert ISeerNet.BadReveal();
        }
        v.flags = (f | F_SLASHED) & ~(F_LOCKED | F_COMMITTED);
        uint96 reward = LOCK / 2;
        n.collected += LOCK - reward;
        emit ISeerNet.LeakReported(market, owner, msg.sender, reward);
        registry.slash(owner, LOCK);
        registry.strike(owner);
        token.safeTransfer(msg.sender, reward);
    }

    /// @notice Anyone, after the reveal phase. QUORUM reveals and a 2/3
    ///         supermajority (3 * votes >= 2 * revealed) give a network answer,
    ///         which the adjudicator attests with its NET_VETO window. A TOO_EARLY
    ///         supermajority reopens a round (INVALID after the last round). Else
    ///         no agreement, and the V4 IMD path goes on.
    function finalize(address market) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state != uint8(ISeerNet.NetState.VOTING)) revert ISeerNet.WrongPhase();
        if (block.timestamp < uint256(n.roundStart) + ROUND) revert ISeerNet.WrongPhase();
        // An IMD answer came first: it stands, and no network answer is given.
        if (adjudicator.getMarketState(market).phase != V4_ACTIVE) {
            revert ISeerNet.ImdFirst();
        }
        uint256 limit = adjudicator.netLimit(market);

        uint16 r = n.revealed;
        uint8 top;
        uint16 topVotes;
        for (uint8 o = 1; o <= uint8(ISeerNet.Outcome.TOO_EARLY); ++o) {
            if (n.tally[o] > topVotes) {
                topVotes = n.tally[o];
                top = o;
            }
        }
        if (r >= QUORUM && uint256(topVotes) * 3 >= uint256(r) * 2) {
            if (top == uint8(ISeerNet.Outcome.TOO_EARLY)) {
                if (n.round < MAX_ROUND && block.timestamp + ROUND < limit) {
                    ++n.round;
                    n.roundStart = uint64(block.timestamp);
                    n.revealed = 0;
                    delete n.tally;
                    emit ISeerNet.NetReopened(market, n.round, uint64(block.timestamp));
                    return;
                }
                top = uint8(ISeerNet.Outcome.INVALID);
            }
            // The answer's veto window must end before the timeout margin.
            if (block.timestamp < limit) {
                n.state = uint8(ISeerNet.NetState.ATTESTED);
                n.netOutcome = top;
                emit ISeerNet.NetAnswered(market, n.round, top, topVotes, r);
                adjudicator.attestNet(
                    market,
                    toMarket(top),
                    keccak256(abi.encode("seer-net", market, n.round, n.tally))
                );
                return;
            }
        }
        n.state = uint8(ISeerNet.NetState.NO_AGREEMENT);
        emit ISeerNet.NetNoAgreement(market, n.round, r);
    }

    // ---------------------------------------------------------------- money

    /// @notice Pull claim for one agent, once the market is final and the last
    ///         round's reveal phase is over. Anyone may call it; money goes to the
    ///         owner. The first claim releases the lock:
    ///          - committed, not revealed: the lock is slashed into this market's
    ///            money, plus a strike;
    ///          - revealed the final outcome (adjudicated, last round): unlock, a
    ///            win in the track record, and a share of the market's money;
    ///          - revealed another outcome: unlock, no pay, a strike (an honest
    ///            minority is not slashed);
    ///          - TOO_EARLY, an earlier round, or a timeout: unlock only.
    ///         A winner may call again to take its share of later slashes.
    function claim(address market, address owner)
        external
        nonReentrant
        returns (uint96 pay)
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (!ITruthMarket(market).isSettled() || !revealOver(n)) {
            revert ISeerNet.NotFinal();
        }
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 f = v.flags;
        uint8 fin = _final(market);
        uint8 result = C_PAYOUT;
        if (f & F_LOCKED != 0) {
            f &= ~F_LOCKED;
            if (f & F_REVEALED == 0) {
                result = C_MISSED;
                n.collected += LOCK;
            } else if (
                v.round == n.round && fin != 0
                    && v.outcome != uint8(ISeerNet.Outcome.TOO_EARLY)
            ) {
                if (v.outcome == fin) {
                    result = C_WIN;
                    f |= F_WINNER;
                } else {
                    result = C_WRONG;
                }
            } else {
                result = C_NEUTRAL;
            }
            v.flags = f;
        }
        if (f & F_WINNER != 0) {
            uint256 share = uint256(n.collected) / n.tally[fin];
            uint256 owed = share > v.paid ? share - v.paid : 0;
            uint256 left = n.collected - n.paid;
            pay = uint96(owed < left ? owed : left);
            v.paid += pay;
            n.paid += pay;
        }
        if (result == C_PAYOUT && pay == 0) revert ISeerNet.NothingToClaim();
        emit ISeerNet.Claimed(market, owner, pay, result);

        if (result == C_MISSED) {
            registry.slash(owner, LOCK);
            registry.strike(owner);
        } else if (result != C_PAYOUT) {
            if (result == C_WIN || result == C_WRONG) registry.tally(owner, result == C_WIN);
            if (result == C_WRONG) registry.strike(owner);
            registry.unlock(owner, LOCK);
        }
        if (pay != 0) token.safeTransfer(owner, pay);
    }

    /// @notice Sends the market's money that is not paid out to the creator. Anyone
    ///         may call it, and it has no hook (ERC-8183 claimRefund style). Allowed
    ///         once the market is final with no winner, and in every case after the
    ///         timeout plus CLAIM_WINDOW (a fixed upper bound).
    function reclaimBounty(address market) external nonReentrant returns (uint96 amount) {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (block.timestamp < reclaimAt(market)) {
            uint8 fin = _final(market);
            bool noWinner = ITruthMarket(market).isSettled() && revealOver(n)
                && (fin == 0 || n.tally[fin] == 0);
            if (!noWinner) revert ISeerNet.NotFinal();
        }
        amount = n.collected - n.paid;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        n.paid = n.collected;
        emit ISeerNet.BountyReclaimed(market, n.creator, amount);
        token.safeTransfer(n.creator, amount);
    }

    // ---------------------------------------------------------------- helpers

    function _hash(
        address owner,
        address market,
        ISeerNet.NetMarket storage n,
        uint8 outcome,
        bytes32 evidenceHash,
        bytes32 salt
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                owner,
                address(this),
                block.chainid,
                market,
                n.questionHash,
                n.clarificationsRoot,
                outcome,
                evidenceHash,
                salt
            )
        );
    }

    /// @notice The final Outcome if the adjudicator settled the market, else 0
    ///         (not final, or a timeout: no winner).
    function _final(address market) internal view returns (uint8) {
        IAdjudicator.MarketState memory st = adjudicator.getMarketState(market);
        return st.phase == V4_SETTLED ? toNet(st.outcome) : 0;
    }

    /// @notice The reveal phase of the current round is over (or no round runs).
    function revealOver(ISeerNet.NetMarket storage n) internal view returns (bool) {
        return n.state != uint8(ISeerNet.NetState.VOTING)
            || block.timestamp >= uint256(n.roundStart) + ROUND;
    }

    /// @notice Time rule: before resolveAfter, YES, NO or TOO_EARLY; from
    ///         resolveAfter on, YES, NO or INVALID. The round start decides.
    function allowed(uint8 outcome, uint64 roundStart, uint64 resolveAfter)
        public
        pure
        returns (bool)
    {
        if (outcome == 0 || outcome > uint8(ISeerNet.Outcome.TOO_EARLY)) return false;
        if (roundStart < resolveAfter) return outcome != uint8(ISeerNet.Outcome.INVALID);
        return outcome != uint8(ISeerNet.Outcome.TOO_EARLY);
    }

    /// @notice Outcome to market outcome: YES 1, NO 0, INVALID 2.
    function toMarket(uint8 o) public pure returns (uint8) {
        if (o == uint8(ISeerNet.Outcome.YES)) return 1;
        if (o == uint8(ISeerNet.Outcome.NO)) return 0;
        return 2;
    }

    /// @notice Market outcome to Outcome: 1 YES, 0 NO, 2 INVALID.
    function toNet(uint8 m) public pure returns (uint8) {
        if (m == 1) return uint8(ISeerNet.Outcome.YES);
        if (m == 0) return uint8(ISeerNet.Outcome.NO);
        return uint8(ISeerNet.Outcome.INVALID);
    }

    // ---------------------------------------------------------------- reads (net-3)

    /// @notice Network data of a market (tally is for the current round).
    function netMarket(address market) external view returns (ISeerNet.NetMarket memory) {
        return _markets[market];
    }

    function voteOf(address market, address owner)
        external
        view
        returns (ISeerNet.Vote memory)
    {
        return _votes[market][owner];
    }

    /// @notice Owners that took a lock on a market, in order.
    function votersOf(address market) external view returns (address[] memory) {
        return _voters[market];
    }

    /// @notice The NetState, with the adjudicator's view of the network answer
    ///         (REPLACED or VETOED once it left the market).
    function netState(address market) public view returns (uint8 s) {
        s = _markets[market].state;
        if (s == uint8(ISeerNet.NetState.ATTESTED)) {
            (uint8 a,,) = adjudicator.netAnswerOf(market);
            if (a == 2) s = uint8(ISeerNet.NetState.REPLACED);
            else if (a == 3) s = uint8(ISeerNet.NetState.VETOED);
        }
    }

    /// @notice Time after which reclaimBounty works in every case.
    function reclaimAt(address market) public view returns (uint256) {
        return uint256(adjudicator.getMarketState(market).deadline)
            + ITruthMarket(market).invalidationBuffer() + CLAIM_WINDOW;
    }

    /// @notice The commit hash an agent must send to commitVote.
    function commitHashOf(
        address owner,
        address market,
        uint8 outcome,
        bytes32 evidenceHash,
        bytes32 salt
    ) external view returns (bytes32) {
        return _hash(owner, market, _markets[market], outcome, evidenceHash, salt);
    }

    /// @notice UMA adapter style: the market can be settled now.
    function ready(address market) external view returns (bool) {
        return adjudicator.canSettle(market);
    }

    /// @notice The result is final (it never changes after).
    function isFinalized(address market) external view returns (bool) {
        return adjudicator.isFinalized(market);
    }

    /// @notice Reality.eth style result (YES 0x..01, NO 0x..00, INVALID 0xff..ff).
    ///         Reverts until final. A TOO_EARLY reopen keeps the same market, so
    ///         this is also the result of the last round.
    function resultFor(address market) public view returns (bytes32) {
        return adjudicator.resultFor(market);
    }

    /// @notice CTF payout vector [YES, NO]: YES [1,0], NO [0,1], INVALID [1,1].
    ///         Reverts until final.
    function getExpectedPayouts(address market) external view returns (uint256[] memory p) {
        bytes32 r = resultFor(market);
        p = new uint256[](2);
        p[0] = r == bytes32(0) ? 0 : 1;
        p[1] = r == bytes32(uint256(1)) ? 0 : 1;
    }

    /// @notice The question data of a market's network path.
    function getQuestion(address market)
        external
        view
        returns (
            bytes32 questionHash,
            bytes32 resolutionSpecHash,
            bytes32 clarificationsRoot,
            uint64 resolveAfter,
            address creator,
            uint96 bounty
        )
    {
        ISeerNet.NetMarket storage n = _markets[market];
        return (
            n.questionHash,
            n.resolutionSpecHash,
            n.clarificationsRoot,
            n.resolveAfter,
            n.creator,
            n.bounty
        );
    }

    /// @notice Agents that revealed the final outcome in the last round. 0 if the
    ///         adjudicator did not settle the market (not final, or a timeout).
    function agreeing(address market) public view returns (uint256) {
        uint8 fin = _final(market);
        return fin == 0 ? 0 : _markets[market].tally[fin];
    }

    /// @notice Reality.eth getFinalAnswerIfMatches shape. Reverts unless final, the
    ///         question matches, and at least minQuorum agents (with at least
    ///         minStakeLocked locked in all) revealed the final outcome.
    function getFinalAnswerIfMatches(
        address market,
        bytes32 questionHash,
        uint256 minQuorum,
        uint256 minStakeLocked
    ) external view returns (bytes32 result) {
        result = resultFor(market);
        if (ITruthMarket(market).questionHash() != questionHash) {
            revert ISeerNet.QuestionMismatch();
        }
        uint256 agree = agreeing(market);
        if (agree < minQuorum || agree * LOCK < minStakeLocked) {
            revert ISeerNet.TooFewVotes();
        }
    }

    /// @notice ERC-8033 style summary (the shape only; no claim of compliance).
    function getResolution(address market)
        external
        view
        returns (
            bool finalized,
            bytes32 result,
            uint8 state,
            uint8 round,
            uint8 netOutcome,
            uint16 revealed,
            uint16[5] memory tally
        )
    {
        finalized = adjudicator.isFinalized(market);
        if (finalized) result = adjudicator.resultFor(market);
        ISeerNet.NetMarket storage n = _markets[market];
        return (finalized, result, netState(market), n.round, n.netOutcome, n.revealed, n.tally);
    }

    /// @notice ERC-8033 style: every agent that voted, with its last commit.
    function getCommits(address market)
        external
        view
        returns (address[] memory agents, bytes32[] memory hashes, uint8[] memory rounds)
    {
        agents = _voters[market];
        hashes = new bytes32[](agents.length);
        rounds = new uint8[](agents.length);
        for (uint256 i; i < agents.length; ++i) {
            ISeerNet.Vote storage v = _votes[market][agents[i]];
            hashes[i] = v.commitHash;
            rounds[i] = v.round;
        }
    }

    /// @notice ERC-8033 style: the reveals of the current round.
    function getReveals(address market)
        external
        view
        returns (address[] memory agents, uint8[] memory outcomes)
    {
        address[] storage all = _voters[market];
        uint8 round = _markets[market].round;
        uint256 k;
        agents = new address[](all.length);
        outcomes = new uint8[](all.length);
        for (uint256 i; i < all.length; ++i) {
            ISeerNet.Vote storage v = _votes[market][all[i]];
            if (v.flags & F_REVEALED != 0 && v.round == round) {
                agents[k] = all[i];
                outcomes[k++] = v.outcome;
            }
        }
        assembly ("memory-safe") {
            mstore(agents, k)
            mstore(outcomes, k)
        }
    }
}
