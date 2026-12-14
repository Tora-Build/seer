// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerAgentRegistry} from "src/net/ISeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {ISeerNetCallback} from "src/net/ISeerNetCallback.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {ISeerNetVotes, INetAdjudicator} from "src/net/ISeerNetVotes.sol";
import {NetTime} from "src/net/lib/NetTime.sol";

/**
 * @title SeerNetVotes
 * @notice The vote book of the Seer agent network for one SeerNetAdjudicator. The
 *         adjudicator creates it in its constructor. Agents send their vote calls
 *         here. It holds no tokens: the money and the registry locks are in
 *         SeerNetPayouts, the stake tree and the draw in SeerNetPanel.
 *
 *  Panel: each round draws K = 7 seats (15 in a re-vote) at random, weighted by
 *  stake, with replacement (SeerNetPanel). One owner can hold several seats. All
 *  counts are seats: the tally, the quorum, the 2/3 rule, the lock (seats * LOCK),
 *  the slash and the payout share. Only a seated owner may commit.
 *
 *  Round r of a market:
 *   - draw: at the slot start drawAt (a whole UTC hour), anyone relays the drand
 *     beacon in the draw window (draw). The commit phase starts at the draw. No
 *     draw in the window: the round has no agreement (finalize).
 *   - commit phase  [roundStart, roundStart + COMMIT_PHASE)
 *   - reveal phase  [roundStart + COMMIT_PHASE, roundStart + ROUND)
 *   - then anyone may call finalize.
 *  Round 0 draws at the first slot at or after resolveAfter. A TOO_EARLY
 *  supermajority opens the next round at the next slot, at most MAX_ROUND times.
 *  After that, a TOO_EARLY supermajority gives INVALID. So every round starts at
 *  or after resolveAfter, and INVALID can never win before it.
 *
 *  Answer: revealed seats >= MIN_SEATS (5; 11 in a re-vote), 3 * topSeats >=
 *  2 * revealed seats, and at least min(3, distinct owners drawn) distinct owners
 *  revealed. There is no fallback to one agent, one vote.
 *
 *  Challenge: in the network answer's veto window anyone may post a bond
 *  (challenge). One re-vote round with 15 seats draws at the next slot. A re-vote
 *  supermajority for another outcome replaces the answer; else it stands. IMD may
 *  replace the answer until the extended window ends. One challenge per market.
 *
 *  Final outcome F: the market's settled outcome. Each owner is judged by its
 *  latest reveal (in a round that counts), per seat of that vote:
 *   - F: a winner, its seats share the market's money;
 *   - the attested answer of its round, and F differs: the seats are slashed (half
 *     to the reward, half to the market's money);
 *   - another outcome: an honest minority, no pay, one strike;
 *   - no reveal, or a proven leak: the seats are slashed;
 *   - seated in a round and no commit: one strike for that round (noShow), no slash.
 *  An owner in the attested majority (F_MAJORITY) is slashed when F differs from
 *  the attested answer, also when it votes again in the re-vote.
 *
 *  No ERC-8004 call is on any path here.
 */
contract SeerNetVotes is ReentrancyGuard {
    // ---------------------------------------------------------------- constants

    uint64 public constant COMMIT_PHASE = 12 hours;
    uint64 public constant REVEAL_PHASE = 6 hours;
    uint64 public constant ROUND = COMMIT_PHASE + REVEAL_PHASE;
    /// @notice Rounds are 0..MAX_ROUND, so at most MAX_ROUND TOO_EARLY reopens.
    uint8 public constant MAX_ROUND = 2;
    /// @notice Seats drawn in a round, and in a re-vote (2K + 1).
    uint8 public constant K = 7;
    uint8 public constant REVOTE_K = 15;
    /// @notice Smallest revealed seats for an answer, and in a re-vote.
    uint8 public constant MIN_SEATS = 5;
    uint8 public constant MIN_RESEATS = 11;
    /// @notice Smallest distinct revealers (or all distinct owners drawn, if fewer).
    uint8 public constant MIN_REVEALERS = 3;
    uint64 public constant SLOT = NetTime.SLOT;
    uint64 public constant DRAW_WINDOW = NetTime.DRAW_WINDOW;
    /// @notice Longest wait from a schedule to the commit start.
    uint64 public constant PANEL_LAG = SLOT + DRAW_WINDOW;
    uint256 public constant MAX_QUESTION = 8139;
    uint8 public constant MAX_CLARIFICATIONS = 8;
    /// @notice resolveAfter is at most this long after the deadline.
    uint64 public constant MAX_RESOLVE_DELAY = 3 days;
    /// @notice Gas for one creator callback (try/catch style; a failure only emits).
    uint256 public constant CALLBACK_GAS = 200_000;

    uint8 internal constant REVOTE_RUNNING = 1;
    uint8 internal constant REVOTE_DONE = 2;

    uint8 internal constant V4_ACTIVE = 1;
    uint8 internal constant V4_SETTLED = 4;

    uint8 public constant F_COMMITTED = 2;
    uint8 public constant F_REVEALED = 4;
    uint8 public constant F_SLASHED = 8; // proven leak: barred from this market
    uint8 public constant F_MAJORITY = 32; // in the attested majority, then voted again

    /// Claimed(result) and resultOf
    uint8 internal constant C_PAYOUT = 0; // nothing to judge, or a later share only
    uint8 internal constant C_WIN = 1;
    uint8 internal constant C_WRONG = 2;
    uint8 internal constant C_MISSED = 3;
    uint8 internal constant C_NEUTRAL = 4;
    uint8 public constant C_REVERSED = 5; // in an attested majority that F reversed
    uint8 public constant C_LEAKED = 6;
    uint8 public constant C_NOSHOW = 7; // seated, no commit

    // ---------------------------------------------------------------- settings

    /// @notice The adjudicator that created this contract.
    INetAdjudicator public immutable adjudicator;
    /// @notice The shared stake registry (for resolve).
    ISeerAgentRegistry public immutable registry;
    /// @notice The stake tree and the draw.
    ISeerNetPanel public immutable panel;
    /// @notice Tokens and registry locks. The only registry slasher.
    ISeerNetPayouts public immutable payouts;
    /// @notice Stake locked for each seat (registry LOCK).
    uint96 public immutable LOCK;

    // ---------------------------------------------------------------- state

    mapping(address market => ISeerNet.NetMarket) internal _markets;
    mapping(address market => mapping(address owner => ISeerNet.Vote)) internal _votes;
    /// @dev Owners drawn on a market, in order.
    mapping(address market => address[]) internal _voters;
    /// @notice Creator's callback recipient (0 = none).
    mapping(address market => address) public callbackOf;
    /// @notice seerResolved was sent (once per market).
    mapping(address market => bool) public notified;

    constructor(
        ISeerAgentRegistry registry_,
        ISeerNetPanel panel_,
        ISeerNetPayouts payouts_
    ) {
        adjudicator = INetAdjudicator(msg.sender);
        registry = registry_;
        panel = panel_;
        payouts = payouts_;
        LOCK = registry_.LOCK();
    }

    // ---------------------------------------------------------------- open

    /// @notice The creator opens the network path of a market before its deadline
    ///         and pays the bounty to SeerNetPayouts (0 is allowed):
    ///          - how 0 (approve): the creator sends; approve SeerNetPayouts first.
    ///          - how 1 (EIP-3009): pay = abi.encode(SeerNetPayouts.Auth3009), with
    ///            to = SeerNetPayouts. Anyone sends.
    ///          - how 2 (Permit2): pay = abi.encode(nonce, deadline, signature),
    ///            spender SeerNetPayouts. Witness SeerBounty(market,
    ///            resolutionSpecHash, resolveAfter). Anyone sends.
    ///         The first draw is at the first slot at or after resolveAfter.
    function openNet(
        address market,
        ISeerNet.NetConfig calldata cfg,
        uint8 how,
        bytes calldata pay
    ) external nonReentrant {
        address creator = _open(market, cfg);
        payouts.pullBounty(
            market,
            creator,
            msg.sender,
            ISeerNetPayouts.BountyIn(
                cfg.bounty, cfg.resolutionSpecHash, cfg.resolveAfter, how
            ),
            pay
        );
    }

    /// @dev Checks and writes a new network market, and schedules its first draw.
    function _open(address market, ISeerNet.NetConfig calldata cfg)
        internal
        returns (address creator)
    {
        IAdjudicator.MarketState memory st = _st(market);
        ISeerNet.NetMarket storage n = _markets[market];
        if (st.phase != V4_ACTIVE || n.state != 0) revert ISeerNet.NotOpenable();
        if (block.timestamp >= st.deadline) revert ISeerNet.WrongPhase();
        bytes32 qh = keccak256(cfg.question);
        if (
            cfg.question.length > MAX_QUESTION
                || qh != ITruthMarket(market).questionHash()
        ) {
            revert ISeerNet.BadQuestion();
        }
        uint64 ra = cfg.resolveAfter == 0 ? st.deadline : cfg.resolveAfter;
        uint64 drawAt = NetTime.slotOf(ra);
        // Round 0 (its draw window and the round) must fit before the limit.
        if (
            ra < st.deadline || ra > st.deadline + MAX_RESOLVE_DELAY
                || uint256(drawAt) + DRAW_WINDOW + ROUND >= adjudicator.netLimit(market)
        ) revert ISeerNet.BadTimes();
        creator = ITruthMarket(market).creator();
        n.creator = creator;
        n.state = uint8(ISeerNet.NetState.VOTING);
        n.resolveAfter = ra;
        n.drawAt = drawAt;
        n.k = K;
        n.questionHash = qh;
        n.resolutionSpecHash = cfg.resolutionSpecHash;
        emit ISeerNet.NetOpened(
            market, qh, cfg.resolutionSpecHash, ra, cfg.bounty, cfg.question
        );
        panel.schedule(drawAt);
    }

    /// @notice The creator adds a clarification before the deadline (so before the
    ///         first draw, which is at resolveAfter or later). Each one changes
    ///         clarificationsRoot, which every commit hash includes. At most
    ///         MAX_CLARIFICATIONS.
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

    // ---------------------------------------------------------------- draw

    /// @notice Anyone draws the panel of the current round in its draw window, with
    ///         the drand beacon of the slot (sig: 128 bytes, EIP-2537 G1; ignored
    ///         when the panel has the beacon already). The commit phase starts now.
    ///         Each seat locks LOCK of its owner. A short draw (fewer than
    ///         MIN_SEATS, or MIN_RESEATS in a re-vote) ends the round at once: no
    ///         agreement (a re-vote: the answer stands).
    function draw(address market, bytes calldata sig) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        if (n.drawnAt != 0) revert ISeerNet.AlreadyDrawn();
        bool re = n.revote == REVOTE_RUNNING;
        (address[] memory mem, uint8[] memory s) = _panelDraw(market, n, re, sig);
        uint8 round = n.round;
        n.drawnAt = uint64(block.timestamp);
        if (mem.length == 0) {
            if (re) {
                _closeRevote(market, n, 0);
            } else {
                n.state = uint8(ISeerNet.NetState.NO_AGREEMENT);
                emit ISeerNet.NetNoAgreement(market, round, 0);
            }
            return;
        }
        n.roundStart = uint64(block.timestamp);
        uint8 bit = uint8(1 << round);
        uint8 filled;
        for (uint256 i; i < mem.length; ++i) {
            ISeerNet.Vote storage v = _votes[market][mem[i]];
            if (v.seated == 0) _voters[market].push(mem[i]);
            v.seated |= bit;
            v.drawn = s[i];
            filled += s[i];
        }
        n.filled = filled;
        n.agentsDrawn = uint8(mem.length);
        emit ISeerNet.PanelReady(market, round, n.k, filled, uint8(mem.length));
        payouts.lockSeats(market, mem, s);
    }

    /// @dev Phase checks, then the panel draw of the current round.
    function _panelDraw(
        address market,
        ISeerNet.NetMarket storage n,
        bool re,
        bytes calldata sig
    ) internal returns (address[] memory, uint8[] memory) {
        IAdjudicator.MarketState memory st = _st(market);
        if (re) {
            if (ITruthMarket(market).isSettled()) revert ISeerNet.WrongPhase();
        } else {
            if (n.state != uint8(ISeerNet.NetState.VOTING)) revert ISeerNet.WrongPhase();
            if (st.phase != V4_ACTIVE) revert ISeerNet.ImdFirst();
        }
        return panel.draw(
            market, n.round, n.k, re ? MIN_RESEATS : MIN_SEATS, st.deadline, n.drawAt, sig
        );
    }

    // ---------------------------------------------------------------- votes

    /// @notice Commit a vote in the commit phase. h = commitHashOf(owner, market,
    ///         outcome, evidenceHash, salt). The caller is the owner or its
    ///         operator, and the owner must hold seats in this round's panel.
    function commitVote(address market, bytes32 h) external {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.revote == REVOTE_RUNNING
                ? ITruthMarket(market).isSettled()
                : (n.state != uint8(ISeerNet.NetState.VOTING)
                        || _st(market).phase != V4_ACTIVE)) revert ISeerNet.WrongPhase();
        if (
            n.drawnAt == 0 || block.timestamp < n.roundStart
                || block.timestamp >= n.roundStart + COMMIT_PHASE
        ) {
            revert ISeerNet.WrongPhase();
        }
        if (h == bytes32(0)) revert ISeerNet.NoCommit();
        address owner = registry.resolve(msg.sender);
        ISeerNet.Vote storage v = _votes[market][owner];
        uint8 round = n.round;
        uint8 bit = uint8(1 << round);
        if (v.seated & bit == 0) revert ISeerNet.NotSeated();
        uint8 f = v.flags;
        if (f & F_SLASHED != 0) revert ISeerNet.Barred();
        if (v.committed & bit != 0) revert ISeerNet.AlreadyCommitted();
        if (f & F_COMMITTED != 0) {
            if (f & F_REVEALED == 0) revert ISeerNet.MissedReveal();
            // A new vote replaces the owner's latest reveal in the payout count.
            if (v.round >= n.base) n.last[v.outcome] -= v.seats;
            // Keep the attested vote: a re-vote cannot undo it (see _classify).
            if (v.round == n.ansRound && v.outcome == n.netOutcome) {
                f |= F_MAJORITY;
                v.majSeats = v.seats;
            }
        }
        v.commitHash = h;
        v.round = round;
        v.outcome = 0;
        v.seats = v.drawn;
        v.committed |= bit;
        v.flags = (f | F_COMMITTED) & ~F_REVEALED;
        emit ISeerNet.VoteCommitted(market, owner, round, h);
    }

    /// @notice Reveal in the reveal phase of the commit's round. The owner or its
    ///         operator may reveal. Outcome: 1 YES, 2 NO, 3 INVALID, 4 TOO_EARLY.
    ///         The vote counts with the owner's seats.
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
        uint8 s = v.seats;
        n.tally[outcome] += s;
        n.last[outcome] += s;
        n.revealed += s;
        ++n.revealers;
        emit ISeerNet.VoteRevealed(market, owner, n.round, outcome);
        emit ISeerNet.EvidenceSubmitted(market, owner, evidenceHash, evidenceURI);
    }

    /// @notice Anyone who knows a vote's secret in its commit phase proves a leak.
    ///         The leaker loses the lock of its seats, gets a strike and is barred
    ///         from this market. The reporter gets half; the other half goes to
    ///         this market's money (winners, or the creator if none).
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
        v.flags = (f | F_SLASHED) & ~F_COMMITTED;
        uint96 reward = payouts.leak(market, owner, msg.sender, v.seats * LOCK);
        emit ISeerNet.LeakReported(market, owner, msg.sender, reward);
    }

    /// @notice Anyone, after the reveal phase (or after a missed draw window).
    ///         MIN_SEATS revealed seats, a 2/3 seat supermajority and enough
    ///         distinct revealers give a network answer, which the adjudicator
    ///         attests with its NET_VETO window. A TOO_EARLY supermajority reopens a
    ///         round at the next slot (INVALID after the last round). Else no
    ///         agreement, and the V4 IMD path goes on.
    ///         After a challenge, it closes the re-vote: a supermajority for another
    ///         outcome replaces the answer (if it is still live); else it stands.
    function finalize(address market) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0 || !_roundOver(n)) revert ISeerNet.WrongPhase();
        if (n.revote == REVOTE_RUNNING) {
            if (n.drawnAt == 0) {
                emit ISeerNet.DrawMissed(market, n.round);
                return _closeRevote(market, n, 0);
            }
            (uint8 t,, bool ok) = _top(n);
            return
                _closeRevote(
                    market, n, ok && t != uint8(ISeerNet.Outcome.TOO_EARLY) ? t : 0
                );
        }
        if (n.state != uint8(ISeerNet.NetState.VOTING)) revert ISeerNet.WrongPhase();
        // An IMD answer came first: it stands, and no network answer is given.
        if (_st(market).phase != V4_ACTIVE) {
            revert ISeerNet.ImdFirst();
        }
        uint8 round = n.round;
        uint16 r = n.revealed;
        if (n.drawnAt == 0) {
            emit ISeerNet.DrawMissed(market, round);
        } else {
            uint256 limit = adjudicator.netLimit(market);
            (uint8 top, uint16 topSeats, bool agree) = _top(n);
            if (agree) {
                if (top == uint8(ISeerNet.Outcome.TOO_EARLY)) {
                    if (round < MAX_ROUND && block.timestamp + PANEL_LAG + ROUND < limit)
                    {
                        ++n.round;
                        n.base = n.round;
                        delete n.last;
                        _next(n, K);
                        emit ISeerNet.NetReopened(market, n.round, n.drawAt);
                        return;
                    }
                    top = uint8(ISeerNet.Outcome.INVALID);
                }
                // The answer's veto window must end before the timeout margin.
                if (block.timestamp < limit) {
                    n.state = uint8(ISeerNet.NetState.ATTESTED);
                    n.netOutcome = top;
                    n.ansRound = round;
                    emit ISeerNet.NetAnswered(market, round, top, topSeats, r);
                    adjudicator.attestNet(
                        market,
                        toMarket(top),
                        keccak256(abi.encode("seer-net", market, round, n.tally))
                    );
                    return;
                }
            }
        }
        n.state = uint8(ISeerNet.NetState.NO_AGREEMENT);
        emit ISeerNet.NetNoAgreement(market, round, r);
    }

    /// @dev Resets the round fields and schedules a draw at the next slot.
    function _next(ISeerNet.NetMarket storage n, uint8 k) internal {
        n.drawAt = NetTime.nextSlot(block.timestamp);
        n.drawnAt = 0;
        n.k = k;
        n.filled = 0;
        n.agentsDrawn = 0;
        n.revealed = 0;
        n.revealers = 0;
        delete n.tally;
        panel.schedule(n.drawAt);
    }

    /// @dev The Outcome with the most seats in the current round, and whether the
    ///      round agrees: enough revealed seats, a 2/3 seat supermajority, and at
    ///      least min(MIN_REVEALERS, agents drawn) distinct revealers.
    function _top(ISeerNet.NetMarket storage n)
        internal
        view
        returns (uint8 top, uint16 topSeats, bool agree)
    {
        for (uint8 o = 1; o <= uint8(ISeerNet.Outcome.TOO_EARLY); ++o) {
            if (n.tally[o] > topSeats) {
                topSeats = n.tally[o];
                top = o;
            }
        }
        uint16 r = n.revealed;
        uint8 need = n.agentsDrawn < MIN_REVEALERS ? n.agentsDrawn : MIN_REVEALERS;
        agree = r >= (n.k == REVOTE_K ? MIN_RESEATS : MIN_SEATS)
            && uint256(topSeats) * 3 >= uint256(r) * 2 && n.revealers >= need;
    }

    /// @dev Closes the re-vote with `top` (0: no agreement, the answer stands).
    function _closeRevote(address market, ISeerNet.NetMarket storage n, uint8 top)
        internal
    {
        n.revote = REVOTE_DONE;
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

    /// @notice Challenge the network answer in its veto window, with a bond (approve
    ///         SeerNetPayouts first; SeerNetPayouts.bondOf). Once per market. A
    ///         re-vote round with REVOTE_K seats draws at the next slot, and the veto
    ///         window grows by PANEL_LAG + ROUND plus NET_VETO. The creator's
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
        n.challenger = msg.sender;
        n.reOutcome = n.netOutcome;
        n.revote = REVOTE_RUNNING;
        ++n.round;
        _next(n, REVOTE_K);
        // Reverts unless the answer is live, in its window, and the longer window fits.
        adjudicator.challengeNet(market, PANEL_LAG + ROUND);
        uint96 bond = payouts.pullBond(market, msg.sender);
        emit ISeerNet.Challenged(market, msg.sender, bond, n.round);
        emit ISeerNet.EvidenceSubmitted(market, msg.sender, evidenceHash, evidenceURI);
        _callback(
            market, abi.encodeCall(ISeerNetCallback.seerChallenged, (market, msg.sender))
        );
    }

    // ---------------------------------------------------------------- no-show

    /// @notice Anyone, after round `round` counts (see _counted): one strike for a
    ///         seated owner that did not commit in it. Once per owner and round.
    ///         No slash: the seats stay locked until the claim. Reverts in a frozen
    ///         registry window (retry after it).
    function noShow(address market, address owner, uint8 round) external nonReentrant {
        ISeerNet.NetMarket storage n = _markets[market];
        ISeerNet.Vote storage v = _votes[market][owner];
        if (round > n.round) revert ISeerNet.NotNoShow();
        uint8 bit = uint8(1 << round);
        if (v.seated & bit == 0 || (v.committed | v.struck) & bit != 0) {
            revert ISeerNet.NotNoShow();
        }
        if (
            _counted(market, n) & bit == 0
                || (round == n.round
                    && block.timestamp < uint256(n.roundStart) + COMMIT_PHASE)
        ) revert ISeerNet.WrongPhase();
        v.struck |= bit;
        emit ISeerNet.NoShow(market, owner, round);
        payouts.strike(owner);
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

    // ---------------------------------------------------------------- payouts

    /// @notice What SeerNetPayouts needs of a market (reverts for a market that is
    ///         not a network market).
    function book(address market) external view returns (ISeerNetVotes.Book memory b) {
        ISeerNet.NetMarket storage n = _markets[market];
        if (n.state == 0) revert ISeerNet.NotNetMarket();
        b.creator = n.creator;
        b.challenger = n.challenger;
        b.netOutcome = n.netOutcome;
        b.done = _done(market, n);
        if (b.done) {
            b.fin = _final(market);
            if (b.fin != 0) b.lastFin = n.last[b.fin];
        }
    }

    /// @notice Only SeerNetPayouts, at an owner's first claim: the judgement, and
    ///         the no-show strikes that are still due (marked as applied here).
    function judge(address market, address owner, uint8 fin)
        external
        returns (ISeerNetVotes.Judgement memory j)
    {
        if (msg.sender != address(payouts)) revert ISeerNet.NotPayouts();
        ISeerNet.NetMarket storage n = _markets[market];
        ISeerNet.Vote storage v = _votes[market][owner];
        (j.result, j.slashSeats) = _classify(market, n, v, fin);
        j.seats = v.seats;
        j.minus = j.result == C_REVERSED && v.flags & F_REVEALED != 0 && v.outcome == fin
            && v.round >= n.base;
        uint8 due = v.seated & ~(v.committed | v.struck) & _counted(market, n);
        v.struck |= due;
        // The same event as noShow, so a feed sees every no-show strike.
        for (uint8 r; due != 0; ++r) {
            if (due & 1 != 0) {
                ++j.strikes;
                emit ISeerNet.NoShow(market, owner, r);
            }
            due >>= 1;
        }
    }

    /// @notice An owner may sit on this market: not barred for a leak, and no
    ///         commit left unrevealed.
    function canSit(address market, address owner) external view returns (bool) {
        uint8 f = _votes[market][owner].flags;
        return f & F_SLASHED == 0 && (f & F_COMMITTED == 0 || f & F_REVEALED != 0);
    }

    // ---------------------------------------------------------------- helpers

    function _st(address market) internal view returns (IAdjudicator.MarketState memory) {
        return adjudicator.getMarketState(market);
    }

    /// @dev The adjudicator's network answer state: 1 live, 2 replaced, 3 vetoed.
    function _netAnswer(address market) internal view returns (uint8 a) {
        (a,,) = adjudicator.netAnswerOf(market);
    }

    /// @dev Result of one owner's vote against the final outcome `fin` (C_*), and
    ///      the seats to slash. The first row that matches wins:
    ///       1 a leak: C_LEAKED (slashed at the report), plus the attested
    ///         majority seats if F reversed that majority;
    ///       2 latest commit not revealed: C_MISSED, its seats (plus the attested
    ///         majority seats, if F reversed that majority);
    ///       3 attested majority, no veto, F differs: C_REVERSED, the majority seats;
    ///       4 latest reveal (round >= base, not TOO_EARLY) is F: C_WIN;
    ///       5 latest reveal is the attested answer of its round, F differs:
    ///         C_REVERSED, its seats;
    ///       6 latest reveal is another outcome: C_WRONG;
    ///       7 seated in a round >= base with no commit: C_NOSHOW;
    ///       8 else (never seated: C_PAYOUT; TOO_EARLY, an earlier round, a
    ///         timeout: C_NEUTRAL).
    function _classify(
        address market,
        ISeerNet.NetMarket storage n,
        ISeerNet.Vote storage v,
        uint8 fin
    ) internal view returns (uint8, uint8) {
        uint8 f = v.flags;
        if (v.seated == 0) return (C_PAYOUT, 0);
        uint8 a = fin == 0 ? 0 : _netAnswer(market);
        // In the attested majority, and F reversed it: a later vote does not help.
        bool majOut = f & F_MAJORITY != 0 && fin != 0 && a != 3 && fin != n.netOutcome;
        // A leak was slashed at the report. A leak of a later commit never undoes
        // the attested-majority seats.
        if (f & F_SLASHED != 0) return (C_LEAKED, majOut ? v.majSeats : 0);
        if (f & F_COMMITTED != 0) {
            if (f & F_REVEALED == 0) {
                return (C_MISSED, v.seats + (majOut ? v.majSeats : 0));
            }
            if (majOut) return (C_REVERSED, v.majSeats);
            uint8 o = v.outcome;
            if (fin != 0 && v.round >= n.base && o != uint8(ISeerNet.Outcome.TOO_EARLY)) {
                if (o == fin) return (C_WIN, 0);
                // The answer attested from the owner's round.
                uint8 att;
                if (a != 3) {
                    if (v.round == n.ansRound) att = n.netOutcome;
                    else if (n.revote != 0 && v.round == n.ansRound + 1) att = n.reOutcome;
                }
                return o == att ? (C_REVERSED, v.seats) : (C_WRONG, 0);
            }
        }
        // Seated in a round that counts, with no commit.
        if ((v.seated & ~v.committed & _counted(market, n)) >> n.base != 0) {
            return (C_NOSHOW, 0);
        }
        return (C_NEUTRAL, 0);
    }

    /// @notice The final outcome and one owner's result (C_*: 0 none, 1 win, 2
    ///         wrong, 3 missed reveal, 4 neutral, 5 reversed majority, 6 leak, 7 no
    ///         show). Reverts until final. Reputation writers read it.
    function resultOf(address market, address owner)
        external
        view
        returns (uint8 fin, uint8 result)
    {
        ISeerNet.NetMarket storage n = _markets[market];
        if (!_done(market, n)) revert ISeerNet.NotFinal();
        fin = _final(market);
        (result,) = _classify(market, n, _votes[market][owner], fin);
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

    /// @dev Final for payouts: the market is settled and no round is open.
    function _done(address market, ISeerNet.NetMarket storage n)
        internal
        view
        returns (bool)
    {
        return ITruthMarket(market).isSettled()
            && ((n.state != uint8(ISeerNet.NetState.VOTING) && n.revote != REVOTE_RUNNING)
                || _roundOver(n));
    }

    /// @dev Rounds whose no-show counts (bit r = round r): every earlier round (it
    ///      ended in finalize or in an answer), and the current round once finalize
    ///      closed it, or, for a re-vote, while the network answer is still live. A
    ///      round that an IMD answer cut never counts: a normal round (commits
    ///      refused, finalize gives ImdFirst), and a re-vote after IMD replaced the
    ///      answer or the guardian vetoed it (an IMD settle can end its commit phase
    ///      early). Its seats could not commit.
    function _counted(address market, ISeerNet.NetMarket storage n)
        internal
        view
        returns (uint8 mask)
    {
        uint8 cur = uint8(1 << n.round);
        mask = cur - 1;
        if (n.revote != 0
                ? _netAnswer(market) == 1
                : n.state != uint8(ISeerNet.NetState.VOTING)) mask |= cur;
    }

    /// @dev The current round is over: its reveal phase ended, or its draw window
    ///      ended with no draw.
    function _roundOver(ISeerNet.NetMarket storage n) internal view returns (bool) {
        return n.drawnAt != 0
            ? block.timestamp >= uint256(n.roundStart) + ROUND
            : block.timestamp >= uint256(n.drawAt) + DRAW_WINDOW;
    }

    /// @notice Time rule: before resolveAfter, only TOO_EARLY; from resolveAfter on,
    ///         YES, NO, INVALID or TOO_EARLY. The round start decides.
    function allowed(uint8 outcome, uint64 roundStart, uint64 resolveAfter)
        internal
        pure
        returns (bool)
    {
        if (roundStart < resolveAfter) {
            return outcome == uint8(ISeerNet.Outcome.TOO_EARLY);
        }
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

    // ---------------------------------------------------------------- reads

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

    /// @notice Owners drawn on a market, in order.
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
