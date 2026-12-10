// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

/// @notice The parts of node A's TruthMarket an adjudicator calls, with the same
///         rules: only the adjudicator moves the state, nothing moves at or after
///         deadline + invalidationBuffer, and a veto puts the market back to LIVE.
///         The fork tests (AuditAdjudicatorsFork.t.sol) check the real core.
contract MockTruthMarket {
    enum State {
        LIVE,
        RESOLVING,
        ATTESTED,
        SETTLED
    }

    address public marketFactory;
    address public adjudicator;
    address public creator;
    bytes32 public questionHash;
    uint64 public startTime;
    uint64 public deadline;
    uint64 public invalidationBuffer;
    State public state;
    uint8 public proposed;
    uint8 public winningOutcome;
    uint256 public vetoes;

    constructor(
        address factory_,
        address adjudicator_,
        address creator_,
        string memory sqf,
        uint64 deadline_,
        uint64 buffer_
    ) {
        marketFactory = factory_;
        adjudicator = adjudicator_;
        creator = creator_;
        questionHash = keccak256(bytes(sqf));
        startTime = uint64(block.timestamp);
        deadline = deadline_;
        invalidationBuffer = buffer_;
    }

    modifier onlyAdjudicator() {
        require(msg.sender == adjudicator, "not adjudicator");
        require(block.timestamp < uint256(deadline) + invalidationBuffer, "timed out");
        _;
    }

    function resolve(uint8 outcome) external onlyAdjudicator {
        require(state == State.LIVE, "not live");
        proposed = outcome;
        state = State.RESOLVING;
    }

    function attest() external onlyAdjudicator {
        require(state == State.RESOLVING, "not resolving");
        state = State.ATTESTED;
    }

    function settle() external onlyAdjudicator {
        require(state == State.ATTESTED, "not attested");
        winningOutcome = proposed;
        state = State.SETTLED;
    }

    function veto() external onlyAdjudicator {
        require(state == State.ATTESTED || state == State.RESOLVING, "nothing to veto");
        state = State.LIVE;
        ++vetoes;
    }

    function isSettled() external view returns (bool) {
        return state == State.SETTLED;
    }
}
