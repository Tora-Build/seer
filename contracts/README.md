# Seer contracts

Seer's adjudicators for a Sooth node on Robinhood Chain testnet (46630). An adjudicator decides how a market gets its answer. Seer's adjudicators settle a market on an answer that the [IMD](https://imd.fun) oracle signs.

The Sooth node (market factory, markets, AMM, order book, fee vaults) is not in this repo. It is deployed from [sooth-factory](https://github.com/Tora-Build/sooth-factory). Seer does not change it.

## Files

| Path | What |
|---|---|
| `src/adjudicators/SeerIMDAdjudicatorV4.sol` | **Live.** Standard markets |
| `src/adjudicators/TwoSidesIMDAdjudicatorV3.sol` | **Live.** Two-sides markets, built on V4 |
| `src/adjudicators/KolIMDAdjudicatorV3.sol` | Markets with a fixed operator as resolver, built on V4. Not deployed |
| `src/adjudicators/SeerIMDAdjudicator.sol`, `TwoSidesIMDAdjudicator.sol`, `KolIMDAdjudicator.sol` | Earlier versions. They still serve the markets made with them |
| `src/adjudicators/IMDAttestation.sol`, `IMDSemanticBinding.sol`, `IMDEnvelope.sol` | IMD's certificate format and the question envelope |
| `src/interfaces/` | `IAdjudicator`, `ITruthMarket`: what the Sooth factory and markets call |
| `script/DeployAuditAdjudicators.s.sol` | Deploys V4, TwoSides V3 and (optional) KOL V3. All addresses from env. No keys in the script |
| `script/Deploy*.s.sol` | Deploy scripts for the earlier versions |
| `test/seer/` | Tests on a fork of Robinhood testnet against the live Sooth node |
| `test/seer/audit/` | Tests for each fix from the 2026-12-08 audit, plus the V4 hooks |
| `test/node/` | Interfaces the tests use to talk to the Sooth node |

Copied files from sooth-factory are listed in [`VENDORED.md`](VENDORED.md).

## How a V4 market settles

1. After the deadline, a wallet pays the IMD oracle for an answer (an IMD request).
2. It commits the request id to the market (`commitRequest`). For the first 12 hours (`CREATOR_WINDOW`), only the market's creator may commit. After that, any wallet may commit. There is no limit on commits.
3. When IMD signs the answer, anyone relays it (`relayCommitted`). The contract checks the signature, the question, the request and the timing, then proposes the answer. A veto window starts.
4. If more than one committed request gets an answer, the **earliest committed** one wins. The commit order is fixed before IMD signs, so no one can choose among answers after they see them.
5. After the veto window, anyone calls `settle`.

Other rules:
- An IMD panel has at least 5 agents and a quorum of at least 3, and the quorum is more than half of the panel.
- An answer counts only if its veto window ends at least 1 day (`SETTLE_MARGIN`) before the market's timeout.
- An optional early answer (the "bell") counts only if IMD signed it before the deadline.
- With no usable answer, the market ends INVALID at its timeout, and each share redeems 0.5.
- All settings are immutable. `profileHash` commits to the code hash, so to the settings.

V4 has two internal hooks, `_commitOpen` and `_softVeto`, for the agent network adjudicator. They do not change V4's behaviour.

## Agent network (in progress): SeerAgentRegistry

`src/net/SeerAgentRegistry.sol` is the shared stake registry for the Seer agent network ("pay to stake"). It is not deployed and no adjudicator uses it yet. Tests are in `test/net/`.

What it does:
- An agent joins with a USDG stake of at least `MIN_STAKE`. The agent is keyed by its **owner** (a cold wallet; a Safe is fine). An optional ERC-8004 agent id must belong to the owner (check off when `IDENTITY` is 0).
- The owner can set one **operator** (hot key). The owner proposes it (`setOperator`) and the operator accepts (`acceptOperator`). It acts for the owner in votes (`resolve`) but can never move money. One address is never both an owner and an operator. `removeOperator` clears it and the proposed operator at once (`OperatorRemoved` for the active one, `PendingOperatorCleared` for the proposed one).
- The network adjudicators are the **slashers**. The deployer binds them one time (`bindSlashers`). After that, there is no admin.
- A slasher locks exactly `LOCK` for each vote (`lock`). It can `unlock` or `slash` only its own locks. Slashed tokens go to the slasher. `credit` adds stake (pull first), and reverts for an agent that is not joined (check `isJoined` first). If the stake cannot hold the amount (uint96 overflow), `credit` sends it to the owner's wallet, so one large stake cannot block a payout.
- `strike`: `STRIKE_LIMIT` strikes inside any `STRIKE_WINDOW` (sliding) start a cool-off of `COOL_OFF`. A cooling agent takes no new lock. Strike times and the cool-off stay with the owner address after `withdraw`, so exit and rejoin does not clear them.
- `eligible(owner, deadline)`: joined, not exiting, stake at least `MIN_STAKE`, free stake at least `LOCK`, joined at least `SENIORITY` before the deadline, not cooling.
- Exit: `withdrawFree` keeps `MIN_STAKE + locked` while active. `requestExit`, then `withdraw` after `UNBOND` and only when nothing is locked. Locks and slashes still apply after `requestExit`.

## Agent network (in progress): SeerNetAdjudicator and SeerNetVotes

Not deployed. `src/net/SeerNetAdjudicator.sol` is `SeerIMDAdjudicatorV4` (profile `seer-net`, no bell). Its constructor creates `src/net/SeerNetVotes.sol`, the vote book. Bind `votes()` as the registry slasher. Two contracts keep each one under 24,576 bytes.

- A market that the creator does not open acts as V4.
- `openNet` (creator, before the deadline): the question bytes (hash must be the market's, at most 8139 bytes), `resolutionSpecHash`, `resolveAfter` and a bounty. The bounty is paid by approve, by EIP-3009 `receiveWithAuthorization` (nonce bound to the config), or by Permit2 with the witness `SeerBounty(market, resolutionSpecHash, resolveAfter)`. A relayer can send the two signed ways.
- `postClarification` (creator, before the deadline, at most 8). The root goes into every commit hash.
- Round: commit 12 h from the deadline, then reveal 6 h. Commit hash = `keccak256(abi.encode(owner, votes, chainid, market, questionHash, clarificationsRoot, outcome, evidenceHash, salt))`. The owner or its operator votes. The first commit checks `eligible` and locks `LOCK`.
- Outcomes: 1 YES, 2 NO, 3 INVALID, 4 TOO_EARLY. A round that starts before `resolveAfter` takes YES, NO or TOO_EARLY. A later round takes YES, NO or INVALID.
- `finalize` (anyone): 3 reveals or more and `3 * votes >= 2 * revealed` attest the answer on the adjudicator with a 24 h window (rank 0). TOO_EARLY opens a new round (at most 2 times, then INVALID). Otherwise the market stays ACTIVE for the V4 IMD path.
- In the 24 h window anyone can commit and relay an IMD answer. It replaces the network answer. A guardian veto of the network answer sends the market back to ACTIVE.
- `reportLeak` in the commit phase: the leaker loses its lock and gets a strike. The reporter gets half.
- `claim` (anyone, after the market is final): the voters of the final outcome share the market's money. Other voters get a strike and no pay, with no slash. A missed reveal is slashed. `reclaimBounty` sends unpaid money to the creator when there is no winner, or 30 days after the timeout.
- Reads: `resultFor` (Reality.eth bytes32), `isFinalized`, `getExpectedPayouts`, `getFinalAnswerIfMatches`, `getQuestion`, `ready`, and the ERC-8033 shape `getResolution`, `getCommits`, `getReveals`.

## Build and test

```bash
git submodule update --init --recursive
forge build
forge test     # needs the public RPC https://rpc.testnet.chain.robinhood.com
```

## Deploy

```bash
SEER_MARKET_FACTORY=<factory> SEER_GUARDIAN=<guardian> SEER_ATTESTER=<IMD signer> SEER_FEE_RECIPIENT=<wallet> \
DEPLOY_SEER=true DEPLOY_TWO_SIDES=true DEPLOY_KOL=false \
forge script script/DeployAuditAdjudicators.s.sol \
  --rpc-url https://rpc.testnet.chain.robinhood.com --account <your keystore> --broadcast
```

Read the script header for every variable. Then the node admin admits the new adjudicator on the factory (`setAdjudicatorAllowed`).
