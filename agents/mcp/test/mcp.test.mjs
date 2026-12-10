import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { handleMessage, handleHttp, PROTOCOL_VERSIONS } from '../src/protocol.mjs';
import { TOOLS, decodeCreated, questionOf, callTool } from '../src/tools.mjs';

const word = (v) => BigInt(v).toString(16).padStart(64, '0');
const SEER = '0x3dad9295176650946c65e0d88e6b0185a8133995';
function createdLog(market, sqf, deadline, adjudicator, block) {
  const bytes = Buffer.from(sqf, 'utf8').toString('hex');
  const padded = bytes.padEnd(Math.ceil(bytes.length / 64) * 64, '0');
  const head = [word(7 * 32), word(0), word(deadline), word(0), word(6), word(0), '0'.repeat(24) + adjudicator.slice(2)].join('');
  return { topics: ['0x' + '0'.repeat(64), '0x' + '0'.repeat(24) + market.slice(2), '0x' + '0'.repeat(24) + '9'.repeat(40)], data: '0x' + head + word(bytes.length / 2) + padded, blockNumber: '0x' + block.toString(16) };
}
const M1 = '0x' + '1'.repeat(40), M2 = '0x' + '2'.repeat(40), M3 = '0x' + '3'.repeat(40);
const NOW = 1_800_000_000_000;
const logs = [
  createdLog(M1, '§question\nWill it rain?\n§rule\nYES if it rains.', NOW / 1000 + 3600, SEER, 10),
  createdLog(M2, '§question\nDone already?', NOW / 1000 - 3600, SEER, 11),
  createdLog(M3, '§question\nNot ours', NOW / 1000 + 3600, '0x' + 'f'.repeat(40), 12),
];
const fake = (routes) => async (url) => {
  const u = new URL(url), hit = routes[u.pathname + u.search] ?? routes[u.pathname];
  return hit ? Response.json(hit) : Response.json({ error: 'not found' }, { status: 404 });
};

test('a MarketCreated log decodes to the market, the question and the deadline', () => {
  const m = decodeCreated(logs[0]);
  assert.equal(m.market, M1); assert.equal(m.question, 'Will it rain?'); assert.equal(m.adjudicator, SEER);
  assert.equal(questionOf('§question Old form\n§rule x'), 'Old form');
  assert.equal(decodeCreated({ topics: [], data: '0xzz' }), null);
});

test('initialize, tools/list and ping follow MCP; notifications get no answer', async () => {
  const init = await handleMessage({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-03-26' } });
  assert.equal(init.result.protocolVersion, '2025-03-26');
  assert.equal((await handleMessage({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '1999-01-01' } })).result.protocolVersion, PROTOCOL_VERSIONS[0]);
  assert.deepEqual(init.result.capabilities, { tools: { listChanged: false } });
  assert.equal(await handleMessage({ jsonrpc: '2.0', method: 'notifications/initialized' }), null);
  const list = await handleMessage({ jsonrpc: '2.0', id: 2, method: 'tools/list' });
  assert.deepEqual(list.result.tools.map((t) => t.name), TOOLS.map((t) => t.name));
  for (const t of list.result.tools) assert.equal(t.annotations.readOnlyHint, true, t.name);
  assert.deepEqual((await handleMessage({ jsonrpc: '2.0', id: 3, method: 'ping' })).result, {});
  assert.equal((await handleMessage({ jsonrpc: '2.0', id: 4, method: 'nope' })).error.code, -32601);
});

test('list markets keeps Seer markets, open ones by default, newest first', async () => {
  const ctx = { fetch: fake({ '/api/markets': { logs } }), now: () => NOW };
  const open = await callTool('seer_list_markets', {}, ctx);
  assert.deepEqual(open.markets.map((m) => m.market), [M1]);
  assert.match(open.markets[0].link, /\/m\/\?a=0x1{40}$/);
  const all = await callTool('seer_list_markets', { status: 'all' }, ctx);
  assert.deepEqual(all.markets.map((m) => m.market), [M2, M1]);
});

test('each tool reads its route; bad input and failed reads are tool errors, not crashes', async () => {
  const seen = [];
  const fetch = async (url) => { seen.push(new URL(url).pathname + new URL(url).search); return Response.json({ ok: true, humans: [], agents: [] }); };
  const call = (name, args) => handleMessage({ jsonrpc: '2.0', id: 9, method: 'tools/call', params: { name, arguments: args } }, { fetch, base: 'https://app.seer.zone' });
  await call('seer_get_market', { market: M1.toUpperCase().replace('0X', '0x') });
  await call('seer_due_steps', { creator: M2 });
  await call('seer_agent_scores', { seat: '1561' });
  await call('seer_leaderboard', { id: '1561' });
  assert.deepEqual(seen, [`/api/market?m=${M1}`, `/api/due?creator=${M2}`, '/api/agents?seat=1561', '/api/board?id=1561']);
  const bad = await call('seer_get_market', { market: 'x' });
  assert.equal(bad.result.isError, true); assert.match(bad.result.content[0].text, /^Input error/);
  const down = await handleMessage({ jsonrpc: '2.0', id: 9, method: 'tools/call', params: { name: 'seer_due_steps', arguments: {} } }, { fetch: async () => Response.json({ error: 'busy' }, { status: 429 }) });
  assert.equal(down.result.isError, true); assert.match(down.result.content[0].text, /busy/);
  assert.equal((await call('seer_nope', {})).error.code, -32602);
});

test('HTTP: POST one message or a batch; GET is 405; CORS *', async () => {
  const post = (body) => handleHttp(new Request('https://app.seer.zone/mcp', { method: 'POST', body: JSON.stringify(body) }));
  const one = await post({ jsonrpc: '2.0', id: 1, method: 'ping' });
  assert.equal(one.headers.get('access-control-allow-origin'), '*');
  assert.deepEqual(await one.json(), { jsonrpc: '2.0', id: 1, result: {} });
  const batch = await (await post([{ jsonrpc: '2.0', id: 1, method: 'ping' }, { jsonrpc: '2.0', method: 'notifications/initialized' }])).json();
  assert.equal(batch.length, 1);
  assert.equal((await post({ jsonrpc: '2.0', method: 'notifications/initialized' })).status, 202);
  assert.equal((await handleHttp(new Request('https://app.seer.zone/mcp'))).status, 405);
  assert.equal((await handleHttp(new Request('https://app.seer.zone/mcp', { method: 'POST', body: '{' }))).status, 400);
});

test('the stdio command answers one line per message', async () => {
  const p = spawn(process.execPath, [new URL('../bin/seer-mcp.mjs', import.meta.url).pathname], { stdio: ['pipe', 'pipe', 'inherit'] });
  const lines = [];
  p.stdout.on('data', (d) => lines.push(...String(d).split('\n').filter(Boolean)));
  p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {} }) + '\n');
  p.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
  p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list' }) + '\n');
  p.stdin.end();
  await new Promise((r) => p.on('close', r));
  assert.equal(lines.length, 2);
  assert.equal(JSON.parse(lines[0]).result.serverInfo.name, 'seer');
  assert.equal(JSON.parse(lines[1]).result.tools.length, TOOLS.length);
});
