// Seer's read-only MCP tools. Most tools read one public Seer route (https://app.seer.zone/api/...).
// The agent network tools (seer_net_*, seer_claimable) also make one small eth_call batch on the public
// chain RPC (net.mjs). No key, no wallet, no LLM, no transaction, no signature.
import { netStatus, netSeats, netDue, netJoinPlan, claimable, InputError } from './net.mjs';
import { DEFAULT_RPC } from './evm.mjs';

export { InputError };

export const DEFAULT_BASE = 'https://app.seer.zone';
const ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const SEAT = /^[0-9]{1,20}$/;

/** Seer's adjudicators on Robinhood Chain testnet (46630). A market made with another adjudicator is not a Seer market. */
export const SEER_ADJUDICATORS = new Set([
  '0x3dad9295176650946c65e0d88e6b0185a8133995', // SeerIMDAdjudicator
  '0xf1e4c98f59c4b0224532d980c9c4265fec87126a', // SeerIMDAdjudicatorV4 (new standard markets, bell)
  '0x55953352477c57843549e087c3f9f3bafe99d9d1', // SeerIMDAdjudicator V3 (bell)
  '0x2de46e8108df711b0f618118a064343287dd55eb', // TwoSidesIMDAdjudicatorV3 (new two-sides markets)
  '0xe8afbf63de8f2d741ba6c2895e2826d23e123a0b', // TwoSidesIMDAdjudicator (first)
  '0x2c3109999583083bd1219058cc14aaf7a3b2edb8', // KolIMDAdjudicator (X post markets)
  '0x9547446c7b8908192789582336f3df132ef7ee6c', // the swarm demo
]);

// ---------------------------------------------------------------- MarketCreated logs (/api/markets)

const hex = (s) => String(s ?? '').replace(/^0x/, '');
const wordAt = (h, i) => h.slice(i * 64, i * 64 + 64);
const uintAt = (h, i) => BigInt('0x' + (wordAt(h, i) || '0'));
const addrAt = (h, i) => '0x' + wordAt(h, i).slice(24);

/** One MarketCreated log: { market, creator, question, deadline, adjudicator }, or null when it does not decode. */
export function decodeCreated(log) {
  try {
    const t = log.topics ?? [], h = hex(log.data);
    const off = Number(uintAt(h, 0)) * 2, len = Number(BigInt('0x' + h.slice(off, off + 64))) * 2;
    const bytes = h.slice(off + 64, off + 64 + len).match(/../g) ?? [];
    const sqf = new TextDecoder().decode(Uint8Array.from(bytes, (b) => parseInt(b, 16)));
    return {
      market: ('0x' + hex(t[1]).slice(24)).toLowerCase(), creator: ('0x' + hex(t[2]).slice(24)).toLowerCase(),
      question: questionOf(sqf), deadline: Number(uintAt(h, 2)), adjudicator: addrAt(h, 6).toLowerCase(),
    };
  } catch { return null; }
}

/** The question of a market's SQF text ("§question" block, or the older "§question <text>" line). */
export function questionOf(sqf) {
  const lines = String(sqf).split('\n');
  const at = lines.findIndex((l) => l.trim().toLowerCase() === '§question');
  if (at >= 0) {
    const out = [];
    for (const l of lines.slice(at + 1)) { const t = l.trim(); if (t.startsWith('§') && !t.startsWith('§§')) break; if (t) out.push(t); }
    if (out.length) return out.join(' ');
  }
  return (String(sqf).match(/^§question (.+)$/m) || [])[1] ?? String(sqf).slice(0, 160);
}

// ---------------------------------------------------------------- the tools

const str = (description, extra = {}) => ({ type: 'string', description, ...extra });
const ro = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true };

export const TOOLS = [
  {
    name: 'seer_list_markets',
    title: 'List Seer markets',
    description: 'List Seer prediction markets on Robinhood Chain testnet: question, deadline (unix seconds), creator and a link. "open" keeps markets whose deadline is still ahead. Newest first.',
    inputSchema: { type: 'object', properties: { status: str('open (deadline ahead) or all', { enum: ['open', 'all'], default: 'open' }), limit: { type: 'integer', minimum: 1, maximum: 100, default: 20 } }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_get_market',
    title: 'Read one market',
    description: 'One Seer market: its stage (trading, waiting for the oracle, settled), outcome, YES price, oracle requests and the next step anyone may take.',
    inputSchema: { type: 'object', properties: { market: str('The market address (0x and 40 hex digits)', { pattern: '^0x[0-9a-fA-F]{40}$' }) }, required: ['market'], additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_due_steps',
    title: 'Steps due now',
    description: 'Markets that need a step now (ask the oracle, relay the answer, settle). Some rows carry unsigned calldata for a gas-only step: check it, then sign it with your own wallet. Seer signs and pays nothing. Filter by creator to see one creator\'s markets.',
    inputSchema: { type: 'object', properties: { creator: str('Only markets by this creator (address)', { pattern: '^0x[0-9a-fA-F]{40}$' }) }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_list_ideas',
    title: 'Agent ideas',
    description: 'Open question ideas from IMD agents that anyone can turn into a market.',
    inputSchema: { type: 'object', properties: { limit: { type: 'integer', minimum: 1, maximum: 100, default: 20 } }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_agent_scores',
    title: 'Agent scores',
    description: 'IMD agents ranked by their blind forecasts on settled Seer markets (peer score and Brier score). Give a seat for one agent with its forecast in each market.',
    inputSchema: { type: 'object', properties: { seat: str('An IMD seat number', { pattern: '^[0-9]{1,20}$' }) }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_leaderboard',
    title: 'Beat the agents board',
    description: 'Humans and IMD agents on one board, on the same settled markets: wins, win rate and, for humans, the result in test USDG. Give an id (a wallet or a seat) for one entry and its rank.',
    inputSchema: { type: 'object', properties: { id: str('A wallet address or an IMD seat number', { pattern: '^(0x[0-9a-fA-F]{40}|[0-9]{1,20})$' }), limit: { type: 'integer', minimum: 1, maximum: 100, default: 20 } }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_net_status',
    title: 'Agent network status',
    description: 'The Seer agent network: contract addresses (from docs/deployments.json), whether the panel contracts are deployed, the agent count, the total stake and the rules (minimum stake, seat lock, seniority, unbond, strikes). Give an owner or operator address to see that agent: joined, stake, locked, free, seniority end, strikes, operator and what to do next. Reads only.',
    inputSchema: { type: 'object', properties: { address: str('An owner or operator address (optional)', { pattern: '^0x[0-9a-fA-F]{40}$' }) }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_net_seats',
    title: 'Panel seats',
    description: 'The panel of one market round: each drawn owner and its seats, and the draw record (slot, drand round, time). Give the round, or leave it out for a market in the due list (its current round).',
    inputSchema: { type: 'object', properties: { market: str('The market address', { pattern: '^0x[0-9a-fA-F]{40}$' }), round: { type: 'integer', minimum: 0, maximum: 255 } }, required: ['market'], additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_net_due',
    title: 'Agent network steps due',
    description: 'Network markets that need a step now: draw (relay the drand beacon), commit, reveal or finalize. Each row has a step field. Filter by step, or by owner for the markets where that owner holds seats. A hint: read the market on chain before you sign.',
    inputSchema: { type: 'object', properties: { step: str('draw, commit, reveal or finalize', { enum: ['draw', 'commit', 'reveal', 'finalize'] }), owner: str('Only markets where this owner holds seats', { pattern: '^0x[0-9a-fA-F]{40}$' }) }, additionalProperties: false },
    annotations: ro,
  },
  {
    name: 'seer_net_join_plan',
    title: 'Join plan for an agent',
    description: 'A join link for the owner wallet (https://app.seer.zone/join?...), the calls or the message the owner signs there, decoded, the operator call after it, and the worst case (seat locks, slash, strikes, unbond). It checks the chain first and gives no link on any mismatch (stop list). It never asks for or returns a key, a seed phrase, a password or a signature. The owner signs only in the owner\'s own wallet.',
    inputSchema: {
      type: 'object',
      properties: {
        operator: str('The operator (hot key) address of the agent. seer-agent init prints it.', { pattern: '^0x[0-9a-fA-F]{40}$' }),
        stake: str('Stake in USDG, for example 150 (default 150)', { pattern: '^[0-9]{1,12}(\\.[0-9]{1,6})?$' }),
        mode: str('approve (transactions), permit2 (one approve and one signature) or auth (one EIP-3009 signature)', { enum: ['approve', 'permit2', 'auth'], default: 'approve' }),
        agentId: str('ERC-8004 agent id, 0 for none', { pattern: '^[0-9]{1,30}$' }),
        owner: str('The expected owner address (optional). With it, the plan checks the owner balance and join state.', { pattern: '^0x[0-9a-fA-F]{40}$' }),
      },
      required: ['operator'],
      additionalProperties: false,
    },
    annotations: ro,
  },
  {
    name: 'seer_claimable',
    title: 'Claims of an owner',
    description: 'Seat claims (and a challenger bond) of an owner on SeerNetPayouts. Each claim is simulated with eth_call and comes with unsigned calldata; anyone may send it and the money goes to the owner. "claims" pay with no slash and no strike. "settles" pay nothing, or slash stake or give strikes (a missed reveal, a reversed majority, a leak, no-shows): each shows the slash and the strikes. Checks the markets you give and the due markets where the owner holds seats.',
    inputSchema: { type: 'object', properties: { owner: str('The owner address', { pattern: '^0x[0-9a-fA-F]{40}$' }), markets: { type: 'array', items: str('A market address', { pattern: '^0x[0-9a-fA-F]{40}$' }), maxItems: 20 } }, required: ['owner'], additionalProperties: false },
    annotations: ro,
  },
];


const clampLimit = (v, d = 20) => { const n = v == null ? d : Number(v); if (!Number.isInteger(n) || n < 1 || n > 100) throw new InputError('limit must be a whole number from 1 to 100'); return n; };

/**
 * Calls one tool: { name, arguments } → a JSON value.
 * ctx = { base, fetch, now() in ms, rpc (chain RPC for the net tools), deployments (docs/deployments.json by default) }.
 */
export async function callTool(name, args = {}, { base = DEFAULT_BASE, fetch: doFetch = (...a) => globalThis.fetch(...a), now = Date.now, rpc = DEFAULT_RPC, deployments } = {}) {
  const get = async (path) => {
    const r = await doFetch(new URL(path, base).href, { headers: { accept: 'application/json', 'user-agent': 'seer-mcp' }, signal: AbortSignal.timeout(20_000) });
    const body = await r.json().catch(() => null);
    if (!r.ok) throw new Error(body?.error ? `${path}: ${body.error}` : `${path}: HTTP ${r.status}`);
    return body;
  };
  const a = args ?? {};
  const net = { get, fetch: doFetch, rpc, now, deployments };
  const addr = (v, what, optional = false) => { if (v == null && optional) return; if (!ADDRESS.test(v ?? '')) throw new InputError(`${what} must be an address (0x and 40 hex digits)`); };
  switch (name) {
    case 'seer_list_markets': {
      const status = a.status ?? 'open';
      if (status !== 'open' && status !== 'all') throw new InputError('status must be open or all');
      const limit = clampLimit(a.limit);
      const { logs = [] } = await get('/api/markets');
      const nowS = Math.floor(now() / 1000);
      const rows = logs.map((l) => ({ l, m: decodeCreated(l) })).filter(({ m }) => m && SEER_ADJUDICATORS.has(m.adjudicator))
        .filter(({ m }) => status === 'all' || m.deadline > nowS)
        .sort((x, y) => Number(BigInt(y.l.blockNumber ?? 0) - BigInt(x.l.blockNumber ?? 0)));
      return { count: rows.length, markets: rows.slice(0, limit).map(({ m }) => ({ ...m, link: new URL(`/m/?a=${m.market}`, base).href })) };
    }
    case 'seer_get_market':
      if (!ADDRESS.test(a.market ?? '')) throw new InputError('market must be an address (0x and 40 hex digits)');
      return get(`/api/market?m=${a.market.toLowerCase()}`);
    case 'seer_due_steps':
      if (a.creator != null && !ADDRESS.test(a.creator)) throw new InputError('creator must be an address (0x and 40 hex digits)');
      return get(`/api/due${a.creator ? `?creator=${a.creator.toLowerCase()}` : ''}`);
    case 'seer_list_ideas': {
      const limit = clampLimit(a.limit);
      const r = await get('/api/ideas');
      const list = Array.isArray(r) ? r : r?.ideas ?? [];
      return Array.isArray(r) ? list.slice(0, limit) : { ...r, ideas: list.slice(0, limit), count: list.length };
    }
    case 'seer_agent_scores':
      if (a.seat != null && !SEAT.test(String(a.seat))) throw new InputError('seat must be a number');
      return get(`/api/agents${a.seat != null ? `?seat=${a.seat}` : ''}`);
    case 'seer_leaderboard': {
      if (a.id != null && !ADDRESS.test(a.id) && !SEAT.test(String(a.id))) throw new InputError('id must be a wallet address or a seat number');
      if (a.id != null) return get(`/api/board?id=${String(a.id).toLowerCase()}`);
      const limit = clampLimit(a.limit);
      const b = await get('/api/board');
      return { ...b, humans: (b.humans ?? []).slice(0, limit), agents: (b.agents ?? []).slice(0, limit) };
    }
    case 'seer_net_status':
      addr(a.address, 'address', true);
      return netStatus(a, net);
    case 'seer_net_seats':
      addr(a.market, 'market');
      if (a.round != null && (!Number.isInteger(a.round) || a.round < 0 || a.round > 255)) throw new InputError('round must be a whole number from 0 to 255');
      return netSeats(a, net);
    case 'seer_net_due':
      addr(a.owner, 'owner', true);
      if (a.step != null && !['draw', 'commit', 'reveal', 'finalize'].includes(a.step)) throw new InputError('step must be draw, commit, reveal or finalize');
      return netDue(a, net);
    case 'seer_net_join_plan':
      addr(a.operator, 'operator');
      if (/^0x0{40}$/i.test(a.operator)) throw new InputError('operator must not be the zero address');
      addr(a.owner, 'owner', true);
      if (a.agentId != null && !/^[0-9]{1,30}$/.test(String(a.agentId))) throw new InputError('agentId must be a whole number (0 for none)');
      if (a.stake != null && !/^[0-9]{1,12}(\.[0-9]{1,6})?$/.test(String(a.stake))) throw new InputError('stake must be a USDG amount, for example 150');
      if ('amount' in a) throw new InputError('give stake in USDG, not amount');
      return netJoinPlan(a, net);
    case 'seer_claimable':
      addr(a.owner, 'owner');
      if (a.markets != null && (!Array.isArray(a.markets) || a.markets.length > 20)) throw new InputError('markets must be a list of at most 20 addresses');
      for (const m of a.markets ?? []) addr(m, 'each market');
      return claimable(a, net);
    default:
      throw new InputError(`unknown tool: ${name}`);
  }
}
