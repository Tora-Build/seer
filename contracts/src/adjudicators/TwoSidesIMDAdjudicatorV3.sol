// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";

/**
 * @title TwoSidesIMDAdjudicatorV3
 * @notice SeerIMDAdjudicatorV4 for "Two sides" markets. Profile
 *         "imd-sqf-commit-two-sides", V3. The live TwoSidesIMDAdjudicator stays
 *         unchanged for its markets.
 *         One question is judged by two groups of outlets (two sides). The market has
 *         three endings, with no change to the core market:
 *           both sides confirm   IMD answer 1   YES
 *           only one confirms    IMD answer 3   INVALID, reason SPLIT (every share pays 50¢)
 *           neither confirms     IMD answer 0   NO
 *         IMD answer 2 is INVALID with no reason: the panel could not judge it.
 *
 *  Everything else is SeerIMDAdjudicatorV4's, the bell included, on every market: a
 *  bell answer settles the market only with answer 1 (both sides confirm), signed
 *  before the deadline.
 *
 *  IMD's envelopes: the outcomes text names answer 3. A committed request uses the
 *  no-early-answer timing text; a bell request uses bellTimingText.
 */
contract TwoSidesIMDAdjudicatorV3 is SeerIMDAdjudicatorV4 {
    /// @notice The IMD answer for a split: only one side confirms.
    uint256 public constant ANSWER_SPLIT = 3;
    /// @notice Why a market's outcome is INVALID: no reason, or a split.
    uint8 public constant REASON_NONE = 0;
    uint8 public constant REASON_SPLIT = 1;

    /// @notice The reason of the attested outcome: REASON_SPLIT when only one side confirmed.
    mapping(address => uint8) public reasonOf;

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_
    )
        SeerIMDAdjudicatorV4(
            marketFactory_,
            vetoPeriod_,
            guardian_,
            resolutionRecipient_,
            attester_,
            maxValidity_
        )
    {}

    function adjudicatorType() external pure override returns (string memory) {
        return "imd-sqf-commit-two-sides";
    }

    function version() external pure override returns (uint8) {
        return 3;
    }

    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_TWO_SIDES_IMD_COMMIT_PROFILE_V3",
                block.chainid,
                address(this),
                address(this).codehash
            )
        );
    }

    /// @notice The envelope's outcomes text: the four answers.
    function outcomesText() public pure override returns (string memory) {
        return "Apply the original SQF rules and sources in full. The rules name two sides, each a group of outlets. Return 1 when both sides confirm, 3 when exactly one side confirms, 0 when neither side confirms, or 2 only when the original rules explicitly require INVALID. Unless the original rules explicitly prescribe an outcome for that condition, missing evidence, timeout, disagreement, or inability to answer is not an outcome; report inability instead of guessing.";
    }

    /// @notice The timing text of a bell request: it may be asked before the deadline.
    function bellTimingText() public pure override returns (string memory) {
        return "Preserve the original SQF observation period, data cutoff, timezone, and resolution conditions exactly. This question may be asked before its deadline: then return 1 only if both sides have already confirmed, and 0 otherwise. After the deadline, apply the full rules. Do not substitute the source block window or request time for the original SQF timing.";
    }

    /// @dev Every two-sides market has the bell (an early YES when both sides confirm).
    function _bellMode() internal pure override returns (uint8) {
        return BELL_ALWAYS;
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
