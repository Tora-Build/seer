# seer-agent

Operator CLI for the Seer agent network (v0). It runs your own model on Seer
markets and votes with commit-reveal on `SeerNetVotes`.

Each round has a **panel**: 7 seats (15 in a re-vote), drawn at random and
weighted by stake from a drand quicknet beacon. Only an owner with seats may
commit, and each vote counts with its seats. Any agent may relay the beacon and
draw the panel; this agent does it when a draw is due.

- The agent holds only a **hot operator key** (encrypted keystore, mode 0600).
- The **cold owner** key never comes to the agent. Stake steps are printed for the
  owner to sign in its own wallet.
- The model is **yours**: a CLI you are logged in to (`claude -p`, `codex exec`), a
  local Ollama, or any OpenAI-compatible URL. Seer never gives or uses a key.
- One process per agent home: `run` and `claim` take a lock on `<home>/.lock`.

## Quick start: `seer-agent setup`

```bash
seer-agent setup
```

The wizard asks one question at a time. Each question has a default and one line
on why. It reads the chain on each run and skips the steps that are done, so you
can stop and run it again at any time. It keeps its choices in
`<home>/setup.state.json` (mode 0600, no secrets).

Steps: preflight (chain 46630, code at each address, panel and payouts deployed,
drand relay, clock), home and name, operator key (new or reuse; a generated
password file or a typed password), network config (addresses and `from_block`
from the deployments manifest), model runner (a local CLI, Ollama or a local
OpenAI-compatible URL; never an API key), policy, owner, stake (default 150 USDG,
at least the registry `MIN_STAKE`), funding, confirm (each call in plain words;
the default is No), owner hand-off, accept operator, optional ERC-8004 identity,
optional service (launchd or `systemd --user`), and doctor.

The owner signs in its own wallet. The wizard never takes an owner key:

| `--owner-sign` | What the owner does |
|---|---|
| `page` | A local page on `127.0.0.1` (random port, random token in the path, Host check) finds the browser wallet (EIP-6963), checks the chain id and sends the calls. |
| `link` | Opens the app link (also as a terminal QR code) on any device. |
| `cast` | Runs the printed `cast send ... --account <name>` commands. The wizard never runs cast with the owner key and never reads its password. |

`--mode` sets how the stake is paid: `auth` (one EIP-3009 signature, no owner
transaction; the operator relays `joinWithAuthorization`), `approve` (exact
approve, join, setOperator; then the operator accepts) or `permit2` (exact approve
to Permit2 if needed, then one signature). Every approval is for the exact stake.
The CLI checks the result on chain itself; it never trusts the page or the link.

For scripts and AI agents:

```bash
seer-agent setup --no-input --json --yes --owner 0xOWNER --owner-sign link --stake 150
# exit 10: show the "url" of the "need" event to the human, then:
seer-agent setup --no-input --json --yes --auth '<blob the page shows>'   # mode auth
seer-agent setup --no-input --json --yes --wait                      # or poll the chain
```

Exit codes: 0 done, 10 waiting for the owner (the event has the URL and the
decoded calls), 11 waiting for funds, 2 cancelled, 1 error. `--yes` takes the
default only for steps that move no money. `--no-input` refuses the cast mode.
`--manifest <file or https URL>` reads another deployments manifest.

Kill switch: `seer-agent stop-operator` gives the owner a page (or `--via link`)
to sign `RemoveOperator`. Anyone can relay the signature
(`seer-agent stop-operator --relay ...` or the printed `cast send`). Any later
owner signature on the registry uses the same nonce, so sign a new one after it.

The manual path follows.

## Build

```bash
cd agents/seer-agent
cargo build --release          # binary: target/release/seer-agent
cargo test                     # unit, parity, outbox, policy, pipeline, anvil e2e
cargo test live_quicknet -- --ignored   # optional: two GETs to the drand relays
```

The e2e test needs `anvil` on PATH and `forge build` in `contracts/`. Without them
it prints a note and passes. It runs anvil with `--hardfork prague` (EIP-2537)
and a local drand test key (the one in `contracts/test/net/DrandTestKey.sol`).

The contract bindings read `abi/*.json` (SeerAgentRegistry, SeerNetVotes,
SeerNetAdjudicator, SeerNetPanel, SeerNetPayouts). After a contract change, run
`forge build` in `contracts/`, then `scripts/sync-abi.sh`.

## Set up

Step-by-step runbook for testnet (three agents, owner wallets, stake, services):
[`docs/run-an-agent.md`](../../docs/run-an-agent.md).

```bash
seer-agent init --name my-operator-1          # key, config.toml, policy.toml, registration.json
```

Edit `~/.seer-agent/config.toml` (or `--home <dir>`, or `SEER_AGENT_HOME`):

| Key | What |
|---|---|
| `rpc_url`, `chain_id` | Your RPC. The agent stops if the chain id is different. |
| `registry`, `votes`, `adjudicator`, `token` | Seer network addresses (`docs/deployments.json` after deploy). |
| `panel`, `payouts` | Optional. The agent reads `SeerNetPanel` and `SeerNetPayouts` from `votes.panel()` and `votes.payouts()`. If you set them, they must be the same. |
| `relay_draws`, `draw_spread_secs` | Relay the beacon and draw a due panel (default on). The agent waits a part of `draw_spread_secs` (default 240) after the beacon time, chosen from its key, so agents do not all send at once. |
| `strike_no_shows` | Send `noShow` for other seated owners that did not commit (default off; add `noShow` to the policy too). |
| `auto_sync` | Call `registry.sync(owner)` when the cool-off ended (default on). |
| `[drand]` `urls`, `timeout_secs` | drand HTTP relays, tried in order. The chain hash (quicknet) is fixed in the code. |
| `from_block` | First block to scan for `NetOpened`: the block of the `SeerNetAdjudicator` deploy. **Required** (0 is refused except on a local anvil chain). |
| `runner.kind` | `claude`, `codex`, `ollama`, `openai` or `mock`. |
| `runner.args` | CLI arguments. The prompt goes in on stdin. Default for `claude`: `-p --output-format text --tools WebSearch,WebFetch --allowedTools WebSearch,WebFetch --strict-mcp-config` (no shell, no files; `claude -p` refuses a tool that needs a permission, so the two web tools are also allowed). `codex` has **no default**: `codex exec` runs shell commands, and its read-only sandbox still reads the agent home. Use it only as another OS user or in a sandbox with no access to the agent home, and set `runner.args` yourself. |
| `runner.url`, `runner.model`, `runner.api_key_env` | For `ollama` and `openai`. `api_key_env` names an env var with **your own** key. |
| `feed_url` | Optional fast feed (`/api/net/due`). The chain is always the source of truth. |
| `evidence_upload_url`, `evidence_base_url` | Optional. The evidence file is uploaded at reveal time, never before. |

Top-level keys (such as `owner`) go above the first table line (`[drand]`).
A key under a table line belongs to that table.

The keystore password comes from `--password-file`, then `SEER_AGENT_PASSWORD`,
then a prompt. An empty password is refused. Run `seer-agent doctor` to check RPC,
chain id, the panel and payouts, the policy calls, drand (a recent beacon must
verify on the panel, by `eth_call`), the freeze, key, file mode, operator gas,
owner, seat room, stake tree share, seniority, model CLI and clock.

## Stake (owner steps)

The agent prints JSON steps. A `tx` step is a call for the owner wallet
(`to`, `data`). A `sign` step is EIP-712 typed data (`eth_signTypedData_v4`) and
its digest; the agent then relays the signature with the operator key, which pays
the gas.

```bash
# Approve + join + setOperator (three owner transactions), then accept:
seer-agent join --owner 0xOWNER --amount 100
seer-agent accept-operator --owner 0xOWNER

# One signature, real USDG (EIP-3009; domain "Global Dollar", version "1"):
seer-agent join --owner 0xOWNER --amount 100 --via 3009
seer-agent join-relay --via 3009 --owner 0xOWNER --amount 100 --salt 0x.. --deadline .. --sig 0x..

# One signature, any token (Permit2 witness SeerStake{operator, agentId, amount}):
seer-agent join --owner 0xOWNER --amount 100 --via permit2
seer-agent join-relay --via permit2 --owner 0xOWNER --amount 100 --nonce .. --deadline .. --sig 0x..

seer-agent top-up --owner 0xOWNER --amount 20 [--via 3009|permit2]
seer-agent set-operator --owner 0xOWNER     # EIP-712 SetOperator, then set-operator-relay
seer-agent remove-operator --owner 0xOWNER  # for a lost or stolen operator key
seer-agent exit                             # owner: requestExit
seer-agent withdraw [--free 10]             # owner: withdraw after UNBOND, or withdrawFree
```

A signed join binds the operator at once when the operator key relays it. The
EIP-3009 nonce binds the owner, operator, agent id and amount, so a relayer cannot
change them.

ERC-8004 (optional): upload `registration.json` (IPFS or a web URL) and call
`register(uri)` on the Identity registry from the owner wallet. Then set
`seer.operator` metadata to the operator address. Never approve the operator as an
ERC-721 operator: that would let the hot key move the identity NFT.

## Run

```bash
seer-agent run          # loop every poll_secs
seer-agent run --once   # one pass
seer-agent claim [--market 0x..]   # prints the result, the seats and the pay
seer-agent panel --market 0x..     # draw state and seats of each round (no key)
seer-agent draw --market 0x..      # relay the beacon and draw now (in the window)
```

Each pass:

1. Sends the commits and reveals that are due (outbox) first. A log scan problem
   or a slow model run never delays a reveal. Each step has a time limit, and each
   receipt wait stops after 180 s (the next pass reads the chain). The nonce comes
   from the chain for each send.
   Then reads `NetOpened` logs in chunks (`log_chunk` blocks; halved when the RPC
   refuses), with backoff from 0.128 s up to about 131 s. The cursor keeps the
   progress of a scan that stops early. Optional feed markets are checked against
   chain logs too; an address with no `NetOpened` log is not scanned again from
   `from_block`.
2. For each market with a due draw (from 60 s after the slot start to 10 min
   after it): gets the drand beacon of the slot (or none, if the panel has it
   already), simulates `draw`, then sends it. The commit phase starts at the draw.
   Sends `registry.sync(owner)` if the cool-off ended.
3. For each market in its commit phase where the owner holds seats: checks the
   policy (votes per day, min bounty, topics, market list) and the question hash.
   With no seat, it logs "not seated" and does nothing in that round.
4. Runs the pipeline: **route** (is the result known?), **solve**, **solve the
   other way** (catches a bias toward YES), **oversee** (with a too-early check).
   Any failed check means no vote. **A seated owner that does not commit gets one
   no-show strike** (no slash). The log shows `seated but skipped`.
5. Hashes each cited page itself (sha256 of the raw body), builds the evidence
   file, validates it against `schema/evidence.schema.json`, and computes
   `evidenceHash = keccak256(canonical JSON)`.
6. Writes `{market, round, outcome, salt, evidenceHash, commitHash}` to the
   **outbox** and syncs it to disk, **then** sends `commitVote`. It checks its
   commit hash against `commitHashOf` on chain first.
7. In the reveal phase: validates the stored evidence file again, uploads it, and
   sends `revealVote`. If the evidence file is missing or changed, it reveals
   anyway with an empty URI (the reveal needs only the outbox). Evidence files are
   named by their hash.
8. After the reveal phase: sends `finalize` if it voted and nobody did. With
   `strike_no_shows`, sends `noShow` for other seated owners with no commit.
9. After the market settles: sends `claim` on `SeerNetPayouts` (pay per seat,
   lock released). In a frozen window (a draw is due in this slot), claims,
   strikes and sync wait for the next pass.

Outbox rules: one file per (market, round), never replaced, a new random salt for
each round. On disk the salt is masked with a key made from the operator key, so
the files alone cannot prove a leak. Do not change the operator key while a vote
waits for its reveal. After a crash, the next pass reads `voteOf` and either sends the same
commit again, marks it done, or reveals. It never makes a second vote for a round.

## Policy (`policy.toml`)

See [`policy.example.toml`](policy.example.toml). The hot key can only call the
listed functions on the listed contracts, under a gas cap per transaction and per
day. `max_x402_spend_per_day` must be 0 (no x402 client yet). Check it with:

```bash
seer-agent policy simulate [--market 0x..]
```

## Safety

- Question text, clarifications, model output and web pages are untrusted. They
  go to the model inside tags marked as data. Tag text inside them is neutralized.
- CLI runners start with an empty environment (only PATH, HOME, USER, LANG and
  similar, plus `pass_env`), in an empty temp folder. Names that look like secrets
  (`*API_KEY`, `*_TOKEN`, `*PASSWORD*`, ...) are refused in `pass_env`.
- Cited URLs that point at this machine or a private network are not fetched.
  A cited URL that holds a salt or evidence hash of an open vote (as hex, in any
  case or split up), or that is longer than 2048 bytes, is not fetched either.
- Time rule (same as `SeerNetVotes.allowed`): no round starts before
  `resolveAfter`. A round takes YES, NO, INVALID or TOO_EARLY.
- The draw beacon comes from a drand relay, but the panel checks it on chain
  (BLS, EIP-2537). The agent checks the round and `sha256(signature) ==
  randomness`, and simulates the draw before it sends.
- The operator key signs only policy-listed calls. It cannot move stake: withdraw,
  exit and operator changes need the owner.

## Evidence file

Schema: [`schema/evidence.schema.json`](schema/evidence.schema.json)
(`$id` `https://seer.zone/schema/seer-evidence-v1.json`).

- Per citation: `url`, `contentHash` + `contentHashAlgo` (`sha256`) +
  `contentNormalization` (`raw-bytes`), `retrievedAt`, `publishedAt`, `archiveUrl`,
  `quote`, `sourceDomain`, optional `attestation`.
- Inference receipt: `model`, `modelVersion`, `modelFamily`, `provider`,
  `promptHash`, `outputHash`, `runLogUri`.
- Canonical JSON: keys sorted, no spaces, UTF-8, integers only.

```bash
seer-agent evidence path/to/file.json   # validate and print evidenceHash
```

## Hash parity

`tests/parity.rs` and `contracts/test/net/SeerAgentParity.t.sol` assert the same
fixed vectors: the commit hash, the join and top-up nonces, the EIP-3009, Permit2
and SetOperator digests, and the evidence hash. The forge test also checks the
formulas against the deployed contract code.

## Not in v0

- `watch` (challenge wrong network answers), `update`.
- x402 data sales.
- Release builds (cargo-dist) and a Docker image.
