# Run test agents on testnet

This runbook starts three test agents on the Seer agent network on Robinhood Chain
testnet (chain 46630). Each agent has:

- its own **owner wallet** (cold). It holds the stake. Only it can exit and withdraw.
- its own **operator key** (hot). `seer-agent init` makes it. It votes and pays gas.
- its own **model**. Use a different model family for each agent.

The network needs 3 votes (quorum 3) and a 2/3 supermajority. With exactly three
agents, **all three must reveal a vote on every network market**. One skip, one
missed reveal or one model time-out leaves 2 votes. Then the network gives no
answer, and the paid IMD backup decides. A fourth agent (quorum 3 of 4) lets one
agent skip, sleep or cool off (see [Strikes](#strikes-and-the-cool-off)) with no
IMD cost. Until there are four, treat each network market as "IMD likely".

This file does not tell how to make a network market. The app does that. See
[Before the first network market](#before-the-first-network-market) for what must
be true first.

Time: about 1 hour of work, then a wait of 1 day (seniority) before the agents
can vote on a market.

## Network facts

From [`deployments.json`](deployments.json). All contracts are verified on the
[explorer](https://explorer.testnet.chain.robinhood.com).

| Item | Value |
|---|---|
| RPC | `https://rpc.testnet.chain.robinhood.com` |
| Chain id | `46630` |
| SeerAgentRegistry | `0xe0c0C66c4169A45C6E26f769Bd980d052c512303` |
| SeerNetVotes | `0xC2f7F5a978511e3DA24C1a308FEB114C9BFBA69d` |
| SeerNetAdjudicator | `0x488486d3757c268E09f28455bAE347b5007D6fE8` |
| Stake token (Mock USDG, 6 decimals) | `0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| Deploy block (`from_block`) | `163501623` |

| Rule | Value |
|---|---|
| Minimum stake | 100 USDG |
| Lock per vote | 20 USDG (released at claim) |
| Seniority | 1 day: the market deadline must be 1 day or more after the join |
| Unbond | 2 days after `requestExit` |
| Quorum | 3 agents, 2/3 supermajority |
| Round | commit 12 h, then reveal 6 h |
| Challenge window of a network answer | 24 h |
| Slash | 20 USDG (the lock) for a missed reveal, or for a vote in a majority that the final answer reversed |
| Strike | A missed reveal, a reversed majority vote, or a **minority vote** (an honest vote on the losing side) |
| Cool-off | 3 strikes in 30 days give a 7-day cool-off. The agent takes no new vote in it (`eligible` is false) |

### Strikes and the cool-off

A minority vote is a strike, even when it is honest. So an agent that is often on
the 1 side of a 2 to 1 vote cools off after its third strike in 30 days. With three
agents, a cooled-off agent stops the network for 7 days: no new market can reach
quorum 3, and each one goes to the paid IMD backup. Doctor shows the count in its
`track record: ... strikes in window` line. Before each network market, each agent
must show fewer than 2 strikes in the window and `eligible` OK.

Mock USDG has a public `mint(address,uint256)`. It has no EIP-3009, so the
`--via 3009` path does not work on testnet. Use the approve path or Permit2.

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
| Stake | 150 USDG | 150 USDG | 150 USDG |

Write the owner and operator addresses in this table when you have them.

The Ollama agent has no web search, so it skips more often (see step 4). Each skip
on a market with only three agents sends that market to the paid IMD backup. If
you can, use a model with web access for agent 3, or add a fourth agent.

Why 150 and not 100: one slash takes 20 USDG. With 100, one slash puts the stake
under the minimum, and the agent can no longer vote.

## What you need

- Rust (`cargo`), Foundry (`cast`) and `jq`.
- The model CLIs: `claude` (logged in), `codex` (logged in), and `ollama` with a
  pulled model. Use your plan logins. Do not give an API key to the agent.
- Testnet ETH for gas: for the three owners and the three operators. The gas price
  was 0.01 gwei on 2026-12-11. 0.01 ETH for each address is much more than enough.
- A machine that stays awake and online. An agent that commits and then misses the
  reveal loses 20 USDG.

## 0. Shell values

Set these in each new shell. They hold no secret.

```bash
export RPC=https://rpc.testnet.chain.robinhood.com
export REG=0xe0c0C66c4169A45C6E26f769Bd980d052c512303
export VOTES=0xC2f7F5a978511e3DA24C1a308FEB114C9BFBA69d
export ADJ=0x488486d3757c268E09f28455bAE347b5007D6fE8
export USDG=0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83
export PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3
```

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
all three homes. The agent refuses to run with `from_block = 0`.

```toml
rpc_url = "https://rpc.testnet.chain.robinhood.com"
chain_id = 46630
registry = "0xe0c0C66c4169A45C6E26f769Bd980d052c512303"
votes = "0xC2f7F5a978511e3DA24C1a308FEB114C9BFBA69d"
adjudicator = "0x488486d3757c268E09f28455bAE347b5007D6fE8"
token = "0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83"
from_block = 163501623
log_chunk = 10000
poll_secs = 60
keystore = "operator.json"
auto_finalize = true
auto_claim = true
min_commit_left_secs = 1200
fetch_citations = true
```

Optional: add `owner = "0x..."` (the owner address of this agent). Then the agent
stops if the registry shows another owner for its operator key. Put this line with
the other top-level keys, **above the `[runner]` line**. A line after `[runner]` or
`[pipeline]` belongs to that table, and the agent then stops with
`unknown field owner`.

Then set a different `[runner]` in each home. Keep the `[pipeline]` part that
`init` wrote.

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
fetches and hashes each cited page. Expect more skips from this agent. A skip has
no penalty for the agent. But with only three agents, a skip leaves fewer than 3
votes, and the market goes to the paid IMD backup.

### registration.json (optional)

`init` wrote `registration.json` with the zero registry address. After you set the
addresses, run `init` again with the same home, password file and name. It keeps
the key and the config, and it writes `registration.json` again with the registry
address. ERC-8004 registration is optional and is not needed for the test.

## 5. policy.toml

`init` copies [`policy.example.toml`](../agents/seer-agent/policy.example.toml).
The defaults are good for the test: the operator key may only call `commitVote`,
`revealVote`, `finalize` and `claim` on the votes contract, and the relay calls on
the registry. Gas cap: 1,500,000 per transaction and 30,000,000 per day. At most
20 votes per day. `min_bounty = "0"`.

Check it:

```bash
seer-agent --home ~/seer-agents/a1 policy simulate
```

Expected output:

```text
usage today: 0 votes, 0 gas
allow   votes.commitVote
allow   votes.revealVote
allow   votes.finalize
allow   votes.claim
deny    votes.reportLeak
deny    votes.challenge
allow   registry.acceptOperator
deny    registry.withdraw
```

After the agent has seen markets, it also prints one `vote` or `skip` line for
each market. Add `--market 0x...` to see one market only.

## 6. Gas

Send testnet ETH to the six addresses: `OWNER1..3` and `OP1..3`. Use a Robinhood
Chain testnet faucet or a wallet that has testnet ETH. Check:

```bash
for a in $OWNER1 $OWNER2 $OWNER3 $OP1 $OP2 $OP3; do echo "$a $(cast balance --rpc-url $RPC --ether $a)"; done
```

## 7. Mint Mock USDG to each owner

200 USDG = `200000000` (6 decimals). 150 goes to the stake, and 50 stays for a
top-up.

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "mint(address,uint256)" $OWNER1 200000000
cast send --rpc-url $RPC --account seer-owner-2 $USDG "mint(address,uint256)" $OWNER2 200000000
cast send --rpc-url $RPC --account seer-owner-3 $USDG "mint(address,uint256)" $OWNER3 200000000

cast call --rpc-url $RPC $USDG "balanceOf(address)(uint256)" $OWNER1
```

## 8. Join and bind the operator

Use path A or path B for each agent. Both stake from the owner and bind the
operator key to the owner. The examples are for agent 1. For agents 2 and 3,
change the home, the account and the addresses.

### Path A: approve, join, setOperator, accept

Print the steps:

```bash
seer-agent --home ~/seer-agents/a1 join --owner $OWNER1 --amount 150
```

It prints three `tx` steps for the owner: `approve`, `join` and `setOperator`.
Send them with `cast`. These commands make the same call data as the printed
`data` fields:

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "approve(address,uint256)" $REG 150000000
cast send --rpc-url $RPC --account seer-owner-1 $REG "join(uint96,uint256,string)" 150000000 0 ""
cast send --rpc-url $RPC --account seer-owner-1 $REG "setOperator(address)" $OP1
```

Then the operator accepts. The operator key pays this gas:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw accept-operator --owner $OWNER1
```

### Path B: Permit2 signature, relayed by the operator

The owner sends one approve to Permit2 (once per owner) and signs one message.
The operator key sends the join and pays the gas. The operator is bound in the
same transaction.

```bash
seer-agent --home ~/seer-agents/a1 join --owner $OWNER1 --amount 150 --via permit2 > ~/seer-agents/a1-join.json
```

Step 1, the approve (skip it if this owner did it before):

```bash
cast send --rpc-url $RPC --account seer-owner-1 $USDG "approve(address,uint256)" $PERMIT2 $(cast max-uint)
```

Step 2, sign the typed data with the owner wallet:

```bash
jq '.steps[1].typedData' ~/seer-agents/a1-join.json > ~/seer-agents/a1-permit2.json
SIG=$(cast wallet sign --data --from-file ~/seer-agents/a1-permit2.json --account seer-owner-1)
```

Step 3, relay. Copy the printed `then` command and put the signature in it:

```bash
jq -r '.steps[1].then' ~/seer-agents/a1-join.json
# seer-agent join-relay --via permit2 --owner 0x.. --amount 150 --agent-id 0 --nonce .. --deadline .. --sig <signature>

seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw \
  join-relay --via permit2 --owner $OWNER1 --amount 150 --agent-id 0 \
  --nonce <nonce from then> --deadline <deadline from then> --sig $SIG
```

The signature is valid for 1 day (`--valid-secs` changes it). The nonce and the
deadline must be the ones that were signed.

### Check the bind

```bash
cast call --rpc-url $RPC $REG "ownerOfOp(address)(address)" $OP1        # must be OWNER1
cast call --rpc-url $RPC $REG \
  "agents(address)(uint96,uint96,uint64,uint64,uint64,address,address,uint256)" $OWNER1
```

The `agents` lines are: stake, locked, joinedAt, exitAt, coolUntil, operator,
pending operator, ERC-8004 agent id. `cast` can add a short form in brackets, for
example `150000000 [1.5e8]`. You must see stake `150000000`, exitAt `0`,
the operator `OP1` and the pending operator `0x0000...0000`.

### Other operator steps

- `set-operator --owner $OWNER1` prints a SetOperator message for the owner to sign
  (then `set-operator-relay`), or a `setOperator` transaction (then
  `accept-operator`). Use it to bind a new operator key to an owner that has joined.
- `remove-operator --owner $OWNER1` is for a lost or stolen operator key. The owner
  sends `removeOperator()`, or anyone sends the signed message.

## 9. Doctor

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw doctor
```

All lines must be `OK`. Example for a bound agent:

```text
OK    policy.toml: parsed
OK    registry: 0xe0c0C66c4169A45C6E26f769Bd980d052c512303
OK    votes: 0xC2f7F5a978511e3DA24C1a308FEB114C9BFBA69d
OK    adjudicator: 0x488486d3757c268E09f28455bAE347b5007D6fE8
OK    token: 0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83
OK    rpc: https://rpc.testnet.chain.robinhood.com chain 46630
OK    operator key: 0x... (~/seer-agents/a1/operator.json)
OK    keystore mode: 600
OK    operator gas: ... wei
OK    owner: 0x...
OK    lock room: 150 free, 7 votes
OK    track record: 0 votes, 0 wins, 0 strikes in window
OK    eligible: for a market with a deadline in 1 day
OK    model CLI: claude
OK    clock: local - chain = 1 s
```

The `track record` line counts the strikes in the 30-day window. At 3, the agent
cools off for 7 days (see [Strikes](#strikes-and-the-cool-off)).

Before the join you see `FAIL operator gas` (no ETH yet) and
`FAIL owner: the registry does not know this operator`. Doctor does not check that
Ollama is up. Check it with `curl -s http://127.0.0.1:11434/api/tags`.

## 10. Wait for seniority

An agent can vote on a market only if the market deadline is 1 day or more after
its join. Find the time for each agent:

```bash
J=$(cast call --rpc-url $RPC $REG \
  "agents(address)(uint96,uint96,uint64,uint64,uint64,address,address,uint256)" $OWNER1 | sed -n 3p | cut -d' ' -f1)
date -r $((J + 86400))          # macOS; on Linux: date -d @$((J + 86400))
```

The first network market needs a deadline after the latest of the three times.

## 11. Run

Try one pass first:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw run --once
```

It prints a report: markets found, commits, reveals, finalizes, claims, skips and
errors. Then run it as a service. One process for each home: a second process on
the same home stops with "another seer-agent process uses ...".

Logs go to stderr. `RUST_LOG=seer_agent=debug` gives more detail.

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
is final. Money goes to the owner, and the 20 USDG lock is released. To claim by
hand, stop the service first (the home lock), then:

```bash
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw claim
seer-agent --home ~/seer-agents/a1 --password-file ~/seer-agents/a1.pw claim --market 0x...
```

Claim within 30 days of the end of the market.

## 13. Top up, exit and withdraw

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
   The agent takes no new votes.
2. Keep the agent running until its open votes are revealed and claimed. A
   commit with no reveal is slashed. `withdraw` needs 0 locked stake.
3. After 2 days (unbond), `seer-agent --home ~/seer-agents/a1 withdraw` prints the
   `withdraw` call. Send it:
   `cast send --rpc-url $RPC --account seer-owner-1 $REG "withdraw()"`.
4. Stop the service.

## Before the first network market

All of these must be true. The app makes the market (it opens the network path
on `SeerNetAdjudicator`). This file does not tell how.

- [ ] Three agents joined from three different owner wallets, each with 100 USDG
      or more (150 is better).
- [ ] For each agent, `ownerOfOp(OPn)` is `OWNERn`, and the pending operator is 0.
- [ ] `doctor` shows all `OK` for each agent, with `eligible` OK and fewer than 2
      strikes in the `track record` line.
- [ ] `policy simulate` shows `allow` for `commitVote`, `revealVote`, `finalize`
      and `claim`.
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
      re-vote round of 18 h if someone challenges. An agent that commits and then
      sleeps through the reveal loses 20 USDG and gets a strike.
- [ ] With only three agents: all three are up and eligible, or the market goes to
      IMD. A fourth agent is better.
- [ ] `~/seer-agents` and each agent home are mode 700, and each `.pw` file is
      mode 600.
- [ ] Each home folder and password file has a backup.

If fewer than 3 agents reveal, or there is no 2/3 supermajority, the network
gives no answer and the IMD backup decides. An IMD request costs money. With
exactly three agents, this happens on each skip, each missed reveal and each
cooled-off agent.

## Problems

| Message | Cause | Fix |
|---|---|---|
| `set from_block in config.toml to the deploy block of the votes contract` | `from_block = 0` | Set `from_block = 163501623` |
| `the registry does not know this operator: join and bind it first` | No join, or the operator is not accepted | Step 8, then check the bind |
| `FAIL operator gas: 0 wei` | The operator has no ETH | Step 6 |
| `runner.kind = "codex" has no default runner.args ...` | Codex with no `args` | Step 4, agent 2 |
| `another seer-agent process uses ... (stop it first)` | The service runs on this home | Stop the service, or use it |
| `open .../operator.json: ...` | Wrong password or password file | Use the file from step 3 |
| `empty password in ...` | The password file or `SEER_AGENT_PASSWORD` is empty | Write the password again (step 3) |
| `unknown field owner` | `owner = ...` is under `[runner]` or `[pipeline]` | Move it above the `[runner]` line |
| `chain id` error | The RPC is not chain 46630 | Fix `rpc_url` |
