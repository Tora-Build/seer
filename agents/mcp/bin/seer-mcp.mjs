#!/usr/bin/env node
// Seer MCP server over stdio: one JSON-RPC message per line in, one per line out.
// SEER_BASE=http://127.0.0.1:8787 reads a local Seer server instead of https://app.seer.zone.
// SEER_RPC sets the chain RPC of the net tools (default: the public Robinhood Chain testnet RPC).
import { createInterface } from 'node:readline';
import { handleMessage } from '../src/protocol.mjs';
import { DEFAULT_BASE } from '../src/tools.mjs';
import { DEFAULT_RPC } from '../src/evm.mjs';

const base = process.env.SEER_BASE || DEFAULT_BASE;
const rpc = process.env.SEER_RPC || DEFAULT_RPC;
const out = (m) => process.stdout.write(JSON.stringify(m) + '\n');
const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  if (!line.trim()) return;
  let msg;
  try { msg = JSON.parse(line); } catch { return out({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'parse error' } }); }
  for (const m of Array.isArray(msg) ? msg : [msg]) {
    const answer = await handleMessage(m, { base, rpc });
    if (answer) out(answer);
  }
});
