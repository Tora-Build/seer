// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @title ISeerNet
/// @notice Types, events and errors of the Seer agent network vote path
///         (SeerNetVotes, SeerNetPayouts and SeerNetAdjudicator).
interface ISeerNet {
    // ---------------------------------------------------------------- types

    /// @notice A network vote. 0 = no vote. Market outcomes are 0 NO, 1 YES,
    ///         2 INVALID, so the codes are not the same (see SeerNetVotes.toMarket).
    ///         TOO_EARLY is never a final result: a TOO_EARLY supermajority opens a
    ///         new round.
    enum Outcome {
        NONE,
        YES,
        NO,
        INVALID,
        TOO_EARLY
    }

    /// @notice State of the network path of one market.
    enum NetState {
        NONE, // the creator did not open the network path
        VOTING, // rounds run
        ATTESTED, // the network answer is attested on the market
        NO_AGREEMENT, // no quorum or no supermajority: the V4 IMD path goes on
        REPLACED, // an IMD answer replaced the network answer in its veto window
        VETOED // the guardian vetoed the network answer: back to the IMD path
    }

    /// @notice What the creator sets when it opens the network path.
    /// @param question The market question bytes (the SQF). Its keccak256 must be
    ///        the market's questionHash. At most MAX_QUESTION bytes.
    /// @param resolutionSpecHash Hash of the judging spec (question, criteria,
    ///        deadline, allowed sources, INVALID and TOO_EARLY rules).
    /// @param resolveAfter No answer exists before this time (0 = the deadline).
    /// @param bounty Paid to the agents that vote the final outcome. May be 0.
    struct NetConfig {
        bytes question;
        bytes32 resolutionSpecHash;
        uint64 resolveAfter;
        uint96 bounty;
    }

    /// @notice Network data of one market. Counts are SEATS (a drawn agent may hold
    ///         several seats). The money of a market is in SeerNetPayouts.
    struct NetMarket {
        address creator; // gets reclaimed money
        uint64 roundStart; // commit phase start of the current round (the draw time)
        uint8 state; // NetState
        uint8 round; // 0 first, +1 for each TOO_EARLY reopen, +1 for the re-vote
        uint8 clarifications; // count
        uint8 netOutcome; // Outcome of the network answer (0 = none)
        uint64 resolveAfter;
        uint64 drawAt; // slot start of the draw of the current round
        uint64 drawnAt; // 0 = the current round is not drawn yet
        uint8 k; // seats asked for in the current round (7, or 15 in a re-vote)
        uint8 filled; // seats drawn in the current round
        uint8 agentsDrawn; // distinct owners drawn in the current round
        uint8 revealers; // distinct owners that revealed in the current round
        uint16 revealed; // revealed seats in the current round
        uint16[5] tally; // revealed seats per Outcome in the current round
        bytes32 questionHash;
        bytes32 resolutionSpecHash;
        bytes32 clarificationsRoot;
        uint16[5] last; // seats of each owner's latest reveal (round >= base), per Outcome
        uint8 base; // first round that counts for payouts (the round after a reopen)
        uint8 ansRound; // round that gave the network answer
        uint8 reOutcome; // network answer that stands after the re-vote
        uint8 revote; // 0 none, 1 running, 2 done
        address challenger;
    }

    /// @notice One agent's vote on one market (keyed by the registry owner). Round
    ///         bitmaps use bit r for round r (rounds 0..3).
    struct Vote {
        bytes32 commitHash;
        uint8 round; // round of the last commit
        uint8 outcome; // revealed Outcome
        uint8 flags; // see SeerNetVotes F_* (F_MAJORITY 32: attested majority, voted again)
        uint8 seats; // seats in the round of the last commit
        uint8 majSeats; // seats of the attested-majority vote (F_MAJORITY)
        uint8 drawn; // seats in the latest round with seats
        uint8 seated; // rounds with seats
        uint8 committed; // rounds with a commit
        uint8 struck; // rounds whose no-show strike is applied
    }

    // ---------------------------------------------------------------- events

    event NetOpened(
        address indexed market,
        bytes32 questionHash,
        bytes32 resolutionSpecHash,
        uint64 resolveAfter,
        uint96 bounty,
        bytes question
    );
    event ClarificationPosted(
        address indexed market,
        uint8 index,
        bytes32 textHash,
        string uri,
        uint64 timestamp
    );
    event VoteCommitted(
        address indexed market, address indexed owner, uint8 round, bytes32 commitHash
    );
    event VoteRevealed(
        address indexed market, address indexed owner, uint8 round, uint8 outcome
    );
    /// @notice Kleros ERC-1497 style evidence pointer.
    event EvidenceSubmitted(
        address indexed market, address indexed agent, bytes32 evidenceHash, string uri
    );
    event LeakReported(
        address indexed market, address indexed owner, address reporter, uint96 reward
    );
    event NetAnswered(
        address indexed market, uint8 round, uint8 outcome, uint16 votes, uint16 revealed
    );
    /// @notice A TOO_EARLY supermajority opened a new round. Its draw is at drawAt.
    event NetReopened(address indexed market, uint8 round, uint64 drawAt);
    /// @notice The panel of the round is drawn. The commit phase starts now.
    event PanelReady(
        address indexed market, uint8 round, uint8 k, uint8 filled, uint8 agentsDrawn
    );
    /// @notice Nobody drew the panel in its window: the round has no agreement.
    event DrawMissed(address indexed market, uint8 round);
    /// @notice A seated owner did not commit in the round: one strike.
    event NoShow(address indexed market, address indexed owner, uint8 round);
    event NetNoAgreement(address indexed market, uint8 round, uint16 revealed);
    /// @notice The network answer left the market: replaced by IMD, or vetoed.
    event NetCleared(address indexed market, uint8 state);
    event Claimed(
        address indexed market,
        address indexed owner,
        uint96 paid,
        uint8 result,
        uint8 seats
    );
    event BountyReclaimed(address indexed market, address indexed to, uint96 amount);
    /// @notice A bonded challenge of the network answer. A re-vote round starts.
    event Challenged(
        address indexed market, address indexed challenger, uint96 bond, uint8 round
    );
    /// @notice The re-vote result. outcome 0: no agreement, the answer stands.
    event NetRevoted(
        address indexed market, uint8 round, uint8 outcome, bool reversed, uint16 revealed
    );
    /// @notice An IMD answer replaced the network answer. The market settles on it
    ///         at `appliesAt` (the IMD answer's veto window is the safety period).
    event OverrideFlagged(
        address indexed market, uint8 netOutcome, uint8 imdOutcome, uint64 appliesAt
    );
    event BondSettled(address indexed market, address indexed challenger, bool right);
    event RewardClaimed(address indexed market, address indexed to, uint96 amount);
    event CallbackSet(address indexed market, address recipient);
    event CallbackFailed(address indexed market, address recipient);
    event ReputationPublished(
        address indexed market, address indexed owner, uint256 agentId, int128 value
    );
    event ReputationSkipped(
        address indexed market, address indexed owner, uint256 agentId
    );

    // ---------------------------------------------------------------- errors

    error NotNetMarket();
    error NotOpenable();
    error NotCreator();
    error BadQuestion();
    error BadTimes();
    error BadPayment();
    error ClarificationsClosed();
    error WrongPhase();
    error NotEligible();
    error AlreadyCommitted();
    error MissedReveal();
    error Barred();
    error NoCommit();
    error BadReveal();
    error OutcomeNotAllowed();
    error ImdFirst();
    error NotFinal();
    error NothingToClaim();
    error QuestionMismatch();
    error TooFewVotes();
    error NotAdjudicator();
    error NotNetVotes();
    error AlreadyChallenged();
    error NotChallengeable();
    error NotRewarded();
    error LowGas();
    error BadConfig();
    error NotSeated();
    error AlreadyDrawn();
    error NotPayouts();
    error NotVotes();
    error NotNoShow();
}
