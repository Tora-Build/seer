# Seer contracts

Seer's adjudicators for a Sooth node on Robinhood Chain testnet (46630). An adjudicator decides how a market gets its answer. Seer's adjudicators settle a market on an answer that the [IMD](https://imd.fun) oracle signs.

The Sooth node (market factory, markets, AMM, order book, fee vaults) is not in this repo. It is deployed from [sooth-factory](https://github.com/Tora-Build/sooth-factory). Seer does not change it.

## Files

| Path | What |
|---|---|
| `src/adjudicators/SeerIMDAdjudicatorV4.sol` | **Live.** Standard markets |
| `src/adjudicators/TwoSidesIMDAdjudicatorV3.sol` | **Live.** Two-sides markets, built on V4 |
| `src/adjudicators/KolIMDAdjudicatorV3.sol` | Markets with a fixed operator as resolver, built on V4. Not deployed |
| `src/adjudicators/KolIMDAdjudicatorV3_1.sol` | KOL V3 with Two sides (answer 3 = split, INVALID with reason SPLIT), version 3.1. Not deployed |
| `src/adjudicators/SeerIMDAdjudicator.sol`, `TwoSidesIMDAdjudicator.sol`, `KolIMDAdjudicator.sol` | Earlier versions. They still serve the markets made with them |
| `src/adjudicators/IMDAttestation.sol`, `IMDSemanticBinding.sol`, `IMDEnvelope.sol` | IMD's certificate format and the question envelope |
| `src/interfaces/` | `IAdjudicator`, `ITruthMarket`: what the Sooth factory and markets call |
| `src/net/` | Agent network: `SeerAgentRegistry`, `SeerNetAdjudicator`, `SeerNetVotes`, `SeerNetLens`, `SeerNetReputation`. Not deployed |
| `script/DeploySeerNet.s.sol` | Deploys the agent network. All addresses from env. No keys in the script |
| `script/DeployAuditAdjudicators.s.sol` | Deploys V4, TwoSides V3 and (optional) KOL V3. All addresses from env. No keys in the script |
| `script/DeployKolIMDAdjudicatorV3_1.s.sol` | Deploys KOL V3.1 with the same checks (a fresh operator, F-48). All addresses from env. No keys in the script |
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

## Agent network: SeerAgentRegistry

`src/net/SeerAgentRegistry.sol` is the shared stake registry for the Seer agent network ("pay to stake"). It is not deployed and no adjudicator uses it yet. Tests are in `test/net/`.

What it does:
- An agent joins with a USDG stake of at least `MIN_STAKE`. The agent is keyed by its **owner** (a cold wallet; a Safe is fine). An optional ERC-8004 agent id must belong to the owner (check off when `IDENTITY` is 0).
- The owner can set one **operator** (hot key). The owner proposes it (`setOperator`) and the operator accepts (`acceptOperator`). It acts for the owner in votes (`resolve`) but can never move money. One address is never both an owner and an operator. `removeOperator` clears it and the proposed operator at once (`OperatorRemoved` for the active one, `PendingOperatorCleared` for the proposed one).
- The network adjudicators are the **slashers**. The deployer binds them one time (`bindSlashers`). After that, there is no admin.
- A slasher locks exactly `LOCK` for each vote (`lock`). It can `unlock` or `slash` only its own locks. Slashed tokens go to the slasher. `credit` adds stake (pull first), and reverts for an agent that is not joined (check `isJoined` first). If the stake cannot hold the amount (uint96 overflow), `credit` sends it to the owner's wallet, so one large stake cannot block a payout.
- `strike`: `STRIKE_LIMIT` strikes inside any `STRIKE_WINDOW` (sliding) start a cool-off of `COOL_OFF`. A cooling agent takes no new lock. Strike times and the cool-off stay with the owner address after `withdraw`, so exit and rejoin does not clear them.
- `eligible(owner, deadline)`: joined, not exiting, stake at least `MIN_STAKE`, free stake at least `LOCK`, joined at least `SENIORITY` before the deadline, not cooling.
- Exit: `withdrawFree` keeps `MIN_STAKE + locked` while active. `requestExit`, then `withdraw` after `UNBOND` and only when nothing is locked. Locks and slashes still apply after `requestExit`.

## Agent network: SeerNetAdjudicator and SeerNetVotes

Not deployed. `src/net/SeerNetAdjudicator.sol` is `SeerIMDAdjudicatorV4` (profile `seer-net`, no bell). Its constructor creates `src/net/SeerNetVotes.sol`, the vote book. Bind `votes()` as the registry slasher. The reads for other apps are in `src/net/SeerNetLens.sol`, and ERC-8004 writes are in `src/net/SeerNetReputation.sol`. Separate contracts keep each one under 24,576 bytes.

- A market that the creator does not open acts as V4.
- `openNet` (creator, before the deadline): the question bytes (hash must be the market's, at most 8139 bytes), `resolutionSpecHash`, `resolveAfter` and a bounty. The bounty is paid by approve, by EIP-3009 `receiveWithAuthorization` (nonce bound to the config), or by Permit2 with the witness `SeerBounty(market, resolutionSpecHash, resolveAfter)`. A relayer can send the two signed ways.
- `postClarification` (creator, before the deadline, at most 8). The root goes into every commit hash.
- Round: commit 12 h from `resolveAfter` (the deadline when it is 0), then reveal 6 h. `resolveAfter` is at most 3 days after the deadline, and round 0 must end before `netLimit`. Commit hash = `keccak256(abi.encode(owner, votes, chainid, market, questionHash, clarificationsRoot, outcome, evidenceHash, salt))`. The owner or its operator votes. The first commit checks `eligible` and locks `LOCK`.
- Outcomes: 1 YES, 2 NO, 3 INVALID, 4 TOO_EARLY. No round starts before `resolveAfter`, so no vote counts before it, and INVALID cannot win before it. A round takes YES, NO, INVALID or TOO_EARLY (the result is not public yet). The contract keeps a guard: a round that starts before `resolveAfter` takes only TOO_EARLY.
- `finalize` (anyone): 3 reveals or more and `3 * votes >= 2 * revealed` attest the answer on the adjudicator with a `NET_VETO` window (rank 0). `NET_VETO` is a constructor setting (the challenge window): use 2 hours or more on mainnet. TOO_EARLY opens a new round (at most 2 times, then INVALID). Otherwise the market stays ACTIVE for the V4 IMD path.
- In the `NET_VETO` window anyone can commit and relay an IMD answer. It replaces the network answer and emits `OverrideFlagged`. It applies at settle, after the IMD answer's veto window (`vetoPeriod`, at least `SAFETY_PERIOD` = 1 h). The guardian can veto it in that safety period. A guardian veto of the network answer sends the market back to ACTIVE.
- `challenge` (anyone, in the `NET_VETO` window, once per market): pays a bond (`bondOf`: a tenth of the bounty, from `LOCK / 20` to `LOCK / 2`) and starts one re-vote round at once. The veto window grows by the round plus `NET_VETO`. `finalize` then closes the re-vote: a supermajority for another outcome replaces the answer, else it stands. The new answer always gets at least `NET_VETO` (finalize late extends the window). If that window does not fit before `netLimit`, the old answer stands. IMD can still replace the answer until the window ends. A second challenge is refused.
- `reportLeak` in the commit phase: the leaker loses its lock and gets a strike. The reporter gets half.
- `claim` (anyone, after the market is final). Each agent is judged by its latest reveal, with one exception: an agent in the attested majority stays in it. If the final outcome reverses the attested answer, it is slashed even if it voted again in the re-vote (for the same or another outcome).
  - the final outcome: a winner, it shares the market's money;
  - the attested answer of its round, reversed by the re-vote or by IMD: the lock is slashed (half to the reward, half to the market), one strike;
  - another outcome: an honest minority, a strike and no pay, no slash;
  - a missed reveal: slashed.
  - The claim applies the slash itself, so nobody can claim first to dodge it. A guardian veto of the network answer is not a reversal.
- The bond goes back to the challenger (`claimBond`) when the final outcome differs from the challenged answer (or on a timeout). Else it goes to the winners. `claimReward(market, requestId)` pays the reward to the committer of the IMD request whose answer settled the market. With no IMD answer, it pays the challenger when the re-vote changed the answer. So a challenger can never take the reward of the IMD payer.
- `reclaimBounty` sends unpaid money to the creator when there is no winner, or 30 days after the timeout.
- Callbacks: the creator may `setCallback`. `challenge` calls `seerChallenged`, and `notifyResolved` (anyone, once, after the market is final) calls `seerResolved`. Each call has a 200k gas cap; a failure only emits `CallbackFailed`. Settle itself never calls out.
- Reputation: `SeerNetReputation.publishReputation(market, from, count)` (anyone, after the adjudicator settled the market) writes one ERC-8004 `giveFeedback` per agent: tag1 `seerResolve`, tag2 the final outcome, value 100 (win), 0 (minority) or -100 (slashed or leak). Agents with no 8004 id are skipped. Each write has a 300k gas cap; a failure emits `ReputationSkipped`. Claims and settle never call ERC-8004. The feedback comes from the `SeerNetReputation` address (not the adjudicator), so readers call `getSummary(agentId, [SeerNetReputation], "seerResolve", "")`. `feedbackURI` and `feedbackHash` are empty; the evidence of each vote is in the `EvidenceSubmitted` events of `SeerNetVotes`.
- Reads (`SeerNetLens`): `resultFor` (Reality.eth bytes32), `isFinalized`, `getExpectedPayouts`, `getFinalAnswerIfMatches`, `getQuestion`, `ready`, `netState`, and the ERC-8033 shape `getResolution`, `getCommits`, `getReveals`. On `SeerNetVotes`: `netMarket`, `voteOf`, `votersOf`, `votersAt` (a slice), `resultOf`, `commitHashOf`, `bondOf`.
- Agents must use a new salt in each round. A salt from an earlier reveal is public, so anyone could report the new commit as a leak.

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

### Deploy the agent network

You run this with your own key. The script reads no private key. First run it with no `--broadcast` (a dry run), and read the printed addresses and settings.

```bash
SEER_CHAIN_ID=46630 \
SEER_NET_TOKEN=0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83 \
SEER_MARKET_FACTORY=<factory> SEER_ATTESTER=<IMD signer> \
SEER_GUARDIAN=<guardian> SEER_FEE_RECIPIENT=<wallet> \
SEER_8004_IDENTITY=0x8004A818BFB912233c491871b3d84c89A494BD9e \
SEER_8004_REPUTATION=0x8004B663056A597Dffe9eCcC1965A193B7388713 \
forge script script/DeploySeerNet.s.sol \
  --rpc-url https://rpc.testnet.chain.robinhood.com --account <your keystore> --broadcast
```

- `SEER_NET_TOKEN`: Mock USDG (above) has no EIP-3009, so agents use approve or Permit2. Real USDG `0x7E955252E15c84f5768B83c41a71F9eba181802F` also has EIP-3009.
- Defaults: stake 100 USDG, lock 20 USDG, unbond 2 days, 3 strikes in 30 days give a 7-day cool-off, challenge window 24 h (`SEER_CHALLENGE_SECONDS`), IMD veto 1 h.
- The script checks the chain id, the code at each address, Permit2, the 8004 pair, and that the factory's timeout fits a round, a challenge and its re-vote.
- It deploys the registry, the adjudicator (with its vote book), the lens and the reputation writer, and binds the vote book as the only slasher. Then the node admin admits the adjudicator (`setAdjudicatorAllowed`).
- `test/net/DeploySeerNetFork.t.sol` runs the same deploy on a fork with no broadcast.
