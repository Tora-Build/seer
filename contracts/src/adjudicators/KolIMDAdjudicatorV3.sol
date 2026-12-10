// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerIMDAdjudicatorV4} from "src/adjudicators/SeerIMDAdjudicatorV4.sol";

/**
 * @title KolIMDAdjudicatorV3
 * @notice SeerIMDAdjudicatorV4 for KOL markets (markets bound to an X post). Profile
 *         "imd-sqf-commit-kol", V3. The live KolIMDAdjudicator stays unchanged
 *         for its markets.
 *
 *  Only these rules differ from SeerIMDAdjudicatorV4:
 *   - The resolver of every market is one independent operator, fixed at
 *     deployment. A market's config must name it. The post's author creates the
 *     market but has no role in its answer.
 *   - The operator alone may commit during OPERATOR_WINDOW after the deadline; then
 *     anyone may (the public fallback). The operator may commit at any time after
 *     the deadline.
 *   - Every market's IMD panel is PANEL_SIZE agents with QUORUM identical answers.
 *   - No bell: a KOL market is answered after its deadline only.
 *
 *  What changed from the live KolIMDAdjudicator (F-0, F-137, F-113): commits have no limit, so a
 *  public commit of a junk request id uses up nothing. The earliest committed
 *  request that IMD answers wins, and the operator can always add its own request.
 *  There is no retry step. F-48: deploy this version with a fresh operator key, not
 *  the live contract's operator (script/DeployAuditAdjudicators.s.sol checks it).
 *
 *  The operator, like every setting, is immutable, so the code hash and
 *  profileHash commit to it. There is no owner.
 *
 *  Trust left, on top of SeerIMDAdjudicatorV4's:
 *   - During its window the operator could watch the members' answers of several
 *     paid requests and commit the one it likes first. After the window anyone can.
 */
contract KolIMDAdjudicatorV3 is SeerIMDAdjudicatorV4 {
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

    /// @notice The code hash holds every setting, the operator included.
    function profileHash() external view override returns (bytes32) {
        return keccak256(
            abi.encode(
                "SEER_KOL_IMD_COMMIT_PROFILE_V3",
                block.chainid,
                address(this),
                address(this).codehash
            )
        );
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
}
