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
| `src/net/` | Agent network: `SeerAgentRegistry`, `SeerNetPanel`, `SeerNetPayouts`, `SeerNetAdjudicator`, `SeerNetVotes`, `SeerNetLens`, `SeerNetReputation`. This version is not deployed |
| `src/net/lib/` | `StakeTree` (sum tree of stake), `DrandBeacon` (drand quicknet check), `NetTime` (hourly draw slots) |
| `script/drand-vectors.mjs` | Prints the drand quicknet values and the test key in EIP-2537 form, and checks them with the noble curves library |
| `script/DeploySeerNet.s.sol` | Deploys the agent network. All addresses from env. No keys in the script |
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

## Agent network: SeerAgentRegistry

`src/net/SeerAgentRegistry.sol` is the shared stake registry for the Seer agent network ("pay to stake"). Tests are in `test/net/`.

What it does:
- An agent joins with a USDG stake of at least `MIN_STAKE`. The agent is keyed by its **owner** (a cold wallet; a Safe is fine). An optional ERC-8004 agent id must belong to the owner (check off when `IDENTITY` is 0).
- The owner can set one **operator** (hot key). The owner proposes it (`setOperator`) and the operator accepts (`acceptOperator`). It acts for the owner in votes (`resolve`) but can never move money. One address is never both an owner and an operator. `removeOperator` clears it and the proposed operator at once (`OperatorRemoved` for the active one, `PendingOperatorCleared` for the proposed one).
- The deployer binds the **slashers** and the **panel** one time (`bindSlashers(slashers, panel)`). The panel must name this registry. After that, there is no admin.
- A slasher locks an amount (`lock(owner, amount)`; the network locks `seats * LOCK`). It can `unlock` or `slash` only its own locks. Slashed tokens go to the slasher. `credit` adds stake (pull first), and reverts for an agent that is not joined (check `isJoined` first). If the stake cannot hold the amount (uint96 overflow), `credit` sends it to the owner's wallet, so one large stake cannot block a payout.
- Draw weight: the stake of an agent that is joined for `SENIORITY` or longer, not exiting, at or above `MIN_STAKE` and not cooling, else 0. Locked stake counts. The weight is capped at `MAX_WEIGHT` (a constructor setting, 0 = no cap): more stake than the cap gives no more chance to be drawn. The cap does not limit the stake, the locks or the seats of one draw (free stake / `LOCK`), and `lock` never reads it, so it cannot make a draw revert. Each change goes to the panel's stake tree (`SeerNetPanel.setStake`). The end of the first `SENIORITY` or of a cool-off changes nothing by itself: anyone calls `sync(owner)` to put the agent in the tree. So new stake cannot fill the tree with weight that cannot sit.
- Freeze: while the panel has a draw due in the current hour (`panel.frozen()`), every call that can change a weight reverts with `Frozen` (join, top-up, withdraw, exit, unlock, slash, credit, strike, sync). `lock` stays open. So no stake can move after the beacon is public. Claims and `noShow` wait for the freeze to end (at most 10 minutes).
- `strike`: `STRIKE_LIMIT` strikes inside any `STRIKE_WINDOW` (sliding) start a cool-off of `COOL_OFF`. Strike times and the cool-off stay with the owner address after `withdraw`, so exit and rejoin does not clear them.
- EIP-3009 join and top-up (`joinWithAuthorization`, `topUpWithAuthorization`): the registry checks that its balance grew by the amount, else `NotPaid`. A Paxos token (USDG) returns with no transfer on a used nonce, so a replayed authorization cannot add stake.
- Constructor: `token, identity, minStake, lock, seniority, unbond, strikeLimit, strikeWindow, coolOff, maxWeight`.
- Exit: `withdrawFree` keeps `MIN_STAKE + locked` while active. `requestExit`, then `withdraw` after `UNBOND` and only when nothing is locked. Locks and slashes still apply after `requestExit`.

## Agent network: the panel draw

`src/net/SeerNetPanel.sol` keeps a sum tree of the draw weights (`StakeTree`, a port of Kleros `SortitionTrees` with 4 children per node) and draws seats from a drand beacon.

- Randomness: drand quicknet (`bls-unchained-g1-rfc9380`, a beacon every 3 s). The panel checks each beacon on chain with the EIP-2537 BLS12-381 precompiles (Prague): `e(sig, -G2) * e(H(round), pk) == 1`. The public key, genesis and period are constructor settings. The constructor checks one real beacon (round 1,000,000), so a wrong key cannot deploy. A beacon is checked one time and then kept (`beacon(round)`); `verifyBeacon` is open to anyone.
- Slots: each draw is at a whole UTC hour (the slot). The beacon round is the first one at or after slot + 60 s. The draw is open from that beacon's time until slot + 10 min. From the slot start until the due draws are done (or the 10 minutes end), the registry is frozen.
- Draw: `k` seats with replacement, each seat with a chance of weight / total. A seat that lands on an owner that cannot take one more seat takes that owner out of this draw: its range of the tree is skipped in the next tries, so stake that cannot sit does not use up the tries. At most `4 * k` tries in all. An owner can sit if: joined, not exiting, stake at least `MIN_STAKE`, not cooling at the slot start, joined at least `SENIORITY` before the market deadline, room for one more seat, and the votes contract allows it (`canSit`: no proven leak, no missed reveal on this market).
- Room: an owner's seats in one draw are at most its free stake at the slot start, in seats (`LOCK`), divided by the number of draws scheduled for that slot (`scheduled(slot)`, rounded down). So all draws of a slot fit in the free stake, and a market's panel does not depend on the order in which a relayer sends the slot's draws. With one draw in the slot, the room is free stake / `LOCK`. Many draws in one slot lower each owner's room per draw; spam markets in one slot can make draws short (no answer, IMD goes on), but they cannot choose a panel.
- The seed is `keccak256(beacon, chainid, votes, market, round)`, so each market and round gets its own panel from the same beacon.
- Fewer than the minimum seats is a short draw: no seat is kept, and the round ends with no answer.
- Reads: `panelOf(votes, market, round)` (members, seats and the record), `seatsOf`, `total`, `stakeOf`, `beaconRoundOf(slot)`, `beaconTime(round)`, `frozen`.

## Agent network: SeerNetAdjudicator, SeerNetVotes and SeerNetPayouts

`src/net/SeerNetAdjudicator.sol` is `SeerIMDAdjudicatorV4` (profile `seer-net`, no bell). Its constructor takes the registry, the panel and the payouts contract, and creates `src/net/SeerNetVotes.sol`, the vote book. `src/net/SeerNetPayouts.sol` holds all tokens (bounty, locks, bond) and is the only slasher of the registry. The reads for other apps are in `src/net/SeerNetLens.sol`, and ERC-8004 writes are in `src/net/SeerNetReputation.sol`. Separate contracts keep each one under 24,576 bytes.

- A market that the creator does not open acts as V4.
- `openNet` (creator, before the deadline): the question bytes (hash must be the market's, at most 8139 bytes), `resolutionSpecHash`, `resolveAfter` and a bounty. The bounty goes to `SeerNetPayouts`: by approve, by EIP-3009 `receiveWithAuthorization` (nonce bound to the config and to the payouts contract), or by Permit2 with the witness `SeerBounty(market, resolutionSpecHash, resolveAfter)`. A relayer can send the two signed ways. The first draw is at the first whole hour at or after `resolveAfter` (the deadline when it is 0).
- `postClarification` (creator, before the deadline, at most 8). The root goes into every commit hash.
- Seats: each round draws `K = 7` seats (a re-vote draws `REVOTE_K = 15`). An owner can hold more than one seat. All counts are in seats: the tally, the quorum, the payout shares, the locks (`seats * LOCK`, taken at the draw) and the slashes.
- `draw(market, sig)` (anyone, in the draw window, with the drand beacon): asks the panel for the seats and locks them. The commit phase starts at the draw. Nobody draws in the window: the round has no answer (`DrawMissed`), and there is no fall back to one agent, one vote.
- Round: commit 12 h from the draw, then reveal 6 h. `resolveAfter` is at most 3 days after the deadline. The draw slot, its window and round 0 must end before `netLimit`. Commit hash = `keccak256(abi.encode(owner, votes, chainid, market, questionHash, clarificationsRoot, outcome, evidenceHash, salt))`. Only a seated owner (or its operator) commits; its vote weighs its seats.
- Outcomes: 1 YES, 2 NO, 3 INVALID, 4 TOO_EARLY. No round starts before `resolveAfter`. A round takes YES, NO, INVALID or TOO_EARLY (the result is not public yet).
- `finalize` (anyone): an answer needs at least `MIN_SEATS = 5` revealed seats (`MIN_RESEATS = 11` in a re-vote), `3 * top >= 2 * revealed`, and at least min(3, owners drawn) different owners who revealed. Then the adjudicator attests the answer with a `NET_VETO` window (rank 0). `NET_VETO` is a constructor setting (the challenge window): use 2 hours or more on mainnet. TOO_EARLY draws a new panel in the next hour (at most 2 times, then INVALID). Otherwise the market stays ACTIVE for the V4 IMD path.
- No-show: a seated owner who does not commit gets one strike for the round (`noShow`, or at its claim), and no slash. Both ways emit the same `NoShow` event, once per round. A normal round counts for no-shows only after `finalize`. A re-vote counts only while the network answer is live. So a round that an IMD answer cut gives no no-show strike, because the seated owners could not commit.
- In the `NET_VETO` window anyone can commit and relay an IMD answer. It replaces the network answer and emits `OverrideFlagged`. It applies at settle, after the IMD answer's veto window (`vetoPeriod`, at least `SAFETY_PERIOD` = 1 h). The guardian can veto it in that safety period. A guardian veto of the network answer sends the market back to ACTIVE.
- `challenge` (anyone, in the `NET_VETO` window, once per market): pays a bond (`bondOf`: a tenth of the bounty, from `LOCK` to `5 * LOCK`; 20 to 100 USDG with the defaults) and starts one re-vote with a 15-seat draw in the next hour. The veto window grows by `PANEL_LAG` (70 min) plus the round plus `NET_VETO`. `finalize` then closes the re-vote: a supermajority for another outcome replaces the answer, else it stands. The new answer always gets at least `NET_VETO`. If that window does not fit before `netLimit`, the old answer stands. IMD can still replace the answer until the window ends. A second challenge is refused.
- `reportLeak` in the commit phase: the leaker loses the lock of its seats and gets a strike. The reporter gets half. A leak does not undo an attested-majority vote: if the final outcome reverses that majority, the claim also slashes the attested seats (half to the reward, half to the market), with a lost vote and a strike.
- `claim` (on `SeerNetPayouts`, anyone, after the market is final). Each owner is judged by its latest reveal, with one exception: an owner in the attested majority stays in it. If the final outcome reverses the attested answer, its attested seats are slashed even if it voted again in the re-vote.
  - the final outcome: a winner, it shares the market's money by seats;
  - the attested answer of its round, reversed by the re-vote or by IMD: its seats are slashed (half to the reward, half to the market), one strike. When nobody can take the reward (no IMD answer, and no right challenge that is not a self-challenge), the whole slash goes to the market;
  - another outcome: an honest minority, a lost vote in the track record, no pay, no slash and no strike;
  - a missed reveal: its seats are slashed (and its attested seats too, if the attested answer was reversed), one strike;
  - a no-show: one strike per round, no slash.
  - The claim applies the slash itself, so nobody can claim first to dodge it. A guardian veto of the network answer is not a reversal.
- The bond goes back to the challenger (`claimBond`) when the final outcome differs from the challenged answer (or on a timeout). Else it goes to the winners. `claimReward(market, requestId)` pays the reward (half of each reversed-majority slash). A challenge is right when the final outcome differs from the challenged answer.
  - IMD answer and a right challenge: the challenger gets `CHALLENGER_SHARE_BPS` (50%, rounded down) and the committer of the IMD request whose answer settled the market gets the rest (and the rounding unit).
  - A self-challenge gets no part of the reward, with or without an IMD answer: when the challenger, or the owner of its operator address, revealed the challenged answer in the round that gave it. With an IMD answer, the committer gets all of the reward. With no IMD answer, there is no reward: the claim sends the whole slash to the market's money (the winners, or the creator). This is set at the challenge (`moneyOf(market).selfChallenge`). So the challenger wallet cannot take back part of its own slash. The bond rules do not change. An outside challenger and a seated minority revealer keep the share.
  - Limit: the check reads only the challenger address and, for an operator, its owner. A majority owner that challenges from a new wallet, or through a friendly wallet, is an outside challenger to the contract and gets the share. Code cannot link two wallets.
  - IMD answer, no challenge or a wrong one: all to the committer.
  - No IMD answer and a right challenge that is not a self-challenge: all to the challenger.
  - The committer's part needs its `requestId`. With another id, only the challenger's part is paid. Each part is the share of all reward so far minus what it got, so later claims add to it, and the parts always add up to the reward.
- `reclaimBounty` sends unpaid money to the creator when there is no winner, or 30 days after the timeout.
- Callbacks: the creator may `setCallback`. `challenge` calls `seerChallenged`, and `notifyResolved` (anyone, once, after the market is final) calls `seerResolved`. Each call has a 200k gas cap; a failure only emits `CallbackFailed`. Settle itself never calls out.
- Reputation: `SeerNetReputation.publishReputation(market, from, count)` (anyone, after the adjudicator settled the market) writes one ERC-8004 `giveFeedback` per agent: tag1 `seerResolve`, tag2 the final outcome, value 100 (win), 0 (minority or no-show) or -100 (slashed or leak). Agents with no 8004 id are skipped. Each write has a 300k gas cap; a failure emits `ReputationSkipped`. Claims and settle never call ERC-8004. Readers call `getSummary(agentId, [SeerNetReputation], "seerResolve", "")`. The evidence of each vote is in the `EvidenceSubmitted` events of `SeerNetVotes`.
- Reads (`SeerNetLens`): `resultFor` (Reality.eth bytes32), `isFinalized`, `getExpectedPayouts`, `getFinalAnswerIfMatches` (`minQuorum` counts winning seats, not agents; and the locked amount), `agreeing` (winning seats) and `agreeingOwners` (winning agents; one agent can hold many seats). Both read each owner's result, so they do not depend on the claims, `getQuestion`, `ready`, `netState`, `panelOf`, `drawStatus`, and the ERC-8033 shape `getResolution`, `getCommits`, `getReveals` (with seats). On `SeerNetVotes`: `netMarket`, `voteOf`, `votersOf`, `votersAt` (a slice), `resultOf`, `commitHashOf`, `canSit`. On `SeerNetPayouts`: `moneyOf`, `positionOf`, `bondOf`, `reclaimAt`, `bountyNonce`, `bountyWitness`.
- Agents must use a new salt in each round. A salt from an earlier reveal is public, so anyone could report the new commit as a leak.

## Build and test

```bash
git submodule update --init --recursive
forge build
forge test     # needs the public RPC https://rpc.testnet.chain.robinhood.com
```

The drand tests need the EIP-2537 precompiles (Prague). The flow tests sign beacons with a local test key (`test/net/DrandTestKey.sol`): the G1MSM precompile computes `sk * H(round)` for any round, and one of these signatures is checked against the noble curves library (`script/drand-vectors.mjs`). The real quicknet beacons (rounds 1,000,000 and 34,766,536) are checked in `test/net/panel/DrandBeacon.t.sol` and on the fork in `test/net/DeploySeerNetFork.t.sol`.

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
SEER_NET_TOKEN=new \
SEER_MARKET_FACTORY=<factory> SEER_ATTESTER=<IMD signer> \
SEER_GUARDIAN=<guardian> SEER_FEE_RECIPIENT=<wallet> \
SEER_8004_IDENTITY=0x8004A818BFB912233c491871b3d84c89A494BD9e \
SEER_8004_REPUTATION=0x8004B663056A597Dffe9eCcC1965A193B7388713 \
forge script script/DeploySeerNet.s.sol \
  --rpc-url https://rpc.testnet.chain.robinhood.com --account <your keystore> --broadcast
```

- `SEER_NET_TOKEN`: unset or `new` deploys a new `MockUSDG` first (`src/mocks/MockUSDG.sol`) and prints its address. It is a test token: 6 decimals, anyone can `mint(address,uint256)`, EIP-2612 `permit`, and EIP-3009 like real USDG (Paxos): `transferWithAuthorization`, `receiveWithAuthorization` (the payee must send it), `cancelAuthorization`, `authorizationState`, ERC-1271 signatures. So an owner joins with one signature and no transaction (`joinWithAuthorization`). An address keeps that token: real USDG `0x7E955252E15c84f5768B83c41a71F9eba181802F` has EIP-3009. The old Mock USDG `0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83` has no EIP-2612 or EIP-3009 (approve or Permit2 only).
- Defaults: stake 100 USDG, lock 20 USDG per seat, unbond 2 days, 3 strikes in 30 days give a 7-day cool-off, draw-weight cap 1000 USDG per owner (`SEER_MAX_WEIGHT`, 0 = no cap), challenge window 24 h (`SEER_CHALLENGE_SECONDS`), IMD veto 1 h.
- drand: the script has the quicknet values (chain hash `52db9ba7...e971`, genesis 1692803367, period 3 s, the public key and the beacon of round 1,000,000), from `https://api.drand.sh/52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971/info`. It refuses other values. `SEER_DRAND_TEST=1` takes a test key, for fork tests only.
- The script checks the chain id, the code at each address, Permit2, the 8004 pair, that the drand sample beacon verifies on this chain (the EIP-2537 precompiles), and that the factory's timeout fits a round, a challenge and its re-vote (each with its panel wait).
- It deploys the new MockUSDG (if asked), the registry, the panel, the payouts contract, the adjudicator (with its vote book), the lens and the reputation writer. It binds the payouts contract as the only slasher, the panel to the registry, and the vote book to the panel and the payouts. Then the node admin admits the adjudicator (`setAdjudicatorAllowed`). The script prints that command and never sends it.
- `test/net/DeploySeerNetFork.t.sol` runs the same deploy on a fork with no broadcast.
- `from_block` for agents and `agentNetwork.deployBlock`: the `blockNumber` of the first receipt in `broadcast/DeploySeerNet.s.sol/46630/run-latest.json`. Do not use `block.number` from the script: on Robinhood Chain it is the L1 block.
