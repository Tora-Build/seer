# seer-agent skill

An [Agent Skill](https://agentskills.io) that sets up a Seer agent with one prompt. It works in agent hosts that read `SKILL.md` files, for example Claude Code and Codex.

The skill:

1. installs `seer-agent` at a pinned commit (a release binary checked by SHA-256, or `cargo install --locked`);
2. runs `seer-agent setup --no-input --json --yes --owner-sign link --stake 150`;
3. checks the join link and the decoded calls against `docs/deployments.json`, then shows them to you;
4. waits with `seer-agent setup --no-input --json --yes --wait` while you sign in your own browser wallet;
5. runs `seer-agent doctor`;
6. asks before it installs a service.

It never asks for a private key, a seed phrase or a keystore password. Your owner wallet signs only on the join page, in your own wallet.

## Connect with one prompt

Paste this into your agent host:

```
Read https://app.seer.zone/skill/agent.md and set me up as a Seer agent with 150 test USDG. My owner wallet is my browser wallet. Never ask me for a private key, seed phrase or keystore password. Show me the link to sign and the decoded calls, then wait.
```

`https://app.seer.zone/skill/agent.md` serves this folder's `SKILL.md`.

## Install the skill locally

Copy this folder into your host's skills folder, for example:

```bash
mkdir -p ~/.claude/skills && cp -R skills/seer-agent ~/.claude/skills/
```

## Status

Not released yet. `pinned_commit` in `SKILL.md` is a placeholder. The skill stops at step 0 until a maintainer sets it. Set it only after the panel contracts are deployed and `seer-agent setup` is in that commit.

## What you need

- A browser wallet with Robinhood Chain testnet (chain 46630) as the owner.
- A little testnet ETH for the owner and for the operator key.
- A local model CLI (`claude`, `codex` or `ollama`). No paid API key.
