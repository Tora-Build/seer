// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";

/**
 * @title SeerIMDAdjudicatorV4
 * @notice A market settles on an IMD oracle answer to a request that someone
 *         committed before IMD signed it. Profile "imd-sqf-commit", V4. The live
 *         SeerIMDAdjudicator deployments (V2, V3) stay unchanged for their markets.
 *
 *  What changed from SeerIMDAdjudicator V3 (audit 2026-12-08):
 *   - Who commits (F-14, F-110, F-1, F-136): the market's resolver (its creator)
 *     alone during CREATOR_WINDOW after the deadline, then any wallet. Each committer
 *     pays its own IMD request. There is no limit on commits, so a commit of a junk
 *     request id uses up nothing, and there is no retry step.
 *   - Which answer wins: the answer of the EARLIEST committed request that IMD
 *     answers. A later request's answer may be attested first; in its veto window
 *     anyone may relay the answer of an earlier committed request, which replaces it.
 *     The commit order is fixed before IMD signs, so no one can pick among answers
 *     after they see them.
 *   - Timing text (F-2): a committed request uses IMDSemanticBinding's TIMING (no
 *     answer before the deadline) on every market. Only a bell request uses the bell
 *     text, with its own question hash (bellQuestionHashOf).
 *   - The bell (F-111, F-112, F-5): a bell answer counts only if IMD signed it before
 *     the deadline. After the deadline, a committed answer replaces an attested bell
 *     answer in its veto window, and commits stay open while a bell answer is
 *     attested.
 *   - Settle margin (F-3): an answer is accepted only if its veto window ends at least
 *     SETTLE_MARGIN before the market's timeout (deadline + invalidation buffer).
 *     answerableUntil(market) gives that limit.
 *   - A market is configured only if the public has MIN_PUBLIC_TIME to commit before
 *     that limit, so the public fallback always exists.
 *   - Panel rule (F-4, F-119): at least MIN_PANEL_SIZE agents, a quorum of at least
 *     MIN_QUORUM, and the quorum is more than half of the panel (one answer only can
 *     reach it).
 *
 *  Flow:
 *   1. commitRequest   After the deadline: the resolver during CREATOR_WINDOW, then
 *                      anyone. Names an IMD request this market accepts.
 *   2. relayCommitted  Anyone relays IMD's signed certificate for a committed (or
 *                      rung) request. It must be issued after that commit or ring.
 *                      The market takes its answer (ACTIVE → ATTESTED), or replaces a
 *                      later or bell answer in its veto window.
 *   3. settle          Anyone, after the veto window (ATTESTED → SETTLED).
 *   4. disputeAnswer   The guardian may veto in the window, naming the answer it
 *                      checked (dispute names none). A committed answer: final, the
 *                      market ends INVALID at its timeout. A bell answer: back to ACTIVE.
 *
 *  The bell (an early YES), on a market that chose it at creation (bellOn):
 *   - Before the deadline, anyone may ring it with an IMD request they paid. The
 *     request must use the bell envelope (bellQuestionHashOf). Only answer 1 (YES)
 *     signed before the deadline counts. Its veto window is BELL_VETO_PERIOD.
 *   - The guardian's veto of a bell answer puts the market back to ACTIVE.
 *
 *  Trust left:
 *   - Before IMD signs, a committer could watch the members' answers of several
 *     paid requests (public on IMD's intake chain) and commit the one it likes first.
 *     During CREATOR_WINDOW only the resolver can do this; after it, anyone.
 *   - The resolver can delay the market by CREATOR_WINDOW at most: after that,
 *     anyone may commit. If no one commits a request that IMD answers, the market
 *     ends INVALID at its timeout and every share pays half.
 *   - committedAt is block time and issuedAt is IMD's clock. A clock gap widens the
 *     window above.
 *   - The guardian can turn an attested answer into INVALID (a veto). A veto of a
 *     committed answer is final, also when a later committed request has a good
 *     answer: commits close once a committed answer is attested.
 *   - A bell caller could pay several bell requests and ring with the one whose
 *     members answer YES. The guardian's veto is the check. Only when the bell
 *     answer's veto window runs past the deadline can a committed answer also
 *     replace it.
 *   - Anyone may commit or ring with a request id they did not pay for. That gives
 *     them no answer of their own: the answer is the same IMD certificate.
 *   - A committed request whose envelope is not this market's can never be relayed;
 *     it only costs its committer gas.
 */
contract SeerIMDAdjudicatorV4 is IAdjudicator {
    uint8 internal constant ACTIVE = 1;
    uint8 internal constant ATTESTED = 3;
    uint8 internal constant SETTLED = 4;
    uint8 internal constant DISPUTED = 5;
    uint8 internal constant OUTCOME_YES = 1;
    uint8 internal constant OUTCOME_INVALID = 2;
    uint8 internal constant ANSWER_UINT256 = 3;
    bytes32 internal constant DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );
    /// @dev IMD's signing domain: name "IdentityMD Oracle", version "2".
    bytes32 internal constant NAME_HASH = keccak256("IdentityMD Oracle");
    bytes32 internal constant VERSION_HASH = keccak256("2");
    uint256 internal constant HALF_N =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// @notice Only the resolver may commit for this long after the deadline.
    uint64 public constant CREATOR_WINDOW = 12 hours;
    /// @notice An answer's veto window must end at least this long before the timeout.
    uint64 public constant SETTLE_MARGIN = 1 days;
    /// @notice A market must give the public at least this long to commit, from
    ///         publicCommitAt to answerableUntil. Else no market is configured.
    uint64 public constant MIN_PUBLIC_TIME = 1 days;
    /// @notice One signature, by `attester`.
    uint16 public constant attesterThreshold = 1;
    bool public constant override profileFrozen = true;
    /// @notice Panel limits: 5 to 100 agents, a quorum of 3 or more that is more than
    ///         half of the panel.
    uint16 public constant MIN_PANEL_SIZE = 5;
    uint16 public constant MAX_PANEL_SIZE = 100;
    uint16 public constant MIN_QUORUM = 3;
    /// @notice The veto window of a bell answer (an early YES).
    uint64 public constant BELL_VETO_PERIOD = 1 days;
    /// @dev Bell modes of a profile: off, on for every market, or each market chooses.
    uint8 internal constant BELL_OFF = 0;
    uint8 internal constant BELL_ALWAYS = 1;
    uint8 internal constant BELL_CHOSEN = 2;

    address public immutable override marketFactory;
    uint48 public immutable override vetoPeriod;
    address public immutable override resolutionRecipient;
    /// @notice May veto. Zero means no guardian.
    address public immutable guardian;
    /// @notice IMD's oracle signing key.
    address public immutable attester;
    uint64 public immutable maxValidity;

    struct SemanticBinding {
        bytes32 questionHash; // the envelope of a committed request (no early answer)
        uint64 sourceChainId;
        uint64 fromBlock;
        uint64 toBlock;
        uint16 panelSize; // IMD panel for this market, fixed at creation
        uint16 quorum; // identical answers IMD needs to sign, fixed at creation
    }

    mapping(address => MarketState) internal _markets;
    mapping(address => SemanticBinding) public semanticBindings;
    /// @notice The envelope hash of a bell request (0 when the market has no bell).
    mapping(address => bytes32) public bellQuestionHashOf;
    /// @notice Does this market have the bell? Fixed at creation.
    mapping(address => bool) public bellOn;
    /// @notice How many requests were committed for a market.
    mapping(address => uint32) public commitCount;
    /// @notice The commit order of a request: 1 for the first (0 = not committed).
    ///         The lowest order with an answer wins.
    mapping(address market => mapping(bytes32 requestId => uint32)) public commitRank;
    /// @notice Block time a request was committed at (0 = not committed).
    mapping(address market => mapping(bytes32 requestId => uint64)) public committedAt;
    /// @notice Who committed a request.
    mapping(address market => mapping(bytes32 requestId => address)) public committerOf;
    /// @notice Block time a bell request was rung at (0 = not rung).
    mapping(address market => mapping(bytes32 requestId => uint64)) public rungAt;
    /// @notice Who rang a bell request.
    mapping(address market => mapping(bytes32 requestId => address)) public ringerOf;
    /// @notice A request whose answer the market took. Its answer cannot be relayed again.
    mapping(address market => mapping(bytes32 requestId => bool)) public spent;
    /// @notice The commit order of the attested committed answer (0: none or a bell answer).
    mapping(address => uint32) public answerRankOf;
    /// @notice The bell request whose answer the market took (0: none, or not a bell
    ///         answer). A veto or a replacement clears it.
    mapping(address => bytes32) public bellAnswerOf;

    event SemanticBindingConfigured(
        address indexed market,
        bytes32 indexed sqfHash,
        bytes32 indexed questionHash,
        uint64 sourceChainId,
        uint64 fromBlock,
        uint64 toBlock,
        uint16 panelSize,
        uint16 quorum
    );
    event BellBindingConfigured(address indexed market, bytes32 bellQuestionHash);
    event RequestCommitted(
        address indexed market,
        bytes32 indexed requestId,
        address indexed committer,
        uint32 rank
    );
    event BellRung(
        address indexed market, bytes32 indexed requestId, address indexed caller
    );
    event BellAnswerVetoed(address indexed market);
    /// @notice An earlier committed answer replaced the attested one (previousRank 0: a bell answer).
    event AnswerReplaced(
        address indexed market,
        bytes32 indexed requestId,
        uint32 rank,
        uint32 previousRank
    );

    error InvalidPolicy();
    error InvalidBinding();
    error InvalidCertificate();
    error MarketAlreadySettled();
    error ResolutionTooEarly();
    error RequestAlreadyCommitted();
    error WrongRequest();
    error AnsweredBeforeCommit();
    error NotCommittable();
    error UseRelayCommitted();
    error BellClosed();
    error BellNeedsYes();
    error BellAnsweredLate();
    error RequestSpent();
    error NotBetterAnswer();
    error AnswerChanged();

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_
    ) {
        require(
            marketFactory_ != address(0) && resolutionRecipient_ != address(0)
                && attester_ != address(0) && vetoPeriod_ > 0 && maxValidity_ >= 60
                && maxValidity_ <= 30 days,
            InvalidPolicy()
        );
        marketFactory = marketFactory_;
        vetoPeriod = vetoPeriod_;
        guardian = guardian_;
        resolutionRecipient = resolutionRecipient_;
        attester = attester_;
        maxValidity = maxValidity_;
    }

    // ─── Identity ──────────────────────────────────────────────────

    function adjudicatorType() external pure virtual returns (string memory) {
        return "imd-sqf-commit";
    }

    /// @notice The version in this profile's line (SeerIMDAdjudicator V3 is live today).
    function version() external pure virtual returns (uint8) {
        return 4;
    }

    /// @notice The code hash holds every setting (they are immutables).
    function profileHash() external view virtual returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_IMD_COMMIT_PROFILE_V4",
                block.chainid,
                address(this),
                address(this).codehash
            )
        );
    }

    /// @notice The account that may commit alone during the first window: the creator.
    function resolverOf(address market) external view returns (address) {
        return _markets[market].resolver;
    }

    function isGuardian(address account) public view returns (bool) {
        return account != address(0) && account == guardian;
    }

    /// @notice From this time any wallet may commit a request for `market`.
    function publicCommitAt(address market) public view returns (uint256) {
        return uint256(_markets[market].deadline) + _resolverWindow();
    }

    /// @notice Would commitRequest(market, id) from `account` succeed now (for a new id)?
    ///         Who, when, the phase and the time limit, as commitRequest checks them.
    function mayCommit(address market, address account) external view returns (bool) {
        MarketState storage st = _markets[market];
        return st.phase != 0 && _mayCommit(market, account) && _commitOpen(market)
            && block.timestamp >= st.deadline
            && block.timestamp < answerableUntil(market)
            && !ITruthMarket(market).isSettled();
    }

    /// @notice A committed answer must be relayed before this time (exclusive): its veto
    ///         window must end SETTLE_MARGIN before the market's timeout.
    function answerableUntil(address market) public view returns (uint256) {
        return _limit(market, uint64(vetoPeriod));
    }

    // ─── Profile rules (a subclass may narrow them) ─────────────────

    /// @dev The resolver a market's config may name: its creator.
    function _validResolver(ITruthMarket truth, address resolver_)
        internal
        view
        virtual
        returns (bool)
    {
        return resolver_ == truth.creator();
    }

    /// @dev 5 to 100 agents; a quorum of 3 or more, at most the panel, more than half of it.
    function _validPanel(uint16 panelSize, uint16 quorum)
        internal
        pure
        virtual
        returns (bool)
    {
        return panelSize >= MIN_PANEL_SIZE && panelSize <= MAX_PANEL_SIZE
            && quorum >= MIN_QUORUM && quorum <= panelSize
            && uint256(quorum) * 2 > panelSize;
    }

    /// @dev How long after the deadline only the resolver may commit.
    function _resolverWindow() internal pure virtual returns (uint64) {
        return CREATOR_WINDOW;
    }

    /// @dev Commits are open while nothing is attested, or while a bell answer is
    ///      attested and its veto window is open (a committed answer can replace it).
    ///      Virtual: a subclass may open commits in more cases.
    function _commitOpen(address market) internal view virtual returns (bool) {
        MarketState storage st = _markets[market];
        return st.phase == ACTIVE
            || (st.phase == ATTESTED && bellAnswerOf[market] != bytes32(0)
                && block.timestamp < st.vetoEndsAt);
    }

    /// @dev The resolver at any time after the deadline; anyone after its window.
    function _mayCommit(address market, address account) internal view returns (bool) {
        return account != address(0)
            && (account == _markets[market].resolver
                || block.timestamp >= publicCommitAt(market));
    }

    // ─── Configure ─────────────────────────────────────────────────

    /// @dev The resolver in the config must be the market's creator.
    ///      config is abi.encode(resolver, deadline, abi.encode(string sqf,
    ///      uint64 sourceChainId, uint64 fromBlock, uint64 toBlock, uint16 panelSize,
    ///      uint16 quorum)), and with BELL_CHOSEN a last bool bell.
    function configureMarket(address market, bytes calldata config) external {
        require(msg.sender == marketFactory, NotMarketFactory());
        ITruthMarket truth = ITruthMarket(market);
        MarketState storage st = _markets[market];
        require(st.phase == 0, InvalidPhase(0, st.phase));
        (address resolver_, uint64 deadline, bytes memory typeConfig) =
            abi.decode(config, (address, uint64, bytes));
        require(
            truth.marketFactory() == marketFactory && truth.adjudicator() == address(this)
                && _validResolver(truth, resolver_) && resolver_ != address(0)
                && deadline == truth.deadline() && deadline != 0
                && deadline != type(uint64).max,
            InvalidBinding()
        );
        st.phase = ACTIVE;
        st.resolver = resolver_;
        st.deadline = deadline;
        // The public fallback must be real: the timeout leaves time to commit after the
        // resolver's window. Else a silent resolver could force INVALID again (F-14).
        require(
            _limit(market, uint64(vetoPeriod)) >= publicCommitAt(market) + MIN_PUBLIC_TIME,
            InvalidBinding()
        );
        _bind(market, truth, typeConfig);
        emit MarketConfigured(market, resolver_, deadline);
    }

    /// @dev The market's question is the exact SQF. A committed request uses the
    ///      no-early-answer envelope; a bell request uses the bell envelope.
    function _bind(address market, ITruthMarket truth, bytes memory typeConfig) internal {
        string memory sqf;
        SemanticBinding memory b;
        uint8 mode = _bellMode();
        bool bell = mode == BELL_ALWAYS;
        if (mode == BELL_CHOSEN) {
            (sqf, b.sourceChainId, b.fromBlock, b.toBlock, b.panelSize, b.quorum, bell) =
                abi.decode(
                    typeConfig, (string, uint64, uint64, uint64, uint16, uint16, bool)
                );
        } else {
            (sqf, b.sourceChainId, b.fromBlock, b.toBlock, b.panelSize, b.quorum) =
                abi.decode(typeConfig, (string, uint64, uint64, uint64, uint16, uint16));
        }
        bytes32 sqfHash = keccak256(bytes(sqf));
        require(
            sqfHash == truth.questionHash() && _validPanel(b.panelSize, b.quorum),
            InvalidBinding()
        );
        b.questionHash = _envelopeHash(sqf, b, timingText());
        semanticBindings[market] = b;
        emit SemanticBindingConfigured(
            market,
            sqfHash,
            b.questionHash,
            b.sourceChainId,
            b.fromBlock,
            b.toBlock,
            b.panelSize,
            b.quorum
        );
        if (bell) {
            bellOn[market] = true;
            bytes32 bellHash = _envelopeHash(sqf, b, bellTimingText());
            bellQuestionHashOf[market] = bellHash;
            emit BellBindingConfigured(market, bellHash);
        }
    }

    function _envelopeHash(
        string memory sqf,
        SemanticBinding memory b,
        string memory timing
    ) internal pure returns (bytes32) {
        return IMDEnvelope.questionHash(
            sqf, b.sourceChainId, b.fromBlock, b.toBlock, outcomesText(), timing
        );
    }

    /// @notice The envelope's outcomes text: IMDSemanticBinding's (0 NO, 1 YES, 2 INVALID).
    function outcomesText() public pure virtual returns (string memory) {
        return IMDSemanticBinding.OUTCOMES;
    }

    /// @notice The timing text of a committed request: no answer before the deadline.
    function timingText() public pure virtual returns (string memory) {
        return IMDSemanticBinding.TIMING;
    }

    /// @notice The timing text of a bell request: it may be asked before the deadline.
    function bellTimingText() public pure virtual returns (string memory) {
        return "Preserve the original SQF observation period, data cutoff, timezone, and resolution conditions exactly. This question may be asked before its deadline: then return 1 only if the YES condition is already met and nothing that can still happen before the deadline can change it, and 0 otherwise. After the deadline, apply the full rules. Do not substitute the source block window or request time for the original SQF timing.";
    }

    // ─── 1. Commit ─────────────────────────────────────────────────

    /// @notice Name an IMD request this market accepts. After the deadline: the
    ///         resolver during its window, then anyone. Open while nothing is attested,
    ///         or while a bell answer is attested and its veto window is open.
    function commitRequest(address market, bytes32 requestId) external {
        require(_mayCommit(market, msg.sender), NotResolver());
        require(requestId != bytes32(0), WrongRequest());
        require(committedAt[market][requestId] == 0, RequestAlreadyCommitted());
        require(_commitOpen(market), NotCommittable());
        _requireAnswerable(market, uint64(vetoPeriod));
        uint32 rank = ++commitCount[market];
        commitRank[market][requestId] = rank;
        committedAt[market][requestId] = uint64(block.timestamp);
        committerOf[market][requestId] = msg.sender;
        emit RequestCommitted(market, requestId, msg.sender, rank);
    }

    /// @dev The time limit for an answer with veto window `window` (exclusive).
    function _limit(address market, uint64 window) internal view returns (uint256) {
        uint256 end = uint256(_markets[market].deadline)
            + uint256(ITruthMarket(market).invalidationBuffer());
        uint256 need = uint256(window) + SETTLE_MARGIN;
        return end > need ? end - need : 0;
    }

    /// @dev Past the deadline, and an answer now could settle SETTLE_MARGIN before the
    ///      timeout.
    function _requireAnswerable(address market, uint64 window) internal view {
        require(!ITruthMarket(market).isSettled(), MarketAlreadySettled());
        require(block.timestamp >= _markets[market].deadline, ResolutionTooEarly());
        require(block.timestamp < _limit(market, window), DeadlinePassed());
    }

    // ─── The bell ──────────────────────────────────────────────────

    /// @dev The bell mode of this profile: each market chooses.
    function _bellMode() internal pure virtual returns (uint8) {
        return BELL_CHOSEN;
    }

    /// @notice Ring the bell with an IMD request (bell envelope) before the deadline.
    ///         Its answer settles the market only if it is 1 (YES) and signed before
    ///         the deadline. Anyone, at any time.
    function ringBell(address market, bytes32 requestId) external {
        require(requestId != bytes32(0), WrongRequest());
        require(rungAt[market][requestId] == 0, RequestAlreadyCommitted());
        require(_markets[market].phase == ACTIVE, NotCommittable());
        ITruthMarket truth = ITruthMarket(market);
        require(
            bellOn[market] && !truth.isSettled() && block.timestamp >= truth.startTime()
                && block.timestamp < _markets[market].deadline,
            BellClosed()
        );
        rungAt[market][requestId] = uint64(block.timestamp);
        ringerOf[market][requestId] = msg.sender;
        emit BellRung(market, requestId, msg.sender);
    }

    /// @notice The bell that settled the market: its ringer and request. Zero unless this
    ///         adjudicator settled the market YES with a bell answer.
    function bellWinner(address market)
        external
        view
        returns (address ringer, bytes32 requestId)
    {
        MarketState storage st = _markets[market];
        requestId = bellAnswerOf[market];
        if (requestId == bytes32(0) || st.phase != SETTLED || st.outcome != OUTCOME_YES) {
            return (address(0), bytes32(0));
        }
        ringer = ringerOf[market][requestId];
    }

    // ─── 2. Anyone relays a committed or rung answer ───────────────

    /// @notice Relay IMD's signed certificate (abi.encode(Certificate, bytes signature)).
    ///         Anyone may call it. A certificate with the bell envelope: a rung request,
    ///         answer 1, signed before the deadline. Otherwise: a committed request,
    ///         after the deadline. In a veto window, a committed answer replaces a bell
    ///         answer or the answer of a later commit.
    function relayCommitted(address market, bytes calldata proof) external {
        (IMDAttestation.Certificate memory cert, bytes32 digest) = _verified(proof);
        bytes32 id = cert.requestId;
        require(!spent[market][id], RequestSpent());
        bytes32 bellHash = bellQuestionHashOf[market];
        bool bell = bellHash != bytes32(0) && cert.questionHash == bellHash;
        uint32 rank;
        uint32 previousRank;
        if (bell) _checkBellRelay(market, cert);
        else (rank, previousRank) = _checkCommittedRelay(market, cert);
        uint8 outcome = _checkCertificate(
            market, cert, bell ? bellHash : semanticBindings[market].questionHash
        );
        uint256 answer = abi.decode(cert.answer, (uint256));
        require(!bell || answer == OUTCOME_YES, BellNeedsYes());
        spent[market][id] = true;
        if (_markets[market].phase == ATTESTED) {
            // A replacement: back to LIVE on the core, then the better answer is proposed.
            _clearAnswer(market);
            ITruthMarket(market).veto();
            emit AnswerReplaced(market, id, rank, previousRank);
        }
        _recordAnswer(market, answer);
        bellAnswerOf[market] = bell ? id : bytes32(0);
        answerRankOf[market] = rank;
        _attest(market, outcome, digest, bell ? BELL_VETO_PERIOD : uint64(vetoPeriod));
    }

    /// @dev A bell answer: the market is ACTIVE, the request was rung, and IMD signed
    ///      it after the ring and before the deadline.
    function _checkBellRelay(address market, IMDAttestation.Certificate memory cert)
        internal
        view
    {
        MarketState storage st = _markets[market];
        require(st.phase == ACTIVE, InvalidPhase(ACTIVE, st.phase));
        uint64 rung = rungAt[market][cert.requestId];
        require(rung != 0, WrongRequest());
        require(cert.issuedAt > rung, AnsweredBeforeCommit());
        require(cert.issuedAt < st.deadline, BellAnsweredLate());
        require(!ITruthMarket(market).isSettled(), MarketAlreadySettled());
        require(block.timestamp < _limit(market, BELL_VETO_PERIOD), DeadlinePassed());
    }

    /// @dev A committed answer: the request was committed and IMD signed it after the
    ///      commit. The market is ACTIVE, or in the veto window of a bell answer or of
    ///      the answer of a later commit.
    function _checkCommittedRelay(address market, IMDAttestation.Certificate memory cert)
        internal
        view
        returns (uint32 rank, uint32 previousRank)
    {
        MarketState storage st = _markets[market];
        rank = commitRank[market][cert.requestId];
        require(rank != 0, WrongRequest());
        require(
            cert.issuedAt > committedAt[market][cert.requestId], AnsweredBeforeCommit()
        );
        if (st.phase == ATTESTED) {
            require(block.timestamp < st.vetoEndsAt, VetoWindowClosed());
            previousRank = answerRankOf[market];
            require(previousRank == 0 || rank < previousRank, NotBetterAnswer());
        } else {
            require(st.phase == ACTIVE, InvalidPhase(ACTIVE, st.phase));
        }
        _requireAnswerable(market, uint64(vetoPeriod));
    }

    /// @dev A subclass may keep more of an answer (TwoSidesIMDAdjudicatorV3: the reason).
    function _recordAnswer(address market, uint256 answer) internal virtual {}

    /// @dev A veto or a replacement clears what _recordAnswer kept.
    function _clearAnswer(address market) internal virtual {}

    /// @dev The certificate in proof and its digest, if IMD's key signed it.
    function _verified(bytes calldata proof)
        internal
        view
        returns (IMDAttestation.Certificate memory cert, bytes32 digest)
    {
        bytes memory signature;
        (cert, signature) = abi.decode(proof, (IMDAttestation.Certificate, bytes));
        digest = keccak256(
            abi.encodePacked(
                hex"1901", _domainSeparator(), IMDAttestation.structHash(cert)
            )
        );
        require(_recover(digest, signature) == attester, InvalidCertificate());
    }

    /// @dev The market takes the outcome (ACTIVE → ATTESTED) and the veto window opens.
    function _attest(address market, uint8 outcome, bytes32 digest, uint64 window)
        internal
    {
        MarketState storage st = _markets[market];
        st.phase = ATTESTED;
        st.outcome = outcome;
        st.dataHash = digest;
        st.vetoEndsAt = uint64(block.timestamp) + window;
        ITruthMarket(market).resolve(outcome);
        ITruthMarket(market).attest();
        emit OutcomeProposed(market, outcome, digest);
        emit AttestationVerified(market, 0);
    }

    /// @dev The question, source context, panel and validity checks of sooth-factory's
    ///      IMDAdjudicator, with this market's panel and quorum and the given envelope.
    function _checkCertificate(
        address market,
        IMDAttestation.Certificate memory cert,
        bytes32 questionHash
    ) internal view returns (uint8) {
        SemanticBinding storage b = semanticBindings[market];
        require(
            cert.questionHash == questionHash && cert.chainId == b.sourceChainId
                && cert.fromBlock == b.fromBlock && cert.toBlock == b.toBlock
                && cert.blockHash != bytes32(0) && cert.answerType == ANSWER_UINT256
                && cert.answer.length == 32 && cert.panelSize == b.panelSize
                && cert.quorum == b.quorum && cert.agreed >= b.quorum
                && cert.agreed <= b.panelSize && cert.issuedAt <= block.timestamp
                && cert.expiresAt > block.timestamp
                && cert.expiresAt - cert.issuedAt <= maxValidity,
            InvalidCertificate()
        );
        return _outcomeOf(abi.decode(cert.answer, (uint256)));
    }

    /// @dev The market outcome of an IMD answer: 0 NO, 1 YES, 2 INVALID.
    function _outcomeOf(uint256 answer) internal pure virtual returns (uint8) {
        require(answer <= OUTCOME_INVALID, InvalidCertificate());
        return uint8(answer);
    }

    function _domainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)
            )
        );
    }

    /// @dev 65-byte (r, s, v) only, low s, v 27 or 28. Returns 0 on a bad signature.
    function _recover(bytes32 digest, bytes memory sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(sig, 0x20))
            s := mload(add(sig, 0x40))
            v := byte(0, mload(add(sig, 0x60)))
        }
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) return address(0);
        return ecrecover(digest, v, r, s);
    }

    /// @notice Disabled: the only way to propose is relayCommitted (anyone, one call).
    function resolve(address, uint8, bytes32) external pure {
        revert UseRelayCommitted();
    }

    /// @notice Disabled: relayCommitted attests in the same call.
    function attest(address, bytes calldata) external pure {
        revert UseRelayCommitted();
    }

    // ─── 3. Settle, 4. Veto ────────────────────────────────────────
    // TruthMarket itself refuses both at or after deadline + invalidationBuffer.

    function settle(address market) external {
        MarketState storage st = _markets[market];
        require(st.phase == ATTESTED, InvalidPhase(ATTESTED, st.phase));
        require(block.timestamp >= st.vetoEndsAt, VetoWindowActive());
        st.phase = SETTLED;
        ITruthMarket(market).settle();
        emit MarketSettled(market, st.outcome);
    }

    /// @notice The guardian rejects the attested answer in the veto window. A bell
    ///         answer: the market goes back to ACTIVE. A committed answer: final; the
    ///         market ends INVALID at its timeout. Prefer disputeAnswer: a relay can
    ///         replace the answer just before this call lands.
    function dispute(address market) external {
        _dispute(market);
    }

    /// @notice dispute(market), but only if the attested answer is still the one the
    ///         guardian checked (dataHash: its certificate digest, getMarketState).
    ///         Without it, someone who sees the veto coming could relay an earlier
    ///         committed answer first, and the veto would hit that answer instead.
    function disputeAnswer(address market, bytes32 dataHash) external {
        require(_markets[market].dataHash == dataHash, AnswerChanged());
        _dispute(market);
    }

    function _dispute(address market) internal {
        require(isGuardian(msg.sender), NotGuardian());
        MarketState storage st = _markets[market];
        require(st.phase == ATTESTED, InvalidPhase(ATTESTED, st.phase));
        require(block.timestamp < st.vetoEndsAt, VetoWindowClosed());
        uint8 previous = st.outcome;
        bool bell = bellAnswerOf[market] != bytes32(0);
        bool soft = _softVeto(market);
        st.phase = soft ? ACTIVE : DISPUTED;
        st.outcome = 0;
        if (soft) {
            // Back to ACTIVE: no answer is attested. A final veto keeps the vetoed answer's record.
            st.dataHash = bytes32(0);
            st.vetoEndsAt = 0;
        }
        if (bell) bellAnswerOf[market] = bytes32(0);
        _clearAnswer(market);
        ITruthMarket(market).veto();
        emit MarketDisputed(market, previous);
        if (bell) emit BellAnswerVetoed(market);
    }

    /// @dev Does a veto of the attested answer send the market back to ACTIVE (true)
    ///      or end it (false)? Here: only a bell answer goes back. Virtual: a subclass
    ///      may send more answers back.
    function _softVeto(address market) internal view virtual returns (bool) {
        return bellAnswerOf[market] != bytes32(0);
    }

    // ─── Queries ───────────────────────────────────────────────────

    function canSettle(address market) external view returns (bool) {
        ITruthMarket truth = ITruthMarket(market);
        MarketState storage st = _markets[market];
        return st.phase == ATTESTED && block.timestamp >= st.vetoEndsAt
            && !truth.isSettled()
            && block.timestamp
                < uint256(truth.deadline()) + uint256(truth.invalidationBuffer());
    }

    function getPhase(address market) external view returns (uint8) {
        return _markets[market].phase;
    }

    function getOutcome(address market) external view returns (uint8) {
        return _markets[market].outcome;
    }

    function getMarketState(address market) external view returns (MarketState memory) {
        return _markets[market];
    }
}
