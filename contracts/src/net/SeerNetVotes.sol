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
import {ISeerNetCallback} from "src/net/ISeerNetCallback.sol";

/// @notice The parts of SeerNetAdjudicator that SeerNetVotes uses.
interface INetAdjudicator {
    function getMarketState(address market)
        external
        view
        returns (IAdjudicator.MarketState memory);
    function netLimit(address market) external view returns (uint256);
    function attestNet(address market, uint8 outcome, bytes32 digest) external;
    function challengeNet(address market, uint64 extra) external;
    function reviseNet(address market, uint8 outcome, bytes32 digest) external;
    function answerRankOf(address market) external view returns (uint32);
    function commitRank(address market, bytes32 id) external view returns (uint32);
    function spent(address market, bytes32 id) external view returns (bool);
    function committerOf(address market, bytes32 id) external view returns (address);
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
 *  Round 0 starts at resolveAfter (the deadline or later). A TOO_EARLY
 *  supermajority opens the next round at the finalize time, at most MAX_ROUND
 *  times. After that, a TOO_EARLY supermajority gives INVALID. So every round
 *  starts at or after resolveAfter, and INVALID can never win before it.
 *
 *  Time rule: in a round that starts before resolveAfter, only TOO_EARLY (no round
 *  does now; the check stays as a guard). From resolveAfter on: YES, NO, INVALID
 *  or TOO_EARLY (the result is not public yet).
 *
 *  Challenge (net-4): in the network answer's veto window anyone may post a bond
 *  (challenge). One re-vote round runs at once. A re-vote supermajority for
 *  another outcome replaces the answer; else the answer stands. IMD may replace
 *  the answer until the extended window ends. One challenge per market.
 *
 *  Final outcome F: the market's settled outcome. Each agent is judged by its
 *  latest reveal (in a round that counts):
 *   - F: a winner, shares the market's money;
 *   - the attested answer of its round, and F differs: the lock is slashed (half
 *     to the reward, half to the market's money);
 *   - another outcome: an honest minority, no pay, one strike;
 *   - no reveal, or a proven leak: the lock is slashed.
 *  An agent in the attested majority (F_MAJORITY) is slashed when F differs from
 *  the attested answer, also when it votes again in the re-vote. A new vote
 *  cannot undo the attested vote.
 *  The reward goes to the committer of the IMD request whose answer settled the
 *  market; with no IMD answer, to the challenger whose re-vote changed the answer.
 *  The challenger gets the bond back (claimBond) when F differs from the
 *  challenged answer (or on a timeout), else the bond goes to the market's money.
 *
 *  Money of one market: `collected` (the bounty, slashed locks, lost bond) and
 *  `paid`; `reward` and `rewardPaid` for the challenger or IMD committer. Every
 *  payout keeps paid <= collected, so each market is solvent alone. Payouts are
 *  pull claims; a failed transfer in one claim never blocks another.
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
    /// @notice Gas for one creator callback (try/catch style; a failure only emits).
    uint256 public constant CALLBACK_GAS = 200_000;

    uint8 internal constant REVOTE_RUNNING = 1;
    uint8 internal constant REVOTE_DONE = 2;

    uint8 internal constant V4_ACTIVE = 1;
    uint8 internal constant V4_SETTLED = 4;

    uint8 public constant F_LOCKED = 1; // holds a registry lock for this market
    uint8 public constant F_COMMITTED = 2;
    uint8 public constant F_REVEALED = 4;
    uint8 public constant F_SLASHED = 8; // proven leak: barred from this market
    uint8 public constant F_WINNER = 16; // revealed the final outcome
    uint8 public constant F_MAJORITY = 32; // in the attested majority, then voted again

    uint8 public constant PAY_APPROVE = 0;
    uint8 public constant PAY_3009 = 1;
    uint8 public constant PAY_PERMIT2 = 2;

    /// Claimed(result)
    uint8 internal constant C_PAYOUT = 0; // a later share only
    uint8 internal constant C_WIN = 1;
    uint8 internal constant C_WRONG = 2;
    uint8 internal constant C_MISSED = 3;
    uint8 internal constant C_NEUTRAL = 4;
    uint8 public constant C_REVERSED = 5; // in an attested majority that F reversed
    uint8 public constant C_LEAKED = 6;

    IPermit2 public constant PERMIT2 =
        IPermit2(0x000000000022D473030F116dDEE9F6B43aC78BA3);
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
    /// @notice Creator's callback recipient (0 = none).
    mapping(address market => address) public callbackOf;
    /// @notice seerResolved was sent (once per market).
    mapping(address market => bool) public notified;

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
        IAdjudicator.MarketState memory st = _st(market);
        ISeerNet.NetMarket storage n = _markets[market];
        if (st.phase != V4_ACTIVE || n.state != 0) revert ISeerNet.NotOpenable();
        if (block.timestamp >= st.deadline) revert ISeerNet.WrongPhase();
        ITruthMarket t = ITruthMarket(market);
        bytes32 qh = keccak256(cfg.question);
        if (cfg.question.length > MAX_QUESTION || qh != t.questionHash()) {
            revert ISeerNet.BadQuestion();
        }
        uint64 ra = cfg.resolveAfter == 0 ? st.deadline : cfg.resolveAfter;
        // Round 0 starts at resolveAfter, and it must fit before the limit.
        if (
            ra < st.deadline || ra > st.deadline + MAX_RESOLVE_DELAY
                || uint256(ra) + ROUND >= adjudicator.netLimit(market)
        ) revert ISeerNet.BadTimes();
        address creator = t.creator();

        n.creator = creator;
        n.state = uint8(ISeerNet.NetState.VOTING);
        n.roundStart = ra;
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
            if (cfg.bounty != 0) {
                token.safeTransferFrom(creator, address(this), cfg.bounty);
            }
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
        return keccak256(
            abi.encode(BOUNTY_WITNESS_TYPEHASH, market, specHash, resolveAfter)
        );
    }

    /// @notice The creator adds a clarification before the deadline (so before the
    ///         first commit, which is at resolveAfter or later). Each one changes clarificationsRoot, which every
    ///         commit hash includes. At most MAX_CLARIFICATIONS.
    function postClarification(address market, bytes32 textHash, string calldata uri)
        external
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (msg.sender != n.creator) revert ISeerNet.NotCreator();
        // Before the deadline, so no round has started yet.
        if (
            block.timestamp >= _st(market).deadline
                || n.clarifications >= MAX_CLARIFICATIONS
        ) revert ISeerNet.ClarificationsClosed();
        uint8 i = n.clarifications++;
        n.clarificationsRoot = keccak256(abi.encode(n.clarificationsRoot, i, textHash));
        emit ISeerNet.ClarificationPosted(
            market, i, textHash, uri, uint64(block.timestamp)
        );
    }

    // ---------------------------------------------------------------- votes

    /// @notice Commit a vote in the commit phase. h = commitHashOf(owner, market,
    ///         outcome, evidenceHash, salt). The caller is the owner or its
    ///         operator. The first commit on a market checks eligible() and then
    ///         locks LOCK in the registry. A vote in a later round uses that lock.
    function commitVote(address market, bytes32 h) external {
        ISeerNet.NetMarket storage n = _markets[market];
        IAdjudicator.MarketState memory st = _st(market);
        if (n.revote == REVOTE_RUNNING
                ? ITruthMarket(market).isSettled()
                : (n.state != uint8(ISeerNet.NetState.VOTING) || st.phase != V4_ACTIVE)) revert ISeerNet.WrongPhase();
        if (
            block.timestamp < n.roundStart
                || block.timestamp >= n.roundStart + COMMIT_PHASE
        ) {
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
            // A new vote replaces the agent's latest reveal in the payout count.
            if (v.round >= n.base) --n.last[v.outcome];
            // Keep the attested vote: a re-vote cannot undo it (see _classify).
            if (v.round == n.ansRound && v.outcome == n.netOutcome) f |= F_MAJORITY;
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
        ++n.last[outcome];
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
    ///         After a challenge, it closes the re-vote: a supermajority for another
    ///         outcome replaces the answer (if it is still live); else it stands.
    function finalize(address market) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        if (block.timestamp < uint256(n.roundStart) + ROUND) {
            revert ISeerNet.WrongPhase();
        }
        if (n.revote == REVOTE_RUNNING) return _finalizeRevote(market, n);
        if (n.state != uint8(ISeerNet.NetState.VOTING)) revert ISeerNet.WrongPhase();
        // An IMD answer came first: it stands, and no network answer is given.
        if (_st(market).phase != V4_ACTIVE) {
            revert ISeerNet.ImdFirst();
        }
        uint256 limit = adjudicator.netLimit(market);

        uint16 r = n.revealed;
        (uint8 top, uint16 topVotes, bool agree) = _top(n);
        if (agree) {
            if (top == uint8(ISeerNet.Outcome.TOO_EARLY)) {
                if (n.round < MAX_ROUND && block.timestamp + ROUND < limit) {
                    ++n.round;
                    n.base = n.round;
                    n.roundStart = uint64(block.timestamp);
                    n.revealed = 0;
                    delete n.tally;
                    delete n.last;
                    emit ISeerNet.NetReopened(market, n.round, uint64(block.timestamp));
                    return;
                }
                top = uint8(ISeerNet.Outcome.INVALID);
            }
            // The answer's veto window must end before the timeout margin.
            if (block.timestamp < limit) {
                n.state = uint8(ISeerNet.NetState.ATTESTED);
                n.netOutcome = top;
                n.ansRound = n.round;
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

    /// @dev The most revealed Outcome of the current round, and whether it has
    ///      QUORUM reveals and a 2/3 supermajority.
    function _top(ISeerNet.NetMarket storage n)
        internal
        view
        returns (uint8 top, uint16 topVotes, bool agree)
    {
        for (uint8 o = 1; o <= uint8(ISeerNet.Outcome.TOO_EARLY); ++o) {
            if (n.tally[o] > topVotes) {
                topVotes = n.tally[o];
                top = o;
            }
        }
        uint16 r = n.revealed;
        agree = r >= QUORUM && uint256(topVotes) * 3 >= uint256(r) * 2;
    }

    /// @dev Closes the re-vote. TOO_EARLY or no agreement: the answer stands.
    function _finalizeRevote(address market, ISeerNet.NetMarket storage n) internal {
        n.revote = REVOTE_DONE;
        (uint8 top,, bool agree) = _top(n);
        if (!agree || top == uint8(ISeerNet.Outcome.TOO_EARLY)) top = 0;
        bool reversed;
        if (top != 0 && top != n.reOutcome) {
            IAdjudicator.MarketState memory st = _st(market);
            uint8 a = _netAnswer(market);
            // Only a live network answer in its window can change (not after IMD),
            // and only while a new NET_VETO window still fits (reviseNet keeps at
            // least NET_VETO for the guardian and IMD).
            if (
                a == 1 && st.phase == 3 && block.timestamp < st.vetoEndsAt
                    && block.timestamp < adjudicator.netLimit(market)
            ) {
                reversed = true;
                n.reOutcome = top;
            }
        }
        emit ISeerNet.NetRevoted(market, n.round, top, reversed, n.revealed);
        if (reversed) {
            adjudicator.reviseNet(
                market,
                toMarket(top),
                keccak256(abi.encode("seer-net", market, n.round, n.tally))
            );
        }
    }

    // ---------------------------------------------------------------- challenge

    /// @notice The bond to challenge a market's network answer: a tenth of the
    ///         bounty, at least LOCK / 20 and at most LOCK / 2.
    function bondOf(address market) public view returns (uint96 b) {
        b = _markets[market].bounty / 10;
        if (b < LOCK / 20) b = LOCK / 20;
        if (b > LOCK / 2) b = LOCK / 2;
    }

    /// @notice Challenge the network answer in its veto window, with a bond (approve
    ///         this contract first). Once per market. A re-vote round starts now,
    ///         and the veto window grows by the round plus NET_VETO. The creator's
    ///         callback gets seerChallenged.
    function challenge(address market, bytes32 evidenceHash, string calldata evidenceURI)
        external
        nonReentrant
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state != uint8(ISeerNet.NetState.ATTESTED)) {
            revert ISeerNet.NotChallengeable();
        }
        if (n.challenger != address(0)) revert ISeerNet.AlreadyChallenged();
        uint96 bond = bondOf(market);
        n.challenger = msg.sender;
        n.bond = bond;
        n.reOutcome = n.netOutcome;
        n.revote = REVOTE_RUNNING;
        ++n.round;
        n.roundStart = uint64(block.timestamp);
        n.revealed = 0;
        delete n.tally;
        emit ISeerNet.Challenged(market, msg.sender, bond, n.round);
        emit ISeerNet.EvidenceSubmitted(market, msg.sender, evidenceHash, evidenceURI);
        // Reverts unless the answer is live, in its window, and the longer window fits.
        adjudicator.challengeNet(market, ROUND);
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), bond);
        if (token.balanceOf(address(this)) - before != bond) {
            revert ISeerNet.BadPayment();
        }
        _callback(
            market, abi.encodeCall(ISeerNetCallback.seerChallenged, (market, msg.sender))
        );
    }

    // ---------------------------------------------------------------- callbacks

    /// @notice The creator sets (or clears) its callback recipient.
    function setCallback(address market, address recipient) external {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (msg.sender != n.creator) revert ISeerNet.NotCreator();
        callbackOf[market] = recipient;
        emit ISeerNet.CallbackSet(market, recipient);
    }

    /// @notice Anyone, once, after the market is final: sends seerResolved to the
    ///         creator's recipient. Settle itself never calls out.
    function notifyResolved(address market) external {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (!_done(market, n)) revert ISeerNet.NotFinal();
        if (notified[market]) revert ISeerNet.NothingToClaim();
        notified[market] = true;
        _callback(
            market,
            abi.encodeCall(
                ISeerNetCallback.seerResolved,
                (
                    market,
                    toNet(ITruthMarket(market).winningOutcome()),
                    _st(market).dataHash
                )
            )
        );
    }

    /// @dev Calls the recipient with CALLBACK_GAS and no return data copy. A failure
    ///      only emits CallbackFailed. The caller must send enough gas, so a low-gas
    ///      call cannot fail the callback on purpose.
    function _callback(address market, bytes memory data) internal {
        address r = callbackOf[market];
        if (r == address(0)) return;
        if (gasleft() < CALLBACK_GAS * 64 / 63 + 10_000) revert ISeerNet.LowGas();
        bool ok;
        uint256 g = CALLBACK_GAS;
        assembly ("memory-safe") {
            ok := call(g, r, 0, add(data, 0x20), mload(data), 0, 0)
        }
        if (!ok) emit ISeerNet.CallbackFailed(market, r);
    }

    // ---------------------------------------------------------------- money

    /// @notice Pull claim for one agent, once the market is final and the last
    ///         round's reveal phase is over. Anyone may call it; money goes to the
    ///         owner. The first claim releases the lock (see resultOf):
    ///          - committed, not revealed: the lock is slashed into this market's
    ///            money, plus a strike;
    ///          - latest reveal is the final outcome: unlock, a win in the track
    ///            record, and a share of the market's money;
    ///          - latest reveal is the attested answer of its round and the final
    ///            outcome reversed it: the lock is slashed (half to the reward, half
    ///            to the market's money), a lost vote and a strike;
    ///          - another outcome: unlock, no pay, a strike (an honest minority is
    ///            not slashed);
    ///          - TOO_EARLY, an earlier round, or a timeout: unlock only.
    ///         The claim applies the slash itself, so no other call can race it.
    ///         A winner may call again to take its share of later money.
    function claim(address market, address owner)
        external
        nonReentrant
        returns (uint96 pay)
    {
        ISeerNet.NetMarket storage n = _markets[market];
        uint8 fin = _sync(market, n);
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 f = v.flags;
        uint8 result = C_PAYOUT;
        if (f & F_LOCKED != 0) {
            result = _classify(market, n, v, fin);
            f &= ~F_LOCKED;
            if (result == C_WIN) {
                f |= F_WINNER;
            } else if (result == C_MISSED) {
                n.collected += LOCK;
            } else if (result == C_REVERSED) {
                uint96 half = LOCK / 2;
                n.reward += half;
                n.collected += LOCK - half;
                // A majority agent that switched to F is not a winner: winners share
                // among fewer (they may claim again).
                if (v.outcome == fin && v.round >= n.base) --n.last[fin];
            }
            v.flags = f;
        }
        if (f & F_WINNER != 0) {
            uint256 share = uint256(n.collected) / n.last[fin];
            uint256 owed = share > v.paid ? share - v.paid : 0;
            uint256 left = n.collected - n.paid;
            pay = uint96(owed < left ? owed : left);
            v.paid += pay;
            n.paid += pay;
        }
        if (result == C_PAYOUT && pay == 0) revert ISeerNet.NothingToClaim();
        emit ISeerNet.Claimed(market, owner, pay, result);

        if (result == C_MISSED || result == C_REVERSED) {
            registry.slash(owner, LOCK);
            if (result == C_REVERSED) registry.tally(owner, false);
            registry.strike(owner);
        } else if (result != C_PAYOUT) {
            if (result == C_WIN || result == C_WRONG) {
                registry.tally(owner, result == C_WIN);
            }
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
        bool done = _done(market, n);
        uint8 fin;
        if (done) fin = _sync(market, n);
        if (block.timestamp < reclaimAt(market)) {
            if (!done || (fin != 0 && n.last[fin] != 0)) revert ISeerNet.NotFinal();
        }
        amount = n.collected - n.paid;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        n.paid = n.collected;
        emit ISeerNet.BountyReclaimed(market, n.creator, amount);
        token.safeTransfer(n.creator, amount);
    }

    /// @notice Pays the reward (half of each reversed-majority slash) to its owner:
    ///         the committer of the IMD request whose answer settled the market
    ///         (`requestId`, checked here); with no IMD answer, the challenger when
    ///         the re-vote changed the answer. Anyone may call it. Call again for
    ///         reward from later claims.
    function claimReward(address market, bytes32 requestId)
        external
        nonReentrant
        returns (uint96 amount)
    {
        ISeerNet.NetMarket storage n = _markets[market];
        uint8 fin = _sync(market, n);
        address to = n.challenger;
        uint32 rank = adjudicator.answerRankOf(market);
        if (rank != 0) {
            // The IMD payer first: a challenger cannot take its reward.
            if (
                adjudicator.commitRank(market, requestId) != rank
                    || !adjudicator.spent(market, requestId)
            ) revert ISeerNet.NotRewarded();
            to = adjudicator.committerOf(market, requestId);
        } else if (to == address(0) || fin == n.netOutcome) {
            revert ISeerNet.NotRewarded();
        }
        amount = n.reward - n.rewardPaid;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        n.rewardPaid = n.reward;
        emit ISeerNet.RewardClaimed(market, to, amount);
        token.safeTransfer(to, amount);
    }

    /// @notice Pays the bond back to the challenger when the final outcome differs
    ///         from the challenged answer, or on a timeout. Anyone may call it.
    function claimBond(address market) external nonReentrant returns (uint96 amount) {
        ISeerNet.NetMarket storage n = _markets[market];
        _sync(market, n);
        amount = n.bond;
        if (amount == 0) revert ISeerNet.NothingToClaim();
        n.bond = 0;
        emit ISeerNet.RewardClaimed(market, n.challenger, amount);
        token.safeTransfer(n.challenger, amount);
    }

    // ---------------------------------------------------------------- helpers

    function _st(address market) internal view returns (IAdjudicator.MarketState memory) {
        return adjudicator.getMarketState(market);
    }

    /// @dev The adjudicator's network answer state: 1 live, 2 replaced, 3 vetoed.
    function _netAnswer(address market) internal view returns (uint8 a) {
        (a,,) = adjudicator.netAnswerOf(market);
    }

    /// @dev Checks the market is final and returns F (0: no adjudicated outcome).
    ///      The first time, it settles the bond: it stays in `bond` for the
    ///      challenger (claimBond) when F differs from the challenged answer, else it
    ///      goes into `collected` and `bond` is 0.
    function _sync(address market, ISeerNet.NetMarket storage n)
        internal
        returns (uint8 fin)
    {
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (!_done(market, n)) revert ISeerNet.NotFinal();
        fin = _final(market);
        if (n.bond != 0 && !n.bondDone) {
            n.bondDone = true;
            bool right = fin != n.netOutcome;
            if (!right) {
                n.collected += n.bond;
                n.bond = 0;
            }
            emit ISeerNet.BondSettled(market, n.challenger, right);
        }
    }

    /// @dev Result of one agent's vote against the final outcome `fin` (C_*).
    function _classify(
        address market,
        ISeerNet.NetMarket storage n,
        ISeerNet.Vote storage v,
        uint8 fin
    ) internal view returns (uint8) {
        uint8 f = v.flags;
        if (f & F_SLASHED != 0) return C_LEAKED;
        if (f & F_COMMITTED == 0) return C_PAYOUT;
        if (f & F_REVEALED == 0) return C_MISSED;
        if (fin == 0) return C_NEUTRAL;
        // A guardian veto of the network answer is not a reversal: no slash then.
        uint8 a = _netAnswer(market);
        // In the attested majority, and F reversed it: a later vote does not help.
        if (f & F_MAJORITY != 0 && a != 3 && fin != n.netOutcome) return C_REVERSED;
        uint8 o = v.outcome;
        if (v.round < n.base || o == uint8(ISeerNet.Outcome.TOO_EARLY)) {
            return C_NEUTRAL;
        }
        if (o == fin) return C_WIN;
        // The answer attested from the agent's round.
        uint8 att;
        if (a != 3) {
            if (v.round == n.ansRound) att = n.netOutcome;
            else if (n.revote != 0 && v.round == n.ansRound + 1) att = n.reOutcome;
        }
        return o == att ? C_REVERSED : C_WRONG;
    }

    /// @notice The final outcome and one agent's result (C_*: 0 none, 1 win, 2 wrong,
    ///         3 missed reveal, 4 neutral, 5 reversed majority, 6 leak). Reverts
    ///         until final. Reputation writers read it.
    function resultOf(address market, address owner)
        external
        view
        returns (uint8 fin, uint8 result)
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (!_done(market, n)) revert ISeerNet.NotFinal();
        fin = _final(market);
        result = _classify(market, n, _votes[market][owner], fin);
    }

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
        IAdjudicator.MarketState memory st = _st(market);
        return st.phase == V4_SETTLED ? toNet(st.outcome) : 0;
    }

    /// @dev Final for payouts: the market is settled and no reveal phase is open.
    function _done(address market, ISeerNet.NetMarket storage n)
        internal
        view
        returns (bool)
    {
        return ITruthMarket(market).isSettled() && revealOver(n);
    }

    /// @notice The reveal phase of the current round is over (or no round runs).
    function revealOver(ISeerNet.NetMarket storage n) internal view returns (bool) {
        return (n.state != uint8(ISeerNet.NetState.VOTING) && n.revote != REVOTE_RUNNING)
            || block.timestamp >= uint256(n.roundStart) + ROUND;
    }

    /// @notice Time rule: before resolveAfter, only TOO_EARLY; from resolveAfter on,
    ///         YES, NO, INVALID or TOO_EARLY. The round start decides.
    function allowed(uint8 outcome, uint64 roundStart, uint64 resolveAfter)
        internal
        pure
        returns (bool)
    {
        if (roundStart < resolveAfter) return outcome == uint8(ISeerNet.Outcome.TOO_EARLY);
        return outcome != 0 && outcome <= uint8(ISeerNet.Outcome.TOO_EARLY);
    }

    /// @notice Outcome to market outcome: YES 1, NO 0, INVALID 2.
    function toMarket(uint8 o) internal pure returns (uint8) {
        if (o == uint8(ISeerNet.Outcome.YES)) return 1;
        if (o == uint8(ISeerNet.Outcome.NO)) return 0;
        return 2;
    }

    /// @notice Market outcome to Outcome: 1 YES, 0 NO, 2 INVALID.
    function toNet(uint8 m) internal pure returns (uint8) {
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

    /// @notice Voters [from, from + count) of a market (fewer at the end), and the
    ///         voter count. Copies only the slice.
    function votersAt(address market, uint256 from, uint256 count)
        external
        view
        returns (address[] memory out, uint256 total)
    {
        address[] storage all = _voters[market];
        total = all.length;
        uint256 end = from + count;
        if (end > total) end = total;
        if (from > end) from = end;
        out = new address[](end - from);
        for (uint256 i; i < out.length; ++i) {
            out[i] = all[from + i];
        }
    }

    /// @notice Time after which reclaimBounty works in every case.
    function reclaimAt(address market) public view returns (uint256) {
        return uint256(_st(market).deadline) + ITruthMarket(market).invalidationBuffer()
            + CLAIM_WINDOW;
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
}
