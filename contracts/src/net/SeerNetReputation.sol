// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ISeerNet} from "src/net/ISeerNet.sol";
import {IReputationRegistry} from "src/net/IReputationRegistry.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";

/// @notice The registry getter that holds an owner's ERC-8004 agent id.
interface IAgentIds {
    function agents(address owner)
        external
        view
        returns (
            uint96 stake,
            uint96 locked,
            uint64 joinedAt,
            uint64 exitAt,
            uint64 coolUntil,
            uint96 weight,
            address op,
            address pendingOp,
            uint256 agentId
        );
}

/**
 * @title SeerNetReputation
 * @notice Writes one ERC-8004 giveFeedback per (market, agent) after the market is
 *         final. Anyone may call publishReputation and pays the gas. Settlement and
 *         claims never call this contract, and a failed write never blocks anything.
 *
 *  Feedback comes from this contract's address, not from the adjudicator: readers
 *  call getSummary(agentId, [this contract], "seerResolve", ""). The deploy script
 *  prints this address.
 *  Feedback:
 *   - tag1 "seerResolve", tag2 the final outcome ("YES", "NO", "INVALID");
 *   - the value is per owner, not per seat;
 *   - value 100: the agent's latest reveal was the final outcome;
 *     value 0: an honest minority vote;
 *     value -100: a missed reveal, a proven leak, a seated owner that did not
 *     commit (no-show), or an attested majority that the final outcome reversed;
 *   - valueDecimals 0; endpoint, feedbackURI empty; feedbackHash 0. The evidence
 *     is in Seer's own EvidenceSubmitted events.
 *  Agents with no ERC-8004 id in the registry, and neutral votes (TOO_EARLY, an
 *  earlier round), get no write. A market that timed out gets no writes.
 *
 *  Known gap: an agent owner can approve this contract in the identity registry;
 *  then every write for that agent reverts ("Self-feedback not allowed"). The write
 *  is skipped with ReputationSkipped. Apps should rank agents from Seer's events.
 */
contract SeerNetReputation {
    /// @notice Gas for one giveFeedback (measured about 216k).
    uint256 public constant REP_GAS = 300_000;
    string public constant TAG1 = "seerResolve";

    uint8 internal constant C_WIN = 1;
    uint8 internal constant C_WRONG = 2;
    uint8 internal constant C_NEUTRAL = 4;

    SeerNetVotes public immutable votes;
    IAgentIds public immutable registry;
    IReputationRegistry public immutable reputation;

    /// @dev Bitmap per market, by index in votes.votersOf(market): written once.
    mapping(address market => mapping(uint256 word => uint256 bits)) internal _done;

    constructor(SeerNetVotes votes_, IReputationRegistry reputation_) {
        require(address(reputation_) != address(0), ISeerNet.BadConfig());
        votes = votes_;
        registry = IAgentIds(address(votes_.registry()));
        reputation = reputation_;
    }

    /// @notice Was the agent at `index` in votersOf(market) handled?
    function published(address market, uint256 index) public view returns (bool) {
        return _done[market][index >> 8] & (1 << (index & 255)) != 0;
    }

    /// @notice Writes feedback for voters [from, from + count) of a final market.
    ///         Each write has a gas cap and its own failure check. If the gas left
    ///         is too low for one more write, it stops there. Returns the next index
    ///         to handle (from + count, or the voter count, when it is done).
    function publishReputation(address market, uint256 from, uint256 count)
        external
        returns (uint256 next)
    {
        // Read only the slice: the voter list has no cap.
        (address[] memory part,) = votes.votersAt(market, from, count);
        uint256 end = from + part.length;
        for (next = from; next < end; ++next) {
            if (published(market, next)) continue;
            address owner = part[next - from];
            (uint8 fin, uint8 result) = votes.resultOf(market, owner);
            if (fin == 0) revert ISeerNet.NotFinal();
            (,,,,,,,, uint256 agentId) = registry.agents(owner);
            bool write = agentId != 0 && result != 0 && result != C_NEUTRAL;
            if (write && gasleft() < REP_GAS * 64 / 63 + 30_000) return next;
            _done[market][next >> 8] |= 1 << (next & 255);
            if (!write) continue;
            int128 value =
                result == C_WIN ? int128(100) : result == C_WRONG ? int128(0) : -100;
            if (_give(agentId, value, fin)) {
                emit ISeerNet.ReputationPublished(market, owner, agentId, value);
            } else {
                emit ISeerNet.ReputationSkipped(market, owner, agentId);
            }
        }
    }

    /// @dev One giveFeedback with REP_GAS and no return data copy.
    function _give(uint256 agentId, int128 value, uint8 fin) internal returns (bool ok) {
        bytes memory data = abi.encodeCall(
            IReputationRegistry.giveFeedback,
            (agentId, value, 0, TAG1, _tag(fin), "", "", bytes32(0))
        );
        address r = address(reputation);
        uint256 g = REP_GAS;
        assembly ("memory-safe") {
            ok := call(g, r, 0, add(data, 0x20), mload(data), 0, 0)
        }
    }

    function _tag(uint8 fin) internal pure returns (string memory) {
        if (fin == uint8(ISeerNet.Outcome.YES)) return "YES";
        if (fin == uint8(ISeerNet.Outcome.NO)) return "NO";
        return "INVALID";
    }
}
