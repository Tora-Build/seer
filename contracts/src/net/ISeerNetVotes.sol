// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IAdjudicator} from "src/interfaces/IAdjudicator.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";

/// @notice The parts of SeerNetAdjudicator that SeerNetVotes and SeerNetPayouts use.
interface INetAdjudicator {
    function getMarketState(address market)
        external
        view
        returns (IAdjudicator.MarketState memory);
    function netLimit(address market) external view returns (uint256);
    function attestNet(address market, uint8 outcome, bytes32 digest) external;
    function challengeNet(address market, uint64 extra) external;
    function reviseNet(address market, uint8 outcome, bytes32 digest) external;
    function answerRankOf(address market) external view returns (uint32);
    function commitRank(address market, bytes32 id) external view returns (uint32);
    function spent(address market, bytes32 id) external view returns (bool);
    function committerOf(address market, bytes32 id) external view returns (address);
    function netAnswerOf(address market)
        external
        view
        returns (uint8 state, uint8 outcome, bool overturned);
    function canSettle(address market) external view returns (bool);
    function isFinalized(address market) external view returns (bool);
    function resultFor(address market) external view returns (bytes32);
}

/// @title ISeerNetVotes
/// @notice What SeerNetPanel and SeerNetPayouts read from SeerNetVotes.
interface ISeerNetVotes {
    /// @notice What the payouts need of one market.
    struct Book {
        address creator;
        address challenger;
        uint8 netOutcome; // network answer (0 = none)
        uint8 fin; // final Outcome (0 = not final, or a timeout)
        bool done; // settled and no reveal phase open
        uint16 lastFin; // seats whose latest reveal is fin
    }

    /// @notice How one owner's vote is judged at its first claim.
    struct Judgement {
        uint8 result; // C_* code
        uint8 slashSeats; // seats to slash
        uint8 seats; // seats of the latest commit
        bool minus; // counted in lastFin, but not a winner
        uint8 strikes; // no-show strikes not applied yet
    }

    function adjudicator() external view returns (INetAdjudicator);
    function registry() external view returns (address);
    function panel() external view returns (address);
    function payouts() external view returns (address);

    /// @notice The owner may take a seat on this market: not barred for a leak,
    ///         and no commit left unrevealed.
    function canSit(address market, address owner) external view returns (bool);

    function book(address market) external view returns (Book memory);

    function netMarket(address market) external view returns (ISeerNet.NetMarket memory);

    function voteOf(address market, address owner)
        external
        view
        returns (ISeerNet.Vote memory);

    /// @notice Only the payouts: judges the owner against `fin` and marks its
    ///         no-show strikes as applied.
    function judge(address market, address owner, uint8 fin)
        external
        returns (Judgement memory);
}
