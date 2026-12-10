// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicator} from "src/adjudicators/SeerIMDAdjudicator.sol";
import {IMDSemanticBinding} from "src/adjudicators/IMDSemanticBinding.sol";

/**
 * @title KolIMDAdjudicator
 * @notice SeerIMDAdjudicator for KOL markets (markets bound to an X post). Profile
 *         "imd-sqf-commit-kol". The post's author creates the market but does not
 *         resolve it: the creator has no role here.
 *
 *  Only three rules differ from SeerIMDAdjudicator; the commit, relay, retry,
 *  veto, settle and certificate code is the same code:
 *   - The resolver of every market is one independent operator, fixed at
 *     deployment. A market's config must name it.
 *   - The operator alone may commit during OPERATOR_WINDOW after the deadline.
 *     From deadline + OPERATOR_WINDOW anyone may commit (the public fallback), so
 *     a market still resolves when the operator is absent. The guardian's one
 *     retry opens a day after a commit, so it is always public.
 *   - Every market's IMD panel is PANEL_SIZE agents with QUORUM identical answers.
 *   - No bell: a KOL market is answered after its deadline only, and IMD's envelope
 *     keeps IMDSemanticBinding's timing text (no early answer).
 *
 *  The operator, like every setting, is immutable, so the code hash and
 *  profileHash commit to it. There is no owner.
 *
 *  Trust left, on top of SeerIMDAdjudicator's:
 *   - During its window the operator could watch the members' answers of several
 *     paid requests and commit one of them, as a creator can on SeerIMDAdjudicator.
 *   - After the window the same is open to anyone: a public committer can pay
 *     several requests and commit the one it likes before IMD signs. It can also
 *     commit a request IMD will never sign for this market. That uses the commit:
 *     the guardian's retry recovers once, and a second such commit leaves the
 *     market to end INVALID at its timeout.
 */
contract KolIMDAdjudicator is SeerIMDAdjudicator {
    /// @notice Only the operator may commit for this long after the deadline.
    uint64 public constant OPERATOR_WINDOW = 1 hours;
    /// @notice The IMD panel of every market: agents, and identical answers IMD needs.
    uint16 public constant PANEL_SIZE = 5;
    uint16 public constant QUORUM = 3;

    /// @notice The independent operator: every market's resolver.
    address public immutable operator;

    constructor(
        address marketFactory_,
        uint48 vetoPeriod_,
        address guardian_,
        address resolutionRecipient_,
        address attester_,
        uint64 maxValidity_,
        address operator_
    )
        SeerIMDAdjudicator(
            marketFactory_, vetoPeriod_, guardian_, resolutionRecipient_, attester_, maxValidity_
        )
    {
        // An operator that is also the guardian could commit and then veto.
        require(operator_ != address(0) && operator_ != guardian_, InvalidPolicy());
        operator = operator_;
    }

    function adjudicatorType() external pure override returns (string memory) {
        return "imd-sqf-commit-kol";
    }

    /// @notice The code hash holds every setting, the operator included.
    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_KOL_IMD_COMMIT_PROFILE_V2",
                block.chainid,
                address(this),
                address(this).codehash
            )
        );
    }

    /// @dev Every market names the operator, never its creator.
    /// @dev KOL markets have no bell.
    function _bellMode() internal pure override returns (uint8) {
        return BELL_OFF;
    }

    /// @notice IMDSemanticBinding's timing text: no answer before the deadline.
    function timingText() public pure override returns (string memory) {
        return IMDSemanticBinding.TIMING;
    }

    function _validResolver(ITruthMarket, address resolver_) internal view override returns (bool) {
        return resolver_ == operator;
    }

    function _validPanel(uint16 panelSize, uint16 quorum) internal pure override returns (bool) {
        return panelSize == PANEL_SIZE && quorum == QUORUM;
    }

    /// @dev The operator, or anyone from deadline + OPERATOR_WINDOW.
    function _mayCommit(address market, address account) internal view override returns (bool) {
        return account == operator
            || block.timestamp >= uint256(_markets[market].deadline) + OPERATOR_WINDOW;
    }
}
