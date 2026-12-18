// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";

/**
 * @title KolIMDAdjudicatorV3_1
 * @notice KolIMDAdjudicatorV3 with Two sides: an X-post market may ask one question
 *         judged by two groups of outlets. Profile "imd-sqf-commit-kol", version 3.1.
 *         KolIMDAdjudicatorV3 and the live KolIMDAdjudicator stay unchanged for their
 *         markets.
 *
 *  The same rules as KolIMDAdjudicatorV3:
 *   - The resolver of every market is one independent operator, fixed at
 *     deployment. A market's config must name it. The post's author creates the
 *     market but has no role in its answer.
 *   - The operator alone may commit during OPERATOR_WINDOW after the deadline; then
 *     anyone may (the public fallback). The operator may commit at any time after
 *     the deadline.
 *   - Every market's IMD panel is PANEL_SIZE agents with QUORUM identical answers.
 *   - No bell: a market is answered after its deadline only.
 *
 *  Added in 3.1: Two sides. A market whose SQF rule starts "TWO SIDES:" names two
 *  sides, each a group of outlets. IMD answers:
 *     both sides confirm   1   YES
 *     only one confirms    3   INVALID, reason SPLIT (every share pays 50¢)
 *     neither confirms     0   NO
 *  One outcomes text covers both kinds of market: it allows answer 3 only when the
 *  rules name two sides. The contract does not read the SQF, so it maps answer 3 to
 *  INVALID on every market. On a one-side market that is the same ending as answer 2
 *  (INVALID): a panel that wrongly answers 3 there can do no more than one that
 *  wrongly answers 2. reasonOf keeps SPLIT for the pages.
 *
 *  The operator, like every setting, is immutable, so the code hash and
 *  profileHash commit to it. There is no owner. F-48: deploy with a fresh operator
 *  key, not the live KolIMDAdjudicator's operator.
 *
 *  Trust left, on top of SeerIMDAdjudicatorV4's:
 *   - During its window the operator could watch the members' answers of several
 *     paid requests and commit the one it likes first. After the window anyone can.
 */
contract KolIMDAdjudicatorV3_1 is SeerIMDAdjudicatorV4 {
    /// @notice Only the operator may commit for this long after the deadline.
    uint64 public constant OPERATOR_WINDOW = 1 hours;
    /// @notice The IMD panel of every market: agents, and identical answers IMD needs.
    uint16 public constant PANEL_SIZE = 5;
    uint16 public constant QUORUM = 3;
    /// @notice The IMD answer for a split: only one side confirms.
    uint256 public constant ANSWER_SPLIT = 3;
    /// @notice Why a market's outcome is INVALID: no reason, or a split.
    uint8 public constant REASON_NONE = 0;
    uint8 public constant REASON_SPLIT = 1;

    /// @notice The independent operator: every market's resolver.
    address public immutable operator;
    /// @notice The reason of the attested outcome: REASON_SPLIT when only one side confirmed.
    mapping(address => uint8) public reasonOf;

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_,
        address operator_
    )
        SeerIMDAdjudicatorV4(
            marketFactory_,
            vetoPeriod_,
            guardian_,
            resolutionRecipient_,
            attester_,
            maxValidity_
        )
    {
        // An operator that is also the guardian could commit and then veto.
        require(operator_ != address(0) && operator_ != guardian_, InvalidPolicy());
        operator = operator_;
    }

    function adjudicatorType() external pure override returns (string memory) {
        return "imd-sqf-commit-kol";
    }

    function version() external pure override returns (uint8) {
        return 3;
    }

    /// @notice The minor version: 3.1 adds Two sides.
    function minorVersion() external pure returns (uint8) {
        return 1;
    }

    /// @notice The code hash holds every setting, the operator included.
    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_KOL_IMD_COMMIT_PROFILE_V3_1",
                block.chainid,
                address(this),
                address(this).codehash
            )
        );
    }

    /// @notice The envelope's outcomes text: YES/NO markets and Two sides markets.
    function outcomesText() public pure override returns (string memory) {
        return "Apply the original SQF rules and sources in full. Return 0 for NO, 1 for YES, or 2 only when the original rules explicitly require INVALID. Only when the rules start with TWO SIDES and name two sides, each a group of outlets: return 1 when both sides confirm, 3 when exactly one side confirms, and 0 when neither side confirms. Never return 3 for any other question. Unless the original rules explicitly prescribe an outcome for that condition, missing evidence, timeout, disagreement, or inability to answer is not an outcome; report inability instead of guessing.";
    }

    /// @dev KOL markets have no bell.
    function _bellMode() internal pure override returns (uint8) {
        return BELL_OFF;
    }

    /// @dev Every market names the operator, never its creator.
    function _validResolver(ITruthMarket, address resolver_)
        internal
        view
        override
        returns (bool)
    {
        return resolver_ == operator;
    }

    function _validPanel(uint16 panelSize, uint16 quorum)
        internal
        pure
        override
        returns (bool)
    {
        return panelSize == PANEL_SIZE && quorum == QUORUM;
    }

    function _resolverWindow() internal pure override returns (uint64) {
        return OPERATOR_WINDOW;
    }

    /// @dev Answer 3 (split) is INVALID; the reason is kept in reasonOf.
    function _outcomeOf(uint256 answer) internal pure override returns (uint8) {
        if (answer == ANSWER_SPLIT) return OUTCOME_INVALID;
        require(answer <= OUTCOME_INVALID, InvalidCertificate());
        return uint8(answer);
    }

    function _recordAnswer(address market, uint256 answer) internal override {
        reasonOf[market] = answer == ANSWER_SPLIT ? REASON_SPLIT : REASON_NONE;
    }

    function _clearAnswer(address market) internal override {
        reasonOf[market] = REASON_NONE;
    }
}
