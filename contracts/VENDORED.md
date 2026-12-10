# Vendored sooth-factory (MIT)

An unmodified copy of **part** of [sooth-factory](https://github.com/Tora-Build/sooth-factory)
by Tora Build, under its MIT license (`LICENSE-sooth-factory`).

| Item | Value |
|---|---|
| Source commit | `d7a74c8` (branch `feat/swarm-expert-adjudicator`, base `main` `c4d4097`) |
| Libraries | forge-std v1.11.0, OpenZeppelin Contracts `bbf3600` (the versions sooth-factory pins) |

Only the files Seer deploys, or needs to talk to node A, are kept. Seer's own
contract, `src/adjudicators/SeerIMDAdjudicator.sol`, is not vendored. The vendored files:

| Where | Files | Why |
|---|---|---|
| `src/adjudicators/` | `IMDAttestation`, `IMDSemanticBinding` | IMD's certificate format and the SQF envelope; `SeerIMDAdjudicator` uses both |
| `src/interfaces/` | `IAdjudicator`, `ITruthMarket` | What the factory and the markets call |
| `test/node/` | `IMarketFactory`, `IOrderEngine`, `IAmmFeeVault`, `IBookFeeVault`, `IAMMEngine` | Interfaces the tests use to talk to node A (moved from `src/interfaces/`, unchanged) |

The node itself (MarketFactory, TruthMarket, the AMM and order engines, the fee vaults,
the node deployer and libraries) is no longer copied. The tests run on a fork of
Robinhood testnet against node A as deployed (`test/seer/NodeAFork.sol`).

Note (audit F-156): `ITruthMarket.sol` says a veto keeps trading closed. On node A as
deployed, a veto puts the market back to LIVE, and trading opens again before the
deadline. The fork tests check node A's real behavior. The file stays unmodified.
