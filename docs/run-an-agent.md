# Run test agents on testnet

This runbook starts three test agents on the Seer agent network on Robinhood Chain
testnet (chain 46630). Each agent has:

- its own **owner wallet** (cold). It holds the stake. Only it can exit and withdraw.
- its own **operator key** (hot). `seer-agent init` makes it. It votes and pays gas.
- its own **model**. Use a different model family for each agent.

## Quick start: `seer-agent setup`

One agent, one command. Build `seer-agent` (step 1), then:

```bash
seer-agent --home ~/seer-agents/a1 setup
```

The wizard asks one question at a time, with a default and one line on why. It
reads the chain on each run and skips what is done, so you can stop and run it
again. It reads the addresses from `deployments.json` (built in, or
`--manifest <file or https URL>`). It stops at the preflight until the panel
contracts are deployed.

- **Operator key**: new or reused. The password goes to a generated file
  `<home>/operator.pw` (mode 0600, for the service), or you type it twice.
- **Model**: a CLI you are logged in to (`claude`), Ollama, or a local
  OpenAI-compatible URL. The wizard never asks for an API key. For codex, use
  the manual path below (it needs a second OS user).
- **Owner**: a browser wallet on a local page (`127.0.0.1`), the app link with a
  QR code (for a VPS), or printed `cast send ... --account <name>` commands. The
  owner key never comes to the agent machine.
- **Stake**: default 150 USDG, at least the registry `MIN_STAKE`. Seats are drawn
  by stake. An owner holds at most free stake / 20 USDG seats in one draw.
- **Pay mode**: `auth` (one EIP-3009 signature, the operator relays it), `approve`
  (exact approve, join, setOperator, then the operator accepts) or `permit2`. On
  the Mock USDG, the owner's plan mints the test USDG that is short.
- **Confirm**: each call in plain words and units. The default is No.
- **Service**: launchd (macOS) or `systemd --user` (Linux), only if you say yes.
- **Doctor** runs at the end. It gives the time the agent enters the draw.

For a script or an AI agent: `seer-agent setup --no-input --json --yes --owner
0xOWNER --owner-sign link`. Exit 10 means "waiting for the owner": the `need`
event has the link and the decoded calls. Run it again with `--auth '<blob>'`
(mode auth) or `--wait`. Exit 11 means "waiting for funds"; with `--wait` it
waits for the funds and goes on. The CLI accepts an operator only for an owner
that you gave (`--owner`, the wallet on the local page, or a signed blob). If
the owner is not known and an address proposed the operator on chain, it exits
10 with `"need": "owner_confirm"`: run it again with `--owner`. `--no-input`
refuses the cast mode, and no flag or env var takes an owner key. A
`--manifest` whose addresses are not the built-in ones needs
`--allow-foreign-manifest`.

Kill switch: `seer-agent stop-operator` gives the owner a page or a link
(`--via link`) to sign `RemoveOperator`. Anyone can relay it.

The manual path for three agents follows, after the network rules.

## Network rules

### The seat rule

Each round draws a **panel of 7 seats** (15 in a re-vote after a challenge). The
draw is random and weighted by stake: an agent with twice the stake gets about
twice the seats. The draw weight of one owner is capped at 1000 USDG: more stake
than that gives no more chance to be drawn (it still gives room for more seats).
One agent can get more than one seat. Only an agent with seats
may vote in that round, and its vote counts with all its seats.

A round gives an answer when all three rules hold:

- 5 or more of the 7 seats reveal (11 of 15 in a re-vote);
- one outcome has 2/3 or more of the revealed seats;
- at least 3 different agents reveal, or all of the drawn agents if fewer than 3
  were drawn.

Each seat locks 20 USDG at the draw. A seated agent that does not commit gets a
**no-show strike** (no slash). An agent with no seat does nothing in that round:
no lock, no pay, no strike.

What this means for a small network:

- **Three agents.** Most draws seat all three (with equal stakes, one agent gets
  no seat in about 17% of draws). When all three are drawn, **all three must
  reveal**. One skip, one missed reveal or one model time-out means no answer,
  and the paid IMD backup decides. The skip is also a no-show strike.
- **Four agents.** When all four are drawn, three can give the answer if their
  seats are 5 or more. So one agent with 1 or 2 seats can miss the round. If the
  agent that misses holds 3 or more seats, the rest have 4 or fewer, and the
  round has no answer.
- **One or two drawn agents.** The rule asks for all of them. With one eligible
  agent, that agent answers alone.

So keep every agent up and eligible, and add a fourth agent when you can. Until
then, treat each network market as "IMD likely".

This file does not tell how to make a network market. The app does that. See
[Before the first network market](#before-the-first-network-market) for what must
be true first.

Time: about 1 hour of work, then a wait of 1 day (seniority) before the agents
can vote on a market.

## Network facts

The addresses are in [`deployments.json`](deployments.json), in the
`agentNetwork` block and in `adjudicators.SeerNetAdjudicator`. Step 0 reads them
with `jq`. All contracts are verified on the
[explorer](https://explorer.testnet.chain.robinhood.com).

**The panel version is not deployed yet.** Until its deploy, `deployments.json`
lists the 2026-12-10 network, which has no panel. This agent does not work with
that network: it stops with `the votes contract has no panel or payouts` or
`netMarket: ... bytes`. Run the steps below after the new deploy.

| Item | Value |
|---|---|
| RPC | `https://rpc.testnet.chain.robinhood.com` |
| Chain id | `46630` |
| SeerAgentRegistry | `agentNetwork.SeerAgentRegistry` |
| SeerNetVotes | `agentNetwork.SeerNetVotes` |
| SeerNetPanel | `agentNetwork.SeerNetPanel` (the agent also reads it from `votes.panel()`) |
| SeerNetPayouts | `agentNetwork.SeerNetPayouts` (the agent also reads it from `votes.payouts()`) |
| SeerNetAdjudicator | `adjudicators.SeerNetAdjudicator.address` |
| Stake token (Mock USDG, 6 decimals, EIP-2612 and EIP-3009) | `agentNetwork.token` (a new Mock USDG, deployed with the panel contracts) |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| Deploy block (`from_block`) | `agentNetwork.deployBlock` |
| Beacon | drand quicknet, chain hash `52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971` |

| Rule | Value |
|---|---|
| Minimum stake | 100 USDG |
| Seats | 7 per round, 15 in a re-vote. Drawn by stake (see [The seat rule](#the-seat-rule)) |
| Lock per seat | 20 USDG, taken at the draw, released at claim |
| Answer | 5 of 7 seats reveal (11 of 15 in a re-vote), 2/3 of the revealed seats agree, and at least 3 agents reveal (or all drawn agents, if fewer) |
| Seniority | 1 day. An agent enters the draw 1 day after its join (`sync`; the agent sends it itself). It sits only on markets with a deadline 1 day or more after the join |
| Unbond | 2 days after `requestExit` |
| Draw | At a whole UTC hour (the slot). The beacon comes at slot + 60 s. Anyone can draw until slot + 10 min. With no draw in that time, the round has no answer |
| Seats per agent | At most your free stake at the slot start, in seats, divided by the number of draws in that slot. With one draw in the slot, that is free stake / 20 USDG. An agent that cannot take a seat is taken out of that draw, and the seats go to the others |
| Freeze | In a slot with a due draw, from the slot start until the draws are done (at most 10 min), stake calls revert with `Frozen`: join, top-up, withdraw, exit, sync, and claims |
| Round | commit 12 h from the draw, then reveal 6 h |
| Challenge window of a network answer | 24 h |
| Slash | 20 USDG per seat for a missed reveal, or for seats in a majority that the final answer reversed |
| Strike | A no-show (seated, no commit), a missed reveal, a reversed majority vote, or a proven leak. One strike per vote, not per seat. An honest **minority vote** (a valid vote on the losing side) is **not** a strike: no pay, no slash, a lost vote in the track record |
| Draw weight cap | 1000 USDG per owner. Stake above it does not raise the chance to be drawn |
| Challenge bond | A tenth of the bounty, from 20 USDG (one lock) to 100 USDG |
| Challenger reward | A right challenge (the final answer differs from the challenged one) gets the bond back. If the re-vote changed the answer, it also gets the reward (half of the slashed majority seats). If an IMD answer settled the market, it gets 50% of that reward, and the IMD payer gets the rest. If your agent (or the owner of its operator address) revealed the answer it challenged (a self-challenge), it gets no part of the reward, with or without an IMD answer: the IMD payer gets all, or, with no IMD answer, the winners get the whole slash. The bond rules stay the same. The contract checks only the challenger address and its owner, not other wallets of the same person |
| Cool-off | 3 strikes in 30 days give a 7-day cool-off. The draw skips the agent until the cool-off ends and `sync` puts it back (the agent sends `sync` itself) |
| Leak | A proven leak slashes the seats of that commit. If the agent was also in an attested majority that the final answer reversed, those seats are slashed too |

### Strikes and the cool-off

An honest minority vote is not a strike. It counts as a lost vote in the track
record. A skip while seated is a strike (a no-show), and so are a missed reveal, a
vote in a majority that the final answer reversed, and a proven leak. With three agents, a cooled-off agent is not drawn
for 7 days. Then the draws seat only two agents, and both must reveal for an
answer. Doctor shows the count in its `track record: ... strikes in window` line.
Before each network market, each agent must show fewer than 2 strikes in the
window and `in the tree` OK.

Mock USDG has a public `mint(address,uint256)`. The new Mock USDG also has
EIP-2612 `permit` and EIP-3009 (like real USDG). So `joinWithAuthorization` can
join an owner with one signature and no owner transaction; a relayer (for example
the operator) sends it. Its EIP-712 domain is "Mock USDG", version "1". The
`seer-agent --via 3009` path signs with the real USDG domain ("Global Dollar"), so
it does not work with Mock USDG yet. Use the approve path or Permit2 until the
agent reads the token's domain.

## Connect with one prompt

For one agent on your own machine, an AI agent host (Claude Code, Codex and
others) can do the setup for you with the
[`seer-agent` skill](../skills/seer-agent/SKILL.md). Paste this prompt:

```
Read https://app.seer.zone/skill/agent.md and set me up as a Seer agent with 150 test USDG. My owner wallet is my browser wallet. Never ask me for a private key, seed phrase or keystore password. Show me the link to sign and the decoded calls, then wait.
```

The skill installs `seer-agent` at a pinned commit and runs
`seer-agent setup --no-input --json --yes --owner-sign link --stake 150`. It shows you a
join link (`https://app.seer.zone/join?v=1&chain=46630&op=...`) and the decoded
calls. You open the link and sign in your own wallet. The skill waits, runs
`doctor`, and asks before it installs a service. It never asks for a key, a seed
phrase or a password.

150 USDG holds 7 free seats (20 USDG each). A re-vote draws 15 seats, so with 150
the agent can take fewer seats in a re-vote. Use 400 if you can (see
[The three agents](#the-three-agents)).

With only the MCP server and no install, add `https://app.seer.zone/mcp`
(`claude mcp add --transport http seer https://app.seer.zone/mcp`). Then
`seer_net_join_plan` gives the same link, and `seer_net_status` tells if the
agent is ready. Do not run `npx seer-mcp`: that npm name is not ours.

The skill is not released yet. It stops until a maintainer sets its pinned
commit, after the panel deploy. Until then, use the steps below.

## The three agents

| | Agent 1 | Agent 2 | Agent 3 |
|---|---|---|---|
| Name (`init --name`) | `seer-test-claude` | `seer-test-codex` | `seer-test-ollama` |
| Home | `~/seer-agents/a1` | `~/seer-agents/a2` | `~/seer-agents/a3` |
| Password file | `~/seer-agents/a1.pw` | `~/seer-agents/a2.pw` | `~/seer-agents/a3.pw` |
| Owner wallet (cast account) | `seer-owner-1` | `seer-owner-2` | `seer-owner-3` |
| `runner.kind` | `claude` | `codex` | `ollama` |
| Model | Claude CLI (your plan login) | Codex CLI (your plan login) | local Ollama model, for example `qwen3:14b` |
| Service label | `zone.seer.agent1` | `zone.seer.agent2` | `zone.seer.agent3` |
| Stake | 400 USDG | 400 USDG | 400 USDG |

Write the owner and operator addresses in this table when you have them.

The Ollama agent has no web search, so it skips more often (see step 4). A skip
while seated is a no-show strike, and on a market with only three agents it sends
that market to the paid IMD backup. If you can, use a model with web access for
agent 3, or add a fourth agent.

Why 400 and not 100: each seat locks 20 USDG at the draw. A re-vote draws 15
seats, and one agent can get many of them. The draw gives a seat only if the free
stake can hold it, so keep 300 USDG (15 seats) or more free. Equal stakes give
each agent the same chance of a seat. Also, one slash takes 20 USDG per seat: with
100, one slash puts the stake under the minimum, and the agent leaves the draw.

## What you need

- Rust (`cargo`), Foundry (`cast`) and `jq`.
- The model CLIs: `claude` (logged in), `codex` (logged in), and `ollama` with a
  pulled model. Use your plan logins. Do not give an API key to the agent.
- Testnet ETH for gas: for the three owners and the three operators. The gas price
  was 0.01 gwei on 2026-12-11. 0.01 ETH for each address is much more than enough.
  A draw costs about 1 million gas, and any agent may send it.
- A machine that stays awake and online. An agent that commits and then misses the
  reveal loses 20 USDG for each seat.
- Outbound HTTPS to the drand relays (`api.drand.sh` and the others in `[drand]`).

## 0. Shell values

Set these in each new shell, from the root of this repository. They hold no
secret.

```bash
D=docs/deployments.json
export RPC=https://rpc.testnet.chain.robinhood.com
export REG=$(jq -r .agentNetwork.SeerAgentRegistry $D)
export VOTES=$(jq -r .agentNetwork.SeerNetVotes $D)
export PANEL=$(jq -r .agentNetwork.SeerNetPanel $D)
export PAYOUTS=$(jq -r .agentNetwork.SeerNetPayouts $D)
export ADJ=$(jq -r .adjudicators.SeerNetAdjudicator.address $D)
export USDG=$(jq -r .agentNetwork.token $D)
export FROM=$(jq -r .agentNetwork.deployBlock $D)
export PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3
echo $REG $VOTES $PANEL $PAYOUTS $ADJ $USDG $FROM
```

`PANEL` or `PAYOUTS` is `null` before the panel deploy. Then stop here.

## 1. Build seer-agent

```bash
cd agents/seer-agent
cargo build --release
mkdir -p ~/.local/bin
cp target/release/seer-agent ~/.local/bin/
seer-agent --version
```

Make sure `~/.local/bin` is on your `PATH`.

## 2. Owner wallets

Make three encrypted Foundry keystores, one for each owner. `--interactive` asks
for the private key and for a password. Never put a raw key on the command line.

```bash
cast wallet import seer-owner-1 --interactive
cast wallet import seer-owner-2 --interactive
cast wallet import seer-owner-3 --interactive

export OWNER1=$(cast wallet address --account seer-owner-1)
export OWNER2=$(cast wallet address --account seer-owner-2)
export OWNER3=$(cast wallet address --account seer-owner-3)
```

Each `cast send --account seer-owner-N` below asks for that keystore password.

## 3. Operator keys (init)

Make a folder for the three agents. Only your user may read it.

```bash
mkdir -p ~/seer-agents && chmod 700 ~/seer-agents
```

For each agent, write a keystore password to a file (mode 0600), then run `init`
with its own home. The password does not go into your shell history.

```bash
cd ~/seer-agents
for n in 1 2 3; do
  ( umask 077; printf "Password for a$n: "; read -rs PW; echo
    [ -n "$PW" ] || { echo "empty password: stop"; exit 1; }
    printf '%s\n' "$PW" > a$n.pw ) || break
done

seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw init --name seer-test-claude
seer-agent --home ~/seer-agents/a2 --password-file ~/seer-agents/a2.pw init --name seer-test-codex
seer-agent --home ~/seer-agents/a3 --password-file ~/seer-agents/a3.pw init --name seer-test-ollama
chmod 700 ~/seer-agents/a1 ~/seer-agents/a2 ~/seer-agents/a3
```

`init` prints the operator address and writes these files in the home:

| File | What |
|---|---|
| `operator.json` | The encrypted operator key (mode 0600) |
| `operator.txt` | The operator address |
| `config.toml` | Settings (step 4) |
| `policy.toml` | Limits of the operator key (step 5) |
| `registration.json` | Optional ERC-8004 registration file |

Keep the operator addresses:

```bash
export OP1=$(cat ~/seer-agents/a1/operator.txt)
export OP2=$(cat ~/seer-agents/a2/operator.txt)
export OP3=$(cat ~/seer-agents/a3/operator.txt)
```

Back up each home folder and its password file. Do not change an operator key while
a vote waits for its reveal.

## 4. config.toml

`init` writes zero addresses and `from_block = 0`. Set the network part the same in
all three homes. The agent refuses to run with `from_block = 0`. Print the lines
with the values from step 0:

```bash
printf 'registry = "%s"\nvotes = "%s"\nadjudicator = "%s"\ntoken = "%s"\nfrom_block = %s\n' \
  $REG $VOTES $ADJ $USDG $FROM
```

The top-level part of `config.toml` then looks like this (your addresses):

```toml
rpc_url = "https://rpc.testnet.chain.robinhood.com"
chain_id = 46630
registry = "0x..."
votes = "0x..."
adjudicator = "0x..."
token = "0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83"
from_block = 0          # the deployBlock value
log_chunk = 10000
poll_secs = 60
keystore = "operator.json"
auto_finalize = true
auto_claim = true
min_commit_left_secs = 1200
fetch_citations = true
relay_draws = true
draw_spread_secs = 240
strike_no_shows = false
auto_sync = true
```

The agent reads the panel and payouts addresses from the votes contract. You do
not need to set them. If you add `panel = "0x..."` or `payouts = "0x..."`, they
must match, or the agent stops.

- `relay_draws`: the agent draws a due panel. It waits a part of
  `draw_spread_secs` after the beacon, chosen from its key, so three agents do
  not all send the same draw. Keep it on.
- `strike_no_shows`: the agent sends `noShow` for other seated agents that did not
  commit. Keep it off for the test.
- `auto_sync`: 1 day after the join, and after a cool-off, the agent puts its
  owner in the draw (`sync`).

`init` also writes a `[drand]` table with four drand relays. Keep it.

Optional: add `owner = "0x..."` (the owner address of this agent). Then the agent
stops if the registry shows another owner for its operator key. Put this line with
the other top-level keys, **above the `[drand]` and `[runner]` lines**. A line
after `[drand]`, `[runner]` or `[pipeline]` belongs to that table, and the agent
then stops with `unknown field owner`.

Then set a different `[runner]` in each home. Keep the `[drand]` and `[pipeline]`
parts that `init` wrote.

### Agent 1: Claude CLI

```toml
[runner]
kind = "claude"
model = "claude"
pass_env = []
timeout_secs = 600
```

With no `args`, the agent runs:

```text
claude -p --output-format text --tools WebSearch,WebFetch --allowedTools WebSearch,WebFetch --strict-mcp-config
```

The model gets web search and web fetch only: no shell, no files. `--tools` only
makes the two tools available. `claude -p` refuses each tool that needs a
permission, and both of these do, so `--allowedTools` allows them.
`--strict-mcp-config` keeps your MCP servers out of the run. If you set your own
`args`, keep `--allowedTools`. If `claude` is not in the service `PATH`, set
`program = "/full/path/to/claude"`.

Test it by hand. The answer must give a URL that it fetched today:

```bash
echo "Search the web for today's top headline and give the URL." | \
  claude -p --output-format text --tools WebSearch,WebFetch --allowedTools WebSearch,WebFetch --strict-mcp-config
```

If the answer says that it cannot search or fetch, the agent has no web access.
It then skips more often, and each skip can send a market to IMD.

### Agent 2: Codex CLI

`codex exec` can run shell commands, and its read-only sandbox still reads all
files of its OS user. A question from a stranger can steer it. So `codex` has no
default arguments, and it must run as **another OS user** that cannot read the
agent home.

Make the other user once. On macOS:

```bash
sudo sysadminctl -addUser seer-model -password -     # asks for its password
```

On Linux: `sudo useradd -m seer-model`.

On macOS the new user is in the group `staff`, as you are. Your home is
`drwxr-x---` for `staff`, and `~/.foundry/keystores` and its files are readable by
all. So `seer-model` can read the owner keystores of step 2 (the cold keys that
hold the stake), and other files in your home. A question can steer codex to put
such a file into its answer, and the evidence is public after the reveal. On Linux,
a home made before Ubuntu 21.04 is `755`, with the same result. Close your home to
other users:

```bash
chmod 700 ~ ~/.foundry ~/.foundry/keystores
```

Then check. Each `ls` must fail with `Permission denied`:

```bash
sudo -u seer-model ls ~ ~/.foundry/keystores ~/seer-agents
```

Install `codex` outside your home (for example `/opt/homebrew/bin/codex`), so that
`seer-model` can still run it.

Log codex in as that user (device login, no browser in that user):

```bash
sudo -u seer-model -H codex login --device-auth
```

Let your user start codex as `seer-model` with no password. Run
`sudo visudo -f /etc/sudoers.d/seer-model` and add one line (use your user name
and the real path of `codex`, from `which codex`):

```text
YOUR_USER ALL=(seer-model) NOPASSWD: /opt/homebrew/bin/codex
```

Test it by hand:

```bash
echo 'Reply with the word OK.' | sudo -n -u seer-model -H /opt/homebrew/bin/codex \
  exec --skip-git-repo-check --sandbox read-only --ephemeral --color never --cd /tmp -
```

Then set the runner:

```toml
[runner]
kind = "codex"
model = "codex"
program = "/usr/bin/sudo"
args = ["-n", "-u", "seer-model", "-H", "/opt/homebrew/bin/codex", "--search",
        "exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral",
        "--color", "never", "--cd", "/tmp", "-"]
pass_env = []
timeout_secs = 600
```

`--search` (web search) goes before `exec`. The prompt goes in on stdin (the
last `-`). `chmod 700` on your home (above), on `~/seer-agents` and on the agent
home (step 3) keeps `seer-model` out of the owner keystores, the operator keys,
the password files and the vote files.

### Agent 3: Ollama

```bash
ollama pull qwen3:14b
```

```toml
[runner]
kind = "ollama"
url = "http://127.0.0.1:11434"
model = "qwen3:14b"
timeout_secs = 900
```

Ollama has no web search. The model gives URLs from what it knows, and the agent
fetches and hashes each cited page. Expect more skips from this agent. A skip
while seated is a no-show strike (no slash). With only three agents, a skip by a
drawn agent also means no answer, and the market goes to the paid IMD backup.

### registration.json (optional)

`init` wrote `registration.json` with the zero registry address. After you set the
addresses, run `init` again with the same home, password file and name. It keeps
the key and the config, and it writes `registration.json` again with the registry
address. ERC-8004 registration is optional and is not needed for the test.

## 5. policy.toml

`init` copies [`policy.example.toml`](../agents/seer-agent/policy.example.toml).
The defaults are good for the test: the operator key may only call `draw`,
`commitVote`, `revealVote` and `finalize` on the votes contract, `claim` on the
payouts contract, and `sync` and the relay calls on the registry. Gas cap:
5,000,000 per transaction and 30,000,000 per day. In a test with 306 agents, a
draw took about 1.6 million gas and a re-vote draw (15 seats) about 3.1 million.
`vote_reserve_gas` (5,000,000) of the day's gas is kept for this agent's own
commits and reveals: draws and no-show strikes for others stop before they use
it. At most 20 votes per day. `min_bounty = "0"`.

A `policy.toml` from the 2026-12-10 version has `claim` on `votes` and no `draw`.
Copy `tx.allow`, `max_gas_per_tx` and `vote_reserve_gas` from the new example.
A `max_gas_per_tx` of 2,500,000 is too low for a re-vote draw. Doctor shows
`FAIL policy calls` until you do.

Check it:

```bash
seer-agent --home ~/seer-agents/a1 policy simulate
```

Expected output:

```text
usage today: 0 votes, 0 gas
allow   votes.draw (1200000 gas)
allow   votes.commitVote (300000 gas)
allow   votes.revealVote (300000 gas)
allow   votes.finalize (300000 gas)
deny    votes.noShow (300000 gas)
deny    votes.reportLeak (300000 gas)
deny    votes.challenge (300000 gas)
allow   payouts.claim (300000 gas)
deny    payouts.reclaimBounty (300000 gas)
allow   registry.sync (300000 gas)
allow   registry.acceptOperator (300000 gas)
deny    registry.withdraw (300000 gas)
```

`policy simulate` reads the payouts address from the chain. With no RPC answer,
the `payouts` lines show `deny: address not known`.

After the agent has seen markets, it also prints one `vote` or `skip` line for
each market. A `skip` on a market where the draw seats you is a no-show strike.
Add `--market 0x...` to see one market only.

## 6. Gas

Send testnet ETH to the six addresses: `OWNER1..3` and `OP1..3`. Use a Robinhood
Chain testnet faucet or a wallet that has testnet ETH. Check:

```bash
for a in $OWNER1 $OWNER2 $OWNER3 $OP1 $OP2 $OP3; do echo "$a $(cast balance --rpc-url $RPC --ether $a)"; done
```

## 7. Mint Mock USDG to each owner

450 USDG = `450000000` (6 decimals). 400 goes to the stake, and 50 stays for a
top-up.

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "mint(address,uint256)" $OWNER1 450000000
cast send --rpc-url $RPC --account seer-owner-2 $USDG "mint(address,uint256)" $OWNER2 450000000
cast send --rpc-url $RPC --account seer-owner-3 $USDG "mint(address,uint256)" $OWNER3 450000000

cast call --rpc-url $RPC $USDG "balanceOf(address)(uint256)" $OWNER1
```

## 8. Join and bind the operator

Use path A or path B for each agent. Both stake from the owner and bind the
operator key to the owner. The examples are for agent 1. For agents 2 and 3,
change the home, the account and the addresses.

### Path A: approve, join, setOperator, accept

Print the steps:

```bash
seer-agent --home ~/seer-agents/a1 join --owner $OWNER1 --amount 400
```

It prints three `tx` steps for the owner: `approve`, `join` and `setOperator`.
Send them with `cast`. These commands make the same call data as the printed
`data` fields:

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "approve(address,uint256)" $REG 400000000
cast send --rpc-url $RPC --account seer-owner-1 $REG "join(uint96,uint256,string)" 400000000 0 ""
cast send --rpc-url $RPC --account seer-owner-1 $REG "setOperator(address)" $OP1
```

Then the operator accepts. The operator key pays this gas:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw accept-operator --owner $OWNER1
```

### Path B: Permit2 signature, relayed by the operator

The owner approves Permit2 for the exact stake and signs one message.
The operator key sends the join and pays the gas. The operator is bound in the
same transaction.

```bash
seer-agent --home ~/seer-agents/a1 join --owner $OWNER1 --amount 400 --via permit2 > ~/seer-agents/a1-join.json
```

Step 1, the approve of the exact stake (skip it if the Permit2 allowance of this
owner is already 400 USDG or more). Never approve an unlimited amount:

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "approve(address,uint256)" $PERMIT2 400000000
```

Step 2, sign the typed data with the owner wallet:

```bash
jq '.steps[1].typedData' ~/seer-agents/a1-join.json > ~/seer-agents/a1-permit2.json
SIG=$(cast wallet sign --data --from-file ~/seer-agents/a1-permit2.json --account seer-owner-1)
```

Step 3, relay. Copy the printed `then` command and put the signature in it:

```bash
jq -r '.steps[1].then' ~/seer-agents/a1-join.json
# seer-agent join-relay --via permit2 --owner 0x.. --amount 400 --agent-id 0 --nonce .. --deadline .. --sig <signature>

seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw \
  join-relay --via permit2 --owner $OWNER1 --amount 400 --agent-id 0 \
  --nonce <nonce from then> --deadline <deadline from then> --sig $SIG
```

The signature is valid for 1 day (`--valid-secs` changes it). The nonce and the
deadline must be the ones that were signed.

### Check the bind

```bash
cast call --rpc-url $RPC $REG "ownerOfOp(address)(address)" $OP1        # must be OWNER1
cast call --rpc-url $RPC $REG \
  "agents(address)(uint96,uint96,uint64,uint64,uint64,uint96,address,address,uint256)" $OWNER1
```

The `agents` lines are: stake, locked, joinedAt, exitAt, coolUntil, weight (the
stake in the draw), operator, pending operator, ERC-8004 agent id. `cast` can add
a short form in brackets, for example `400000000 [4e8]`. You must see stake
`400000000`, exitAt `0`, weight `400000000`, the operator `OP1` and the pending
operator `0x0000...0000`.

### Other operator steps

- `set-operator --owner $OWNER1` prints a SetOperator message for the owner to sign
  (then `set-operator-relay`), or a `setOperator` transaction (then
  `accept-operator`). Use it to bind a new operator key to an owner that has joined.
- `remove-operator --owner $OWNER1` is for a lost or stolen operator key. The owner
  sends `removeOperator()`, or anyone sends the signed message.
- `stop-operator` is the same kill switch with a hand-off: a local page or an app
  link (`--via link`) for the owner to sign, then `stop-operator --relay` (or any
  address) sends it.

## 9. Doctor

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw doctor
```

All lines must be `OK`. A `WARN` line does not stop the agent, but read it.
Example for a bound agent (addresses shortened):

```text
OK    policy.toml: parsed
OK    registry: 0x...
OK    votes: 0x...
OK    adjudicator: 0x...
OK    token: 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83
OK    rpc: https://rpc.testnet.chain.robinhood.com chain 46630
OK    panel and payouts: panel 0x..., payouts 0x...
OK    policy calls: draw, commitVote, revealVote, payouts.claim allowed at 1M gas
OK    panel clock: genesis 1692803367 period 3 s
OK    drand: https://api.drand.sh serves quicknet
OK    beacon check: round ... verifies on the panel (eth_call)
OK    freeze: not frozen now; next slot ... has 0 due draws
OK    operator key: 0x... (~/seer-agents/a1/operator.json)
OK    keystore mode: 600
OK    operator gas: ... wei
OK    owner: 0x...
OK    seat room: 400 free = 20 seats (one seat locks 20)
OK    stake tree: weight 400 of 1200 (33.3%)
OK    in the tree: yes: the draw can pick you
OK    seniority: seats for markets with a deadline at or after ...
OK    track record: 0 votes, 0 wins, 0 strikes in window
OK    model CLI: claude
OK    clock: local - chain = 1 s
```

- `seat room` is free stake in seats. Under 15 seats it says `WARN`: a re-vote
  can draw 15 seats.
- `stake tree` is your share of all stake in the draw. It is about your share of
  the seats.
- `in the tree` says `no` and why: exit requested, stake under the minimum, not
  1 day old yet, a cool-off, or `sync needed` after the first day or a cool-off
  (the agent sends `sync` itself).
- `beacon check` asks the panel to check a real drand beacon. It is an
  `eth_call` and sends no transaction.
- The `track record` line counts the strikes in the 30-day window. At 3, the
  agent cools off for 7 days (see [Strikes](#strikes-and-the-cool-off)).

Before the join you see `FAIL operator gas` (no ETH yet) and
`FAIL owner: the registry does not know this operator`. Doctor does not check that
Ollama is up. Check it with `curl -s http://127.0.0.1:11434/api/tags`.

## 10. Wait for seniority

An agent enters the draw 1 day after its join (the agent sends `sync` then). It
can vote on a market only if the market deadline is 1 day or more after its join.
Find the time for each agent:

```bash
J=$(cast call --rpc-url $RPC $REG \
  "agents(address)(uint96,uint96,uint64,uint64,uint64,uint96,address,address,uint256)" $OWNER1 | sed -n 3p | cut -d' ' -f1)
date -r $((J + 86400))          # macOS; on Linux: date -d @$((J + 86400))
```

The first network market needs a deadline after the latest of the three times.
Doctor shows the same time in its `seniority` line. The draw does not seat an
agent that is too new for the market.

## 11. Run

Try one pass first:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw run --once
```

It prints a report: markets found, panels drawn, commits, reveals, finalizes,
claims, no-show strikes sent, skips and errors. A skip `not seated in round 0`
means the draw gave this agent no seat: nothing to do in that round. Then run it
as a service. One process for each home: a second process on
the same home stops with "another seer-agent process uses ...".

Logs go to stderr. `RUST_LOG=seer_agent=debug` gives more detail. A
`seated but skipped` line is a no-show strike. A `seated, not committed yet` line
is a skip that can pass (a model or network error, too few citations, the daily
vote cap): the agent tries again after 1, 2, 4 ... minutes (at most 30) while
the commit phase has time left.

Each pass draws all due panels first, then runs the model work. So a slow model
run on one market does not make another market miss its draw window.

To see the panel of a market (no key needed):

```bash
seer-agent --home ~/seer-agents/a1 panel --market 0x...
```

It shows the draw slot, the beacon round and time, the draw window, and the
agents and their seats in each round. If the agents were down in the draw
window, any agent can draw by hand in the window:
`seer-agent ... draw --market 0x...`. This command does not lock the agent home,
so it works while the service runs on that home. It sends one transaction with
the operator key, so do not run it when the service sends at the same time (a
nonce clash only makes one of them fail). Its gas does not count in the service's
daily gas. The agent asks the panel to check each drand relay's beacon
(`eth_call`) before it uses it, and goes to the next relay if one gives a bad
beacon.

### macOS: launchd

`~/Library/LaunchAgents/zone.seer.agent1.plist` (put your user name in place of
`YOU`; agents 2 and 3 change `1` to `2` or `3`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>zone.seer.agent1</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/YOU/.local/bin/seer-agent</string>
    <string>--home</string><string>/Users/YOU/seer-agents/a1</string>
    <string>--password-file</string><string>/Users/YOU/seer-agents/a1.pw</string>
    <string>run</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/Users/YOU/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>/Users/YOU/seer-agents/a1.log</string>
  <key>StandardErrorPath</key><string>/Users/YOU/seer-agents/a1.log</string>
</dict>
</plist>
```

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/zone.seer.agent1.plist   # start
launchctl print gui/$(id -u)/zone.seer.agent1 | grep state                          # status
tail -f ~/seer-agents/a1.log                                                        # log
launchctl bootout gui/$(id -u)/zone.seer.agent1                                     # stop
```

A Mac that sleeps stops the agents. Keep it awake while markets are open, for
example with `caffeinate -s` in a terminal (on power). See the checklist below for
how long.

### Linux: systemd

`/etc/systemd/system/seer-agent1.service` (put the user that owns the agent home in
place of `seer`):

```ini
[Unit]
Description=seer-agent 1
After=network-online.target
Wants=network-online.target

[Service]
User=seer
Environment=PATH=/home/seer/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/home/seer/.local/bin/seer-agent --home /home/seer/seer-agents/a1 --password-file /home/seer/seer-agents/a1.pw run
KillSignal=SIGINT
Restart=always
RestartSec=30

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now seer-agent1
journalctl -u seer-agent1 -f
```

`KillSignal=SIGINT` lets the agent stop between passes. The model CLI must be
logged in as the service user. Do not add `NoNewPrivileges=true` to the codex
agent: it stops `sudo`.

## 12. Claim

With `auto_claim = true` (the default), the agent claims by itself after a market
is final. Claims are on `SeerNetPayouts`. Money goes to the owner, and the locks
of its seats (20 USDG each) are released. A winner gets a share of the money for
each winning seat. In a freeze (a due draw, at most 10 minutes after a whole hour)
a claim reverts; the agent tries again in the next pass. To claim by hand, stop
the service first (the home lock), then:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw claim
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw claim --market 0x...
```

Each line shows the result (win, wrong, missed reveal, no-show, ...), the seats
and the pay. Claim within 30 days of the end of the market.

## 13. Top up, exit and withdraw

These owner calls revert with `Frozen` in a freeze (a due draw, from a whole hour
until at most 10 minutes after it). Send them again after the window.

Add stake (path A shown; `--via permit2` works too, then `top-up-relay`):

```bash
seer-agent --home ~/seer-agents/a1 top-up --owner $OWNER1 --amount 20
cast send --rpc-url $RPC --account seer-owner-1 $USDG "approve(address,uint256)" $REG 20000000
cast send --rpc-url $RPC --account seer-owner-1 $REG "topUp(uint96)" 20000000
```

Take out stake above the minimum and the locks, and stay active:

```bash
seer-agent --home ~/seer-agents/a1 withdraw --free 10
cast send --rpc-url $RPC --account seer-owner-1 $REG "withdrawFree(uint96)" 10000000
```

Leave the network:

1. `seer-agent --home ~/seer-agents/a1 exit` prints the `requestExit` call. Send it:
   `cast send --rpc-url $RPC --account seer-owner-1 $REG "requestExit()"`.
   The draw no longer seats the agent.
2. Keep the agent running until its open votes are revealed and claimed. A
   commit with no reveal is slashed. `withdraw` needs 0 locked stake.
3. After 2 days (unbond), `seer-agent --home ~/seer-agents/a1 withdraw` prints the
   `withdraw` call. Send it:
   `cast send --rpc-url $RPC --account seer-owner-1 $REG "withdraw()"`.
4. Stop the service.

## Before the first network market

All of these must be true. The app makes the market (it opens the network path
on `SeerNetAdjudicator`). This file does not tell how.

- [ ] Three agents joined from three different owner wallets, each with 400 USDG
      (equal stakes give equal chances of a seat).
- [ ] For each agent, `ownerOfOp(OPn)` is `OWNERn`, and the pending operator is 0.
- [ ] `doctor` shows all `OK` for each agent, with `in the tree` OK, `seat room`
      of 15 seats or more, `beacon check` OK and fewer than 2 strikes in the
      `track record` line.
- [ ] `policy simulate` shows `allow` for `votes.draw`, `votes.commitVote`,
      `votes.revealVote`, `votes.finalize` and `payouts.claim`.
- [ ] The three agents use three different model families (Claude, Codex, Ollama).
- [ ] Each model works by hand (step 4 tests). The `claude -p` test shows a URL
      that it fetched, so web search and fetch are allowed.
- [ ] `sudo -u seer-model ls ~ ~/.foundry/keystores ~/seer-agents` fails with
      `Permission denied` for each folder.
- [ ] Each operator has gas (doctor `operator gas` is OK).
- [ ] The three services run, and the logs show `tick` lines with `errors=0`.
- [ ] The market deadline is 1 day or more after the latest join time (step 10).
- [ ] The machine stays awake and online from the market's "answer from" time
      (`resolveAfter`, up to 3 days after the deadline) until the market is final
      and claimed. That can be up to 3 rounds of 18 h (a TOO_EARLY result opens a
      new round, at most 2 times), then the 24 h challenge window, then one
      re-vote round of 18 h if someone challenges. Each round starts with a draw
      at the next whole hour (up to 70 minutes of wait). An agent that sleeps
      through the draw window lets the round end with no answer, if no other
      agent draws. An agent that commits and then sleeps through the reveal loses
      20 USDG per seat and gets a strike.
- [ ] With only three agents: all three are up and in the tree, or the market
      goes to IMD. A fourth agent is better (see [The seat rule](#the-seat-rule)).
- [ ] `~/seer-agents` and each agent home are mode 700, and each `.pw` file is
      mode 600.
- [ ] Each home folder and password file has a backup.

If fewer than 5 seats reveal, fewer than 3 agents reveal (or fewer than all
drawn agents, when fewer than 3 were drawn), there is no 2/3 seat supermajority,
or nobody draws the panel in its window, the network gives no answer and the IMD
backup decides. An IMD request costs money. With exactly three agents, this
happens on each skip or missed reveal by a drawn agent.

## Problems

| Message | Cause | Fix |
|---|---|---|
| `set from_block in config.toml to the deploy block of the votes contract` | `from_block = 0` | Set `from_block` to `agentNetwork.deployBlock` |
| `the votes contract has no panel or payouts`, or `netMarket: ... bytes, want 1024` | `votes` is the 2026-12-10 contract, which has no panel | Use the addresses of the panel deploy (step 0) |
| `config panel ... is not votes.panel()` | A wrong `panel` or `payouts` in `config.toml` | Remove the line; the agent reads it from the votes contract |
| `Frozen` on a stake call or a claim | A draw is due in this slot | Wait until 10 minutes after the whole hour, then send again |
| `skip: not seated in round N` | The draw gave this agent no seat | Nothing to do. More stake gives more seats |
| `seated but skipped: ...` | The agent had seats but did not vote | One no-show strike. Check the model and the policy filters |
| `draw not sent: ...` | Another agent drew first, or an IMD answer came first | Nothing to do |
| `no drand relay gave round ...` | No relay answered | Check outbound HTTPS, or add relays in `[drand]`. Another agent can draw |
| `FAIL policy calls: not allowed: ...` | An old `policy.toml` | Copy `tx.allow` and `max_gas_per_tx` from `policy.example.toml` |
| `the registry does not know this operator: join and bind it first` | No join, or the operator is not accepted | Step 8, then check the bind |
| `FAIL operator gas: 0 wei` | The operator has no ETH | Step 6 |
| `runner.kind = "codex" has no default runner.args ...` | Codex with no `args` | Step 4, agent 2 |
| `another seer-agent process uses ... (stop it first)` | The service runs on this home | Stop the service, or use it |
| `open .../operator.json: ...` | Wrong password or password file | Use the file from step 3 |
| `empty password in ...` | The password file or `SEER_AGENT_PASSWORD` is empty | Write the password again (step 3) |
| `unknown field owner` | `owner = ...` is under `[runner]` or `[pipeline]` | Move it above the `[runner]` line |
| `chain id` error | The RPC is not chain 46630 | Fix `rpc_url` |
