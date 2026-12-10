// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";
import {IMDEnvelope} from "src/adjudicators/IMDEnvelope.sol";

/**
 * @title SeerIMDAdjudicator
 * @notice A market settles on one IMD oracle answer that its resolver committed to
 *         before IMD signed it. Profile "imd-sqf-commit".
 *
 *  Each market's resolver is its creator. So anyone the node lets create a market
 *  can also resolve it: no shared operator key is needed.
 *
 *  The market creator chooses the IMD panel size and quorum for each market, at
 *  creation, within IMD's own limits. They never change after that, and a certificate
 *  counts only if IMD signed it with exactly those numbers.
 *
 *  It is standalone and has only Seer's flow. The certificate format, the SQF
 *  binding and the certificate checks are the same as sooth-factory's
 *  IMDAdjudicator (IMDAttestation and IMDSemanticBinding are its unmodified files).
 *  All settings are immutable, so the profile is frozen from deployment and the
 *  code hash commits to all of them. There is no owner. KolIMDAdjudicator (KOL
 *  markets) narrows the resolver, the panel and who may commit, through the
 *  _validResolver, _validPanel and _mayCommit hooks; everything else is shared.
 *
 *   1. commitRequest   After the deadline the market's creator names the IMD request this
 *                      market accepts, before IMD signs it.
 *   2. relayCommitted  Anyone relays IMD's signed certificate for a committed
 *                      request. It must be issued after that commit. The market
 *                      takes the certificate's answer (ACTIVE → ATTESTED). This is
 *                      the only way to propose, so a resolver cannot hold back an
 *                      answer it does not like.
 *   3. settle          Anyone, after the veto window (ATTESTED → SETTLED).
 *   4. dispute         The guardian may veto in the window (ATTESTED → DISPUTED).
 *                      That is final: the market ends INVALID at its timeout.
 *   5. allowRetry      If IMD gives no answer, the guardian may allow one more
 *                      commit, RETRY_DELAY after the first, while nothing is
 *                      attested. The first request stays valid. At most MAX_COMMITS.
 *
 *  The bell (an early YES), on a market that chose it at creation (bellOn):
 *   - A market chooses the bell in its config, and it never changes. It suits a
 *     question whose YES, once it happens, stays true ("Will X happen by D?"), not
 *     one about a value at the deadline.
 *   - Before the deadline, anyone may ring the bell at any time: it commits an IMD
 *     request, as commitRequest does after the deadline. The caller pays IMD for that
 *     request, so there is no wait between rings.
 *   - A bell request settles the market only with answer 1 (YES). Any other answer is
 *     refused and the market stays open: YES may still happen before the deadline.
 *   - A bell answer has a longer veto window, BELL_VETO_PERIOD, so the guardian has
 *     time to check an early YES.
 *   - The guardian's veto of a bell answer puts the market back to ACTIVE: the bell
 *     may ring again, and on node A's core trading opens again. A core that keeps
 *     trading closed after any resolve attempt (sooth-factory 0.1.1) would keep it
 *     closed. A veto of an answer to a request committed after the deadline is final.
 *   - IMD's envelope says the question may be asked before its deadline (TIMING):
 *     then the panel returns 1 only if the YES condition is already met and nothing
 *     before the deadline can change it.
 *
 *  Trust left:
 *   - Before IMD signs, a market's resolver (its creator) could watch the members'
 *     answers of several paid requests and commit one of them. Every request is
 *     public on IMD's intake chain, and the window is the minutes before IMD signs.
 *   - committedAt is block time and issuedAt is IMD's clock. If IMD's clock runs
 *     ahead of block time, that difference widens the window above.
 *   - The guardian can turn an attested answer into INVALID (a veto).
 *   - A bell caller could pay several requests and ring with the one whose members
 *     answer YES before IMD signs, as a resolver can after the deadline. The guardian's
 *     veto is the check: it puts the market back to ACTIVE.
 *   - The guardian could veto a correct early YES again and again until the
 *     deadline. It can only delay the market: after the deadline the creator's
 *     request settles it, and that veto is final.
 *   - Request ids are public once IMD admits them. Anyone may ring with another's
 *     request id before its payer does: the ring then counts as theirs (ringerOf).
 *     A creator's own request, paid before the deadline, could be rung the same way;
 *     then it counts only as a bell request, and the creator commits another.
 *   - The core market records every resolve attempt. After a vetoed bell answer, no
 *     one can add liquidity to that market again. LPs keep their positions.
 */
contract SeerIMDAdjudicator is IAdjudicator {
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

    /// @notice Requests one market may commit: the first and one retry.
    uint8 public constant MAX_COMMITS = 2;
    /// @notice A retry opens this long after the first commit. IMD's slowest public
    ///         answer so far took 20.6 hours; a certificate is valid for at most a day.
    uint64 public constant RETRY_DELAY = 1 days;
    /// @notice One signature, by `attester`.
    uint16 public constant attesterThreshold = 1;
    bool public constant override profileFrozen = true;
    /// @notice Panel limits for a market: what IMD's oracle.request accepts (panel 2
    ///         to 100, quorum 2 to the panel). Any combination in that range is
    ///         allowed. With a quorum of half the panel or less, two answers can both
    ///         reach it; IMD then decides which one it signs.
    uint16 public constant MIN_PANEL_SIZE = 2;
    uint16 public constant MAX_PANEL_SIZE = 100;
    uint16 public constant MIN_QUORUM = 2;
    /// @notice The veto window of a bell answer (an early YES).
    uint64 public constant BELL_VETO_PERIOD = 1 days;
    /// @dev Bell modes of a profile: off, on for every market, or each market chooses.
    uint8 internal constant BELL_OFF = 0;
    uint8 internal constant BELL_ALWAYS = 1;
    uint8 internal constant BELL_CHOSEN = 2;

    address public immutable override marketFactory;
    uint48 public immutable override vetoPeriod;
    address public immutable override resolutionRecipient;
    /// @notice May veto and allow a retry. Zero means no guardian.
    address public immutable guardian;
    /// @notice IMD's oracle signing key.
    address public immutable attester;
    uint64 public immutable maxValidity;

    struct SemanticBinding {
        bytes32 questionHash;
        uint64 sourceChainId;
        uint64 fromBlock;
        uint64 toBlock;
        uint16 panelSize; // IMD panel for this market, fixed at creation
        uint16 quorum; // identical answers IMD needs to sign, fixed at creation
    }

    struct Commitment {
        bytes32 requestId; // the latest committed IMD request id, as in the certificate
        uint64 committedAt; // block time of the latest commit
        uint8 commits; // how many requests this market has committed
        bool retryAllowed; // the guardian allowed one more commit
    }

    mapping(address => MarketState) internal _markets;
    mapping(address => SemanticBinding) public semanticBindings;
    mapping(address => Commitment) public commitments;
    /// @notice Block time each committed request was committed at (0 = not committed).
    mapping(address market => mapping(bytes32 requestId => uint64)) public committedAt;
    /// @notice Does this market have the bell? Fixed at creation.
    mapping(address => bool) public bellOn;
    /// @notice Requests committed by a ring of the bell.
    mapping(address market => mapping(bytes32 requestId => bool)) public isBell;
    /// @notice A request whose answer a market took. After a veto its answer cannot be relayed again.
    mapping(address market => mapping(bytes32 requestId => bool)) public spent;
    /// @notice Who rang each bell request.
    mapping(address market => mapping(bytes32 requestId => address)) public ringerOf;
    /// @notice The bell request whose answer the market took (0: none, or not a bell answer).
    ///         A veto of that answer clears it.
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
    event RequestCommitted(address indexed market, bytes32 indexed requestId, uint8 attempt);
    event RetryAllowed(address indexed market, address indexed guardian);
    event BellRung(
        address indexed market, bytes32 indexed requestId, address indexed caller
    );
    event BellAnswerVetoed(address indexed market);

    error InvalidPolicy();
    error InvalidBinding();
    error InvalidCertificate();
    error MarketAlreadySettled();
    error ResolutionTooEarly();
    error RequestAlreadyCommitted();
    error WrongRequest();
    error AnsweredBeforeCommit();
    error NotCommittable();
    error RetryTooEarly();
    error UseRelayCommitted();
    error BellClosed();
    error BellNeedsYes();
    error RequestSpent();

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

    /// @notice The code hash holds every setting (they are immutables).
    function profileHash() external view virtual returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_IMD_COMMIT_PROFILE_V3", block.chainid, address(this), address(this).codehash
            )
        );
    }

    /// @notice The account that may commit this market's IMD request: its creator.
    function resolverOf(address market) external view returns (address) {
        return _markets[market].resolver;
    }

    function isGuardian(address account) public view returns (bool) {
        return account != address(0) && account == guardian;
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

    /// @dev The panels a market may choose: what IMD's oracle.request accepts.
    function _validPanel(uint16 panelSize, uint16 quorum) internal pure virtual returns (bool) {
        return panelSize >= MIN_PANEL_SIZE && panelSize <= MAX_PANEL_SIZE && quorum >= MIN_QUORUM
            && quorum <= panelSize;
    }

    /// @dev Who may commit a request for `market` now: its resolver.
    function _mayCommit(address market, address account) internal view virtual returns (bool) {
        return account == _markets[market].resolver && account != address(0);
    }

    // ─── Configure ─────────────────────────────────────────────────

    /// @dev The resolver in the config must be the market's creator.
    ///      config is abi.encode(resolver, deadline, abi.encode(string sqf,
    ///      uint64 sourceChainId, uint64 fromBlock, uint64 toBlock, uint16 panelSize,
    ///      uint16 quorum)).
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
        _bind(market, truth, typeConfig);
        emit MarketConfigured(market, resolver_, deadline);
    }

    /// @dev The market's question is the exact SQF; IMD is asked the envelope built from it.
    ///      With BELL_CHOSEN, typeConfig ends with bool bell (the market's choice).
    function _bind(address market, ITruthMarket truth, bytes memory typeConfig) internal {
        string memory sqf;
        uint64 sourceChainId;
        uint64 fromBlock;
        uint64 toBlock;
        uint16 panelSize;
        uint16 quorum;
        uint8 mode = _bellMode();
        bool bell = mode == BELL_ALWAYS;
        if (mode == BELL_CHOSEN) {
            (sqf, sourceChainId, fromBlock, toBlock, panelSize, quorum, bell) = abi.decode(
                typeConfig, (string, uint64, uint64, uint64, uint16, uint16, bool)
            );
        } else {
            (sqf, sourceChainId, fromBlock, toBlock, panelSize, quorum) =
                abi.decode(typeConfig, (string, uint64, uint64, uint64, uint16, uint16));
        }
        bellOn[market] = bell;
        bytes32 sqfHash = keccak256(bytes(sqf));
        require(
            sqfHash == truth.questionHash() && _validPanel(panelSize, quorum), InvalidBinding()
        );
        bytes32 questionHash = _questionHash(sqf, sourceChainId, fromBlock, toBlock);
        semanticBindings[market] = SemanticBinding(
            questionHash, sourceChainId, fromBlock, toBlock, panelSize, quorum
        );
        emit SemanticBindingConfigured(
            market, sqfHash, questionHash, sourceChainId, fromBlock, toBlock, panelSize, quorum
        );
    }

    /// @notice The envelope's outcomes text: IMDSemanticBinding's (0 NO, 1 YES, 2 INVALID).
    function outcomesText() public pure virtual returns (string memory) {
        return IMDSemanticBinding.OUTCOMES;
    }

    /// @notice The envelope's timing text: the bell asks before the deadline.
    function timingText() public pure virtual returns (string memory) {
        return "Preserve the original SQF observation period, data cutoff, timezone, and resolution conditions exactly. This question may be asked before its deadline: then return 1 only if the YES condition is already met and nothing that can still happen before the deadline can change it, and 0 otherwise. After the deadline, apply the full rules. Do not substitute the source block window or request time for the original SQF timing.";
    }

    /// @dev The questionHash IMD signs: the envelope of the exact SQF, with this
    ///      profile's outcomes and timing texts.
    function _questionHash(string memory sqf, uint64 sourceChainId, uint64 fromBlock, uint64 toBlock)
        internal
        pure
        returns (bytes32)
    {
        return IMDEnvelope.questionHash(
            sqf, sourceChainId, fromBlock, toBlock, outcomesText(), timingText()
        );
    }

    // ─── 1. Commit ─────────────────────────────────────────────────

    /// @notice Name an IMD request this market accepts. The market's resolver (its
    ///         creator) only, after the deadline, while nothing is attested and
    ///         nothing was vetoed.
    function commitRequest(address market, bytes32 requestId) external {
        require(_mayCommit(market, msg.sender), NotResolver());
        require(requestId != bytes32(0), WrongRequest());
        require(committedAt[market][requestId] == 0, RequestAlreadyCommitted());
        require(_markets[market].phase == ACTIVE, NotCommittable());
        _requireAnswerable(market);
        Commitment storage cm = commitments[market];
        require(
            cm.commits == 0 || (cm.retryAllowed && cm.commits < MAX_COMMITS),
            RequestAlreadyCommitted()
        );
        cm.requestId = requestId;
        cm.committedAt = uint64(block.timestamp);
        cm.retryAllowed = false;
        committedAt[market][requestId] = uint64(block.timestamp);
        unchecked {
            ++cm.commits;
        }
        emit RequestCommitted(market, requestId, cm.commits);
    }

    /// @notice The guardian confirms IMD gave no answer for the committed request
    ///         and allows one new commit, RETRY_DELAY after the commit.
    function allowRetry(address market) external {
        require(isGuardian(msg.sender), NotGuardian());
        require(_markets[market].phase == ACTIVE, NotCommittable());
        _requireAnswerable(market);
        Commitment storage cm = commitments[market];
        require(
            cm.commits != 0 && cm.commits < MAX_COMMITS && !cm.retryAllowed, NotCommittable()
        );
        require(block.timestamp >= uint256(cm.committedAt) + RETRY_DELAY, RetryTooEarly());
        cm.retryAllowed = true;
        emit RetryAllowed(market, msg.sender);
    }

    /// @dev Past the deadline, and an answer now could still settle before
    ///      invalidation opens. Callers check the phase is ACTIVE (configured,
    ///      nothing attested, no veto).
    function _requireAnswerable(address market) internal view {
        ITruthMarket truth = ITruthMarket(market);
        require(!truth.isSettled(), MarketAlreadySettled());
        uint256 deadline = truth.deadline();
        require(block.timestamp >= deadline, ResolutionTooEarly());
        require(
            block.timestamp + uint256(vetoPeriod) < deadline + uint256(truth.invalidationBuffer()),
            DeadlinePassed()
        );
    }

    // ─── The bell ──────────────────────────────────────────────────

    /// @dev The bell mode of this profile: each market chooses. TwoSidesIMDAdjudicator
    ///      has it on every market; KolIMDAdjudicator has it off.
    function _bellMode() internal pure virtual returns (uint8) {
        return BELL_CHOSEN;
    }

    /// @notice Commit an IMD request before the deadline, on a market with the bell. Its
    ///         answer settles the market only if it is 1 (YES). Anyone, at any time.
    function ringBell(address market, bytes32 requestId) external {
        require(requestId != bytes32(0), WrongRequest());
        require(committedAt[market][requestId] == 0, RequestAlreadyCommitted());
        require(_markets[market].phase == ACTIVE, NotCommittable());
        ITruthMarket truth = ITruthMarket(market);
        require(
            bellOn[market] && !truth.isSettled() && block.timestamp >= truth.startTime()
                && block.timestamp < truth.deadline(),
            BellClosed()
        );
        committedAt[market][requestId] = uint64(block.timestamp);
        isBell[market][requestId] = true;
        ringerOf[market][requestId] = msg.sender;
        emit BellRung(market, requestId, msg.sender);
    }

    /// @notice The bell that settled the market: its ringer and request. Zero unless this
    ///         adjudicator settled the market YES with a bell answer.
    function bellWinner(address market) external view returns (address ringer, bytes32 requestId) {
        MarketState storage st = _markets[market];
        requestId = bellAnswerOf[market];
        if (requestId == bytes32(0) || st.phase != SETTLED || st.outcome != OUTCOME_YES) {
            return (address(0), bytes32(0));
        }
        ringer = ringerOf[market][requestId];
    }

    /// @dev A bell answer may settle before the deadline too, while the market can still
    ///      settle (after its longer veto window) before invalidation opens.
    function _requireBellAnswerable(address market) internal view {
        ITruthMarket truth = ITruthMarket(market);
        require(!truth.isSettled(), MarketAlreadySettled());
        require(
            block.timestamp + uint256(BELL_VETO_PERIOD)
                < uint256(truth.deadline()) + uint256(truth.invalidationBuffer()),
            DeadlinePassed()
        );
    }

    // ─── 2. Anyone relays a committed or rung answer ───────────────

    /// @notice Relay IMD's signed certificate (abi.encode(Certificate, bytes signature))
    ///         for a committed or rung request. Anyone may call it. A bell answer counts
    ///         only if it is 1 (YES), before or after the deadline. A committed request's
    ///         answer counts after the deadline.
    function relayCommitted(address market, bytes calldata proof) external {
        uint8 phase = _markets[market].phase;
        require(phase == ACTIVE, InvalidPhase(ACTIVE, phase));
        (IMDAttestation.Certificate memory cert, bytes32 digest) = _verified(proof);
        uint64 at = committedAt[market][cert.requestId];
        require(at != 0, WrongRequest());
        require(cert.issuedAt > at, AnsweredBeforeCommit());
        require(!spent[market][cert.requestId], RequestSpent());
        spent[market][cert.requestId] = true;
        bool bell = isBell[market][cert.requestId];
        if (bell) _requireBellAnswerable(market);
        else _requireAnswerable(market);
        uint8 outcome = _checkCertificate(market, cert);
        uint256 answer = abi.decode(cert.answer, (uint256));
        require(!bell || answer == OUTCOME_YES, BellNeedsYes());
        _recordAnswer(market, answer);
        bellAnswerOf[market] = bell ? cert.requestId : bytes32(0);
        _attest(market, outcome, digest, bell ? BELL_VETO_PERIOD : uint64(vetoPeriod));
    }

    /// @dev A subclass may keep more of an answer (TwoSidesIMDAdjudicator: the reason).
    function _recordAnswer(address market, uint256 answer) internal virtual {}

    /// @dev A veto clears what _recordAnswer kept.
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
            abi.encodePacked(hex"1901", _domainSeparator(), IMDAttestation.structHash(cert))
        );
        require(_recover(digest, signature) == attester, InvalidCertificate());
    }

    /// @dev The market takes the outcome (ACTIVE → ATTESTED) and the veto window opens.
    function _attest(address market, uint8 outcome, bytes32 digest, uint64 window) internal {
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
    ///      IMDAdjudicator, with this market's panel and quorum. A bell answer may be
    ///      issued before the deadline; any other is after a commit, which is after it.
    function _checkCertificate(address market, IMDAttestation.Certificate memory cert)
        internal
        view
        returns (uint8)
    {
        SemanticBinding storage b = semanticBindings[market];
        require(
            cert.questionHash == b.questionHash && cert.chainId == b.sourceChainId
                && cert.fromBlock == b.fromBlock && cert.toBlock == b.toBlock
                && cert.blockHash != bytes32(0) && cert.answerType == ANSWER_UINT256
                && cert.answer.length == 32 && cert.panelSize == b.panelSize
                && cert.quorum == b.quorum && cert.agreed >= b.quorum
                && cert.agreed <= b.panelSize
                && cert.issuedAt <= block.timestamp && cert.expiresAt > block.timestamp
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
            abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this))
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
    ///         answer: the market goes back to ACTIVE (trading and the bell open again).
    ///         A committed answer: final. No answer, commit or retry is possible after
    ///         it, and the market ends INVALID at its timeout.
    function dispute(address market) external {
        require(isGuardian(msg.sender), NotGuardian());
        MarketState storage st = _markets[market];
        require(st.phase == ATTESTED, InvalidPhase(ATTESTED, st.phase));
        require(block.timestamp < st.vetoEndsAt, VetoWindowClosed());
        uint8 previous = st.outcome;
        bool bell = bellAnswerOf[market] != bytes32(0);
        st.phase = bell ? ACTIVE : DISPUTED;
        st.outcome = 0;
        if (bell) {
            // Back to ACTIVE: no answer is attested. A final veto keeps the vetoed answer's record.
            st.dataHash = bytes32(0);
            st.vetoEndsAt = 0;
            bellAnswerOf[market] = bytes32(0);
        }
        _clearAnswer(market);
        ITruthMarket(market).veto();
        emit MarketDisputed(market, previous);
        if (bell) emit BellAnswerVetoed(market);
    }

    // ─── Queries ───────────────────────────────────────────────────

    function canSettle(address market) external view returns (bool) {
        ITruthMarket truth = ITruthMarket(market);
        MarketState storage st = _markets[market];
        return st.phase == ATTESTED && block.timestamp >= st.vetoEndsAt && !truth.isSettled()
            && block.timestamp < uint256(truth.deadline()) + uint256(truth.invalidationBuffer());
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
