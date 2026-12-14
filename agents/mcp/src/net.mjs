// Keyless tools for the Seer agent network: status, seats, steps due, a join plan and claims.
// They read the chain with eth_call (one small batch a call) and the app's /api/net/* feeds.
// No key, no wallet, no signature, no transaction. A join plan is a link and a list of calls that the
// owner checks and signs in the owner's own wallet. These tools never ask for a key or a signature.
import DEPLOYMENTS from '../../../docs/deployments.json' with { type: 'json' };
import { encodeCall, uintAt, addressAt, wordCount, arrayAt, stringAt, callBatch, toChecksumAddress } from './evm.mjs';

export const CHAIN_ID = 46630;
/** The join page. The link format is shared by the CLI, this server, the skill and the app: keep it exact. */
export const JOIN_PAGE = 'https://app.seer.zone/join';
export const JOIN_VALID_SECS = 3600;
const ZERO = '0x' + '0'.repeat(40);
const ZERO32 = '0x' + '0'.repeat(64);
const ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const low = (a) => String(a ?? '').toLowerCase();

/** Rules from the runbook. A chain read replaces each one when it works (source: "chain"). */
const DOC_RULES = {
  minStake: 100_000_000n, lock: 20_000_000n, seniority: 86_400n, unbond: 172_800n,
  strikeLimit: 3n, strikeWindow: 30n * 86_400n, coolOff: 7n * 86_400n, maxWeight: 1_000_000_000n,
};
const SEATS = 7, REVOTE_SEATS = 15;

/** Network addresses from docs/deployments.json (lower case). Panel and payouts are read from SeerNetVotes. */
export function netAddresses(d = DEPLOYMENTS) {
  const n = d.agentNetwork ?? {};
  return {
    chainId: d.chainId, deployBlock: n.deployBlock ?? null,
    registry: low(n.SeerAgentRegistry), votes: low(n.SeerNetVotes), lens: low(n.SeerNetLens), reputation: low(n.SeerNetReputation),
    adjudicator: low(d.adjudicators?.SeerNetAdjudicator?.address), token: low(n.token), permit2: low(n.permit2),
    identity: low(n.erc8004?.identity),
  };
}

/** USDG text ("150", "150.5") → base units (6 decimals). */
export function usdgToBase(v) {
  const s = String(v ?? '').trim();
  if (!/^\d{1,12}(\.\d{1,6})?$/.test(s)) throw new Error('stake must be a USDG amount, for example 150 or 150.5 (at most 6 decimals)');
  const [i, f = ''] = s.split('.');
  return BigInt(i) * 1_000_000n + BigInt((f + '000000').slice(0, 6));
}
/** Base units → USDG text. */
export const usdg = (b) => {
  const n = BigInt(b), i = n / 1_000_000n, f = (n % 1_000_000n).toString().padStart(6, '0').replace(/0+$/, '');
  return `${i}${f ? '.' + f : ''} USDG`;
};
const days = (s) => { const n = Number(s); return n % 86_400 === 0 ? `${n / 86_400} day${n === 86_400 ? '' : 's'}` : `${Math.round(n / 3600)} h`; };

// ---------------------------------------------------------------- shared chain reads

const call = (to, sig, args = []) => ({ to, data: encodeCall(sig, args) });
const RULE_CALLS = [
  ['minStake', 'MIN_STAKE()'], ['lock', 'LOCK()'], ['seniority', 'SENIORITY()'], ['unbond', 'UNBOND()'],
  ['strikeLimit', 'STRIKE_LIMIT()'], ['strikeWindow', 'STRIKE_WINDOW()'], ['coolOff', 'COOL_OFF()'], ['maxWeight', 'MAX_WEIGHT()'],
];

/** One batch: chain id, panel, payouts, registry token and rules. Extra calls go at the end. */
async function readNetwork(ctx, net, extra = []) {
  const calls = [
    { method: 'eth_chainId' },
    call(net.votes, 'panel()'), call(net.votes, 'payouts()'), call(net.registry, 'token()'), call(net.registry, 'totalStake()'),
    ...RULE_CALLS.map(([, sig]) => call(net.registry, sig)),
    ...extra,
  ];
  const r = await callBatch(ctx.fetch, ctx.rpc, calls);
  const chainId = r[0].ok ? Number(BigInt(r[0].data)) : null;
  const rules = {}, source = {};
  RULE_CALLS.forEach(([k], i) => {
    const a = r[5 + i];
    if (a.ok && wordCount(a.data) >= 1) { rules[k] = uintAt(a.data, 0); source[k] = 'chain'; } else { rules[k] = DOC_RULES[k]; source[k] = 'docs'; }
  });
  const problems = [];
  if (chainId !== CHAIN_ID) problems.push(`The RPC chain id is ${chainId}, not ${CHAIN_ID}. Stop.`);
  const panel = r[1].ok && wordCount(r[1].data) >= 1 ? addressAt(r[1].data, 0) : null;
  const payouts = r[2].ok && wordCount(r[2].data) >= 1 ? addressAt(r[2].data, 0) : null;
  if (!panel || !payouts || panel === ZERO || payouts === ZERO) problems.push('The panel contracts are not deployed yet (SeerNetVotes.panel() or payouts() reverts). Do not join now.');
  const regToken = r[3].ok && wordCount(r[3].data) >= 1 ? addressAt(r[3].data, 0) : null;
  if (regToken && regToken !== net.token) problems.push(`The registry token ${regToken} is not the deployments.json token ${net.token}. Stop.`);
  return {
    chainId, panel: panel && panel !== ZERO ? panel : null, payouts: payouts && payouts !== ZERO ? payouts : null,
    totalStake: r[4].ok ? uintAt(r[4].data, 0) : null, rules, ruleSource: source, problems, extra: r.slice(5 + RULE_CALLS.length),
  };
}

async function chainNow(ctx) {
  try {
    const r = await ctx.fetch(ctx.rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_getBlockByNumber', params: ['latest', false] }), signal: AbortSignal.timeout(20_000) });
    const j = await r.json();
    return j?.result?.timestamp ? Number(BigInt(j.result.timestamp)) : Math.floor(ctx.now() / 1000);
  } catch { return Math.floor(ctx.now() / 1000); }
}

/** agents(owner): 9 words (panel registry, with weight) or 8 words (the first registry, no weight). */
export function decodeAgent(hex) {
  const n = wordCount(hex);
  if (n !== 9 && n !== 8) throw new Error(`agents(): ${n} words`);
  const w = n === 9;
  return {
    stake: uintAt(hex, 0), locked: uintAt(hex, 1), joinedAt: Number(uintAt(hex, 2)), exitAt: Number(uintAt(hex, 3)), coolUntil: Number(uintAt(hex, 4)),
    weight: w ? uintAt(hex, 5) : null, op: addressAt(hex, w ? 6 : 5), pendingOp: addressAt(hex, w ? 7 : 6), agentId: uintAt(hex, w ? 8 : 7), layout: w ? 'panel' : 'first',
  };
}

/** A tool error the caller can fix (bad input): shown to the model as the tool result. */
export class InputError extends Error {}

const iso = (s) => (s ? new Date(s * 1000).toISOString() : null);

// ---------------------------------------------------------------- seer_net_status

export async function netStatus(args, ctx) {
  const net = netAddresses(ctx.deployments);
  const who = args.address ? low(args.address) : null;
  const extra = who ? [call(net.registry, 'ownerOfOp(address)', [who])] : [];
  const n = await readNetwork(ctx, net, extra);
  let feed = null, feedError = null;
  try { feed = await ctx.get('/api/net/agents'); } catch (e) { feedError = e.message; }
  const out = {
    chainId: n.chainId,
    addresses: { ...net, panel: n.panel, payouts: n.payouts, source: 'docs/deployments.json; panel and payouts from SeerNetVotes' },
    deployed: !!(n.panel && n.payouts),
    agentCount: feed ? (feed.agents ?? []).length : null,
    drawWeightTotal: feed?.total ?? null,
    totalStake: n.totalStake != null ? n.totalStake.toString() : null,
    totalStakeText: n.totalStake != null ? usdg(n.totalStake) : null,
    rules: Object.fromEntries(Object.entries(n.rules).map(([k, v]) => [k, v.toString()])),
    ruleSource: n.ruleSource,
    problems: n.problems,
    ...(feedError ? { feedError } : {}),
  };
  if (!who) return out;

  const opOwner = n.extra[0]?.ok ? addressAt(n.extra[0].data, 0) : ZERO;
  const owner = opOwner !== ZERO ? opOwner : who;
  const calls = [call(net.registry, 'agents(address)', [owner]), call(net.registry, 'trackRecord(address)', [owner]), call(net.registry, 'ownerOfOp(address)', [owner])];
  if (n.panel) calls.push(call(n.panel, 'frozen()'));
  const [ag, tr, ownerIsOp, frozen] = await callBatch(ctx.fetch, ctx.rpc, calls);
  const now = await chainNow(ctx);
  if (!ag.ok) return { ...out, agent: { address: who, error: `agents(): ${ag.error}` } };
  const a = decodeAgent(ag.data);
  const joined = a.joinedAt !== 0;
  const seniorityEnds = joined ? a.joinedAt + Number(n.rules.seniority) : null;
  const free = a.stake - a.locked;
  const agent = {
    address: who,
    role: opOwner !== ZERO ? 'operator' : joined ? 'owner' : 'none',
    owner: joined || opOwner !== ZERO ? owner : null,
    joined,
    stake: a.stake.toString(), stakeText: usdg(a.stake), locked: a.locked.toString(), lockedText: usdg(a.locked), free: free.toString(), freeText: usdg(free),
    seatRoom: n.rules.lock > 0n ? Number(free / n.rules.lock) : null,
    joinedAt: a.joinedAt || null, joinedAtIso: iso(a.joinedAt),
    seniorityEndsAt: seniorityEnds, seniorityEndsAtIso: iso(seniorityEnds), seniorityDone: joined ? now >= seniorityEnds : false,
    weight: a.weight != null ? a.weight.toString() : null, inDraw: a.weight != null ? a.weight > 0n : null,
    exiting: a.exitAt !== 0, exitAt: a.exitAt || null, withdrawFrom: a.exitAt ? a.exitAt + Number(n.rules.unbond) : null,
    coolUntil: a.coolUntil || null, coolingOff: a.coolUntil > now,
    operator: a.op !== ZERO ? a.op : null, pendingOperator: a.pendingOp !== ZERO ? a.pendingOp : null,
    agentId: a.agentId.toString(), registryLayout: a.layout,
    trackRecord: tr.ok ? { votes: Number(uintAt(tr.data, 0)), wins: Number(uintAt(tr.data, 1)), strikesInWindow: Number(uintAt(tr.data, 2)) } : null,
    strikeLimit: Number(n.rules.strikeLimit),
    registryFrozen: frozen?.ok ? uintAt(frozen.data, 0) === 1n : null,
    chainNow: now,
  };
  const next = [];
  if (!joined) next.push('Not joined. Use seer_net_join_plan to get a join link for the owner wallet.');
  else {
    if (!agent.operator && agent.pendingOperator) next.push(`The operator ${agent.pendingOperator} must call acceptOperator(${owner}).`);
    if (!agent.operator && !agent.pendingOperator) next.push('No operator. The owner must bind one (setOperator, then acceptOperator).');
    if (!agent.seniorityDone) next.push(`Seniority ends at ${agent.seniorityEndsAtIso}. The agent enters the draw after it (the agent sends sync).`);
    else if (agent.inDraw === false && !agent.exiting) next.push('Not in the draw. The agent must send sync (registry.sync(owner)).');
    if (agent.coolingOff) next.push(`Cool-off until ${iso(a.coolUntil)}: the draw skips this agent.`);
    if (ownerIsOp?.ok && addressAt(ownerIsOp.data, 0) !== ZERO) next.push('This owner is also bound as an operator. Stop and check the setup.');
  }
  agent.ready = joined && !!agent.operator && agent.seniorityDone && agent.inDraw !== false && !agent.coolingOff && !agent.exiting;
  agent.next = next;
  return { ...out, agent };
}

// ---------------------------------------------------------------- seer_net_due

/** The step a due row needs, from its phase key. */
export function stepOf(phase) {
  const k = String(phase ?? '').replace(/^revote-/, '');
  if (k === 'drawing') return 'draw';
  if (k === 'commit') return 'commit';
  if (k === 'reveal') return 'reveal';
  if (k === 'count' || k === 'draw-missed') return 'finalize';
  return null;
}

export async function netDue(args, ctx) {
  const d = await ctx.get('/api/net/due');
  const who = args.owner ? low(args.owner) : null;
  const rows = (d.markets ?? []).map((m) => ({ ...m, step: stepOf(m.phase) }))
    .filter((m) => !args.step || m.step === args.step)
    .filter((m) => !who || (Array.isArray(m.members) && m.members.map(low).includes(who)));
  return { at: d.at ?? null, chainNow: d.chainNow ?? null, count: rows.length, markets: rows, verify: d.verify ?? 'A hint, not proof. Read the market on chain before you sign.' };
}

// ---------------------------------------------------------------- seer_net_seats

/** panelOf(votes, market, round) → { members, seats, draw }. */
export function decodePanel(hex) {
  const members = arrayAt(hex, 0).map((v) => '0x' + v.toString(16).padStart(40, '0'));
  const seats = arrayAt(hex, 1).map(Number);
  return {
    members: members.map((m, i) => ({ owner: m, seats: seats[i] ?? 0 })),
    draw: { slot: Number(uintAt(hex, 2)), beaconRound: Number(uintAt(hex, 3)), drawnAt: Number(uintAt(hex, 4)), k: Number(uintAt(hex, 5)), filled: Number(uintAt(hex, 6)), tries: Number(uintAt(hex, 7)) },
  };
}

export async function netSeats(args, ctx) {
  const net = netAddresses(ctx.deployments);
  const market = low(args.market);
  let round = args.round;
  if (round == null) {
    const d = await ctx.get('/api/net/due');
    const row = (d.markets ?? []).find((m) => low(m.market) === market);
    if (!row) throw new InputError('This market is not in the due list. Give the round.');
    round = row.round;
  }
  const [p] = await callBatch(ctx.fetch, ctx.rpc, [call(net.votes, 'panel()')]);
  const panel = p.ok ? addressAt(p.data, 0) : null;
  if (!panel || panel === ZERO) return { market, round, deployed: false, note: 'The panel contracts are not deployed yet.' };
  const [r] = await callBatch(ctx.fetch, ctx.rpc, [call(panel, 'panelOf(address,address,uint8)', [net.votes, market, round])]);
  if (!r.ok) throw new Error(`panelOf: ${r.name ?? r.error}`);
  const x = decodePanel(r.data);
  const total = x.members.reduce((s, m) => s + m.seats, 0);
  return { market, round, panel, drawn: x.draw.drawnAt !== 0, seatsTotal: total, ...x };
}

// ---------------------------------------------------------------- seer_net_join_plan

/**
 * The join link. Exact format: v, chain, op, amount, agentId, mode, then owner when known.
 * op and owner are in the EIP-55 checksum form, as the CLI writes them. The join page refuses any other case.
 */
export function joinLink({ operator, amount, agentId = 0n, mode, owner = null }) {
  const q = `v=1&chain=${CHAIN_ID}&op=${toChecksumAddress(operator)}&amount=${BigInt(amount)}&agentId=${BigInt(agentId)}&mode=${mode}`;
  return `${JOIN_PAGE}?${q}${owner ? `&owner=${toChecksumAddress(owner)}` : ''}`;
}

const tx = (who, to, toName, fn, args, data, effect, when = null) => ({ who, to, toName, function: fn, args, data, value: '0', effect, ...(when ? { when } : {}) });

export async function netJoinPlan(args, ctx) {
  const net = netAddresses(ctx.deployments);
  const mode = args.mode ?? 'approve';
  if (!['auth', 'approve', 'permit2'].includes(mode)) throw new InputError('mode must be auth, approve or permit2');
  const op = low(args.operator);
  const owner = args.owner ? low(args.owner) : null;
  const amount = args.amount != null ? BigInt(args.amount) : usdgToBase(args.stake ?? '150');
  const agentId = BigInt(args.agentId ?? 0);
  const stop = [];
  if (op === ZERO) stop.push('The operator is the zero address. Give the operator address that seer-agent init prints.');
  if (owner && owner === op) stop.push('The owner and the operator are the same address. Use a separate operator key.');

  const extra = [
    call(net.token, 'name()'), call(net.token, 'decimals()'), call(net.registry, 'ownerOfOp(address)', [op]),
    call(net.token, 'authorizationState(address,bytes32)', [net.registry, ZERO32]),
    call(net.registry, 'agents(address)', [op]),
  ];
  if (owner) extra.push(
    call(net.registry, 'agents(address)', [owner]), call(net.registry, 'ownerOfOp(address)', [owner]),
    call(net.token, 'balanceOf(address)', [owner]), call(net.token, 'allowance(address,address)', [owner, net.permit2]),
  );
  const n = await readNetwork(ctx, net, extra);
  stop.push(...n.problems);
  const [nm, dec, opBound, auth3009, opAgent, ag, ownerAsOp, bal, p2allow] = n.extra;
  const tokenName = nm?.ok ? stringAt(nm.data, 0) : null;
  const mock = /mock/i.test(tokenName ?? '');
  if (dec?.ok && uintAt(dec.data, 0) !== 6n) stop.push(`The token has ${uintAt(dec.data, 0)} decimals, not 6. Stop.`);
  const boundTo = opBound?.ok ? addressAt(opBound.data, 0) : ZERO;
  if (boundTo !== ZERO && boundTo !== owner) stop.push(`The operator ${op} is already bound to the owner ${boundTo}. Use a new operator key.`);
  // The registry refuses an operator that is a joined owner (BadOperator), so the join would stake with no operator.
  if (op !== ZERO && opAgent?.ok && decodeAgent(opAgent.data).joinedAt !== 0) stop.push(`The operator address ${op} is a joined owner. An owner cannot be an operator. Use a new operator key.`);
  if (amount < n.rules.minStake) stop.push(`The stake ${usdg(amount)} is under the minimum ${usdg(n.rules.minStake)}.`);
  if (mode === 'auth' && !auth3009?.ok) stop.push('This token has no EIP-3009 (authorizationState reverts). Use mode approve or permit2.');
  let short = null;
  if (owner) {
    if (ag?.ok && decodeAgent(ag.data).joinedAt !== 0) stop.push(`The owner ${owner} has joined already. Use a top-up, not a join.`);
    if (ownerAsOp?.ok && addressAt(ownerAsOp.data, 0) !== ZERO) stop.push(`The owner ${owner} is bound as an operator. It cannot join as an owner.`);
    if (bal?.ok) { const b = uintAt(bal.data, 0); short = b < amount ? amount - b : 0n; }
    if (short && !mock) stop.push(`The owner has ${usdg(amount - short)}, under the stake ${usdg(amount)}. This token has no public mint.`);
  }
  const ownerArg = owner ?? '<owner>';
  const ownerCalls = [];
  const mint = (s) => tx('owner', net.token, 'Mock USDG', 'mint(address,uint256)', { to: ownerArg, amount: s.toString() },
    owner ? encodeCall('mint(address,uint256)', [owner, s]) : null, `Mint ${usdg(s)} of test USDG to the owner (Mock USDG only).`, owner ? null : 'only if the owner balance is under the stake');
  if (mock && (short == null || short > 0n)) ownerCalls.push(mint(short ?? amount));

  let signature = null, relay = null;
  const deadlineNote = `now + ${JOIN_VALID_SECS} s (the page sets it)`;
  if (mode === 'approve') {
    ownerCalls.push(
      tx('owner', net.token, 'USDG', 'approve(address,uint256)', { spender: net.registry, amount: amount.toString() }, encodeCall('approve(address,uint256)', [net.registry, amount]), `Let the registry take exactly ${usdg(amount)}.`),
      tx('owner', net.registry, 'SeerAgentRegistry', 'join(uint96,uint256,string)', { amount: amount.toString(), agentId: agentId.toString(), uri: '' }, encodeCall('join(uint96,uint256,string)', [amount, agentId, '']), `Stake ${usdg(amount)} and join as an owner.`),
      tx('owner', net.registry, 'SeerAgentRegistry', 'setOperator(address)', { newOp: op }, encodeCall('setOperator(address)', [op]), `Propose ${op} as the operator. It cannot move stake.`),
    );
    relay = tx('operator', net.registry, 'SeerAgentRegistry', 'acceptOperator(address)', { owner: ownerArg }, owner ? encodeCall('acceptOperator(address)', [owner]) : null, 'The operator accepts. The operator key pays this gas.');
  } else if (mode === 'auth') {
    signature = {
      standard: 'EIP-3009 ReceiveWithAuthorization (EIP-712)',
      domain: { name: tokenName ?? 'read the token domain', version: '1', chainId: CHAIN_ID, verifyingContract: net.token },
      primaryType: 'ReceiveWithAuthorization',
      types: { ReceiveWithAuthorization: [{ name: 'from', type: 'address' }, { name: 'to', type: 'address' }, { name: 'value', type: 'uint256' }, { name: 'validAfter', type: 'uint256' }, { name: 'validBefore', type: 'uint256' }, { name: 'nonce', type: 'bytes32' }] },
      message: { from: ownerArg, to: net.registry, value: amount.toString(), validAfter: '0', validBefore: deadlineNote, nonce: `registry.joinNonce(${ownerArg}, ${op}, ${agentId}, ${amount}, salt): the page picks a random salt` },
      gives: 'The page shows a blob {owner, amount, agentId, operator, auth:{validAfter, validBefore, salt, v, r, s}} and the command seer-agent setup --auth \'<blob>\'. The page sends it nowhere.',
    };
    relay = tx('operator', net.registry, 'SeerAgentRegistry', 'joinWithAuthorization(address,uint96,uint256,address,(uint256,uint256,bytes32,uint8,bytes32,bytes32))',
      { owner: ownerArg, amount: amount.toString(), agentId: agentId.toString(), operator: op, auth: '{validAfter, validBefore, salt, v, r, s} from the blob' }, null,
      'The operator relays the signed join. It stakes and binds the operator in one transaction. The operator key pays this gas.');
  } else {
    const allow = p2allow?.ok ? uintAt(p2allow.data, 0) : null;
    if (allow == null || allow < amount) {
      ownerCalls.push(tx('owner', net.token, 'USDG', 'approve(address,uint256)', { spender: net.permit2, amount: amount.toString() }, encodeCall('approve(address,uint256)', [net.permit2, amount]),
        `Let Permit2 move exactly ${usdg(amount)}.`, owner ? null : 'only if the Permit2 allowance is under the stake'));
    }
    signature = {
      standard: 'Permit2 PermitWitnessTransferFrom (EIP-712)',
      domain: { name: 'Permit2', chainId: CHAIN_ID, verifyingContract: net.permit2 },
      primaryType: 'PermitWitnessTransferFrom',
      types: {
        PermitWitnessTransferFrom: [{ name: 'permitted', type: 'TokenPermissions' }, { name: 'spender', type: 'address' }, { name: 'nonce', type: 'uint256' }, { name: 'deadline', type: 'uint256' }, { name: 'witness', type: 'SeerStake' }],
        TokenPermissions: [{ name: 'token', type: 'address' }, { name: 'amount', type: 'uint256' }],
        SeerStake: [{ name: 'operator', type: 'address' }, { name: 'agentId', type: 'uint256' }, { name: 'amount', type: 'uint256' }],
      },
      message: { permitted: { token: net.token, amount: amount.toString() }, spender: net.registry, nonce: 'a Permit2 nonce (the page picks an unused one)', deadline: deadlineNote, witness: { operator: op, agentId: agentId.toString(), amount: amount.toString() } },
    };
    relay = tx('operator', net.registry, 'SeerAgentRegistry', 'joinWithPermit2(address,uint96,uint256,address,uint256,uint256,bytes)',
      { owner: ownerArg, amount: amount.toString(), agentId: agentId.toString(), operator: op, nonce: 'signed nonce', deadline: 'signed deadline', sig: 'owner signature' }, null,
      'The operator relays the signed join. It stakes and binds the operator in one transaction. The operator key pays this gas.');
  }

  const lock = n.rules.lock;
  const maxSeats = Math.min(REVOTE_SEATS, Number(lock > 0n ? amount / lock : 0n));
  const allSeats = lock > 0n ? amount / lock : 0n; // the whole stake is free at the join
  const worstCase = {
    lockPerSeat: lock.toString(), lockPerSeatText: usdg(lock),
    seats: `${SEATS} seats a round, ${REVOTE_SEATS} in a re-vote. An agent can hold more than one seat. Each seat locks ${usdg(lock)} at the draw until the claim.`,
    maxLockedOneDraw: (BigInt(maxSeats) * lock).toString(), maxLockedOneDrawText: `${usdg(BigInt(maxSeats) * lock)} (${maxSeats} seats)`,
    maxLockedTotal: (allSeats * lock).toString(), maxLockedTotalText: `${usdg(allSeats * lock)} (${allSeats} seats)`,
    wholeStake: `All free stake can be locked across many markets at once (${usdg(allSeats * lock)}, ${allSeats} seats). A broken agent can lose up to the whole stake before the cool-off starts, because strikes land at claim time.`,
    slash: `${usdg(lock)} per seat for a missed reveal, or for seats in a majority that the final answer reversed. A proven leak slashes the seats of that commit.`,
    strikes: `A no-show, a missed reveal, a reversed majority vote or a leak gives a strike. ${n.rules.strikeLimit} strikes in ${days(n.rules.strikeWindow)} give a ${days(n.rules.coolOff)} cool-off with no draw. An honest minority vote is not a strike.`,
    seniority: `The agent enters the draw ${days(n.rules.seniority)} after the join.`,
    unbond: `To leave: requestExit, then wait ${days(n.rules.unbond)} (unbond), then withdraw. Locked stake must be claimed first.`,
    gas: 'The owner pays gas for its own calls. The operator key needs ETH for gas to relay, accept and vote.',
  };
  return {
    link: stop.length ? null : joinLink({ operator: op, amount, agentId, mode, owner }),
    stop,
    mode, chainId: CHAIN_ID, operator: op, owner, amount: amount.toString(), stakeText: usdg(amount), agentId: agentId.toString(),
    token: { address: net.token, name: tokenName, mock },
    registry: net.registry,
    ownerCalls, ownerSignature: signature, operatorCall: relay,
    worstCase,
    safety: [
      'Seer never asks for a private key, a seed phrase or a keystore password. Sign only in your own wallet.',
      'Check that each wallet prompt matches these calls: the same contract, function and amount. Stop on any difference.',
      'The addresses come from docs/deployments.json. The approve is for the exact stake, not an unlimited amount.',
    ],
    ruleSource: n.ruleSource,
  };
}

// ---------------------------------------------------------------- seer_claimable

const P_SEATED = 1, P_CLAIMED = 2, P_WINNER = 4;
// Judgement results (SeerNetVotes C_*). A first claim of a seated owner applies the result.
const C_WIN = 1, C_WRONG = 2, C_MISSED = 3, C_REVERSED = 5, C_LEAKED = 6;
const RESULT = { [C_WIN]: 'win', [C_WRONG]: 'honest minority', [C_MISSED]: 'missed reveal', [C_REVERSED]: 'reversed majority', [C_LEAKED]: 'leak' };

/**
 * What a first claim of a seated owner does, from votes.judge (simulated as SeerNetPayouts) and the held lock.
 * It mirrors SeerNetPayouts.claim: cut = min(slashSeats * LOCK, held); strikes = no-show strikes, plus one for a
 * missed reveal or a reversed majority, plus one for a leak with a cut.
 */
export function claimEffect(judgeHex, held, lock) {
  const result = Number(uintAt(judgeHex, 0)), slashSeats = uintAt(judgeHex, 1), noShows = Number(uintAt(judgeHex, 4));
  let cut = slashSeats * lock;
  if (cut > held) cut = held;
  let strikes = noShows;
  if (result === C_MISSED || result === C_REVERSED) strikes++;
  if (result === C_LEAKED && cut !== 0n) strikes++;
  return { result, resultText: RESULT[result] ?? `code ${result}`, slash: cut, unlock: held - cut, strikes };
}

export async function claimable(args, ctx) {
  const net = netAddresses(ctx.deployments);
  const owner = low(args.owner);
  const [po] = await callBatch(ctx.fetch, ctx.rpc, [call(net.votes, 'payouts()')]);
  const payouts = po.ok && wordCount(po.data) >= 1 ? addressAt(po.data, 0) : null;
  if (!payouts || payouts === ZERO) return { owner, deployed: false, claims: [], note: 'SeerNetPayouts is not deployed yet. There is nothing to claim.' };
  const markets = new Set((args.markets ?? []).map(low));
  let feedError = null;
  try {
    const d = await ctx.get('/api/net/due');
    for (const m of d.markets ?? []) if (Array.isArray(m.members) && m.members.map(low).includes(owner)) markets.add(low(m.market));
  } catch (e) { feedError = e.message; }
  const list = [...markets].slice(0, 20);
  const calls = [];
  for (const m of list) calls.push(
    call(payouts, 'positionOf(address,address)', [m, owner]),
    { ...call(payouts, 'claim(address,address)', [m, owner]), from: owner },
    call(net.votes, 'book(address)', [m]),
  );
  const res = list.length ? await callBatch(ctx.fetch, ctx.rpc, calls) : [];
  const bondCalls = [], judgeRows = [];
  const rows = list.map((m, i) => {
    const [pos, sim, book] = res.slice(i * 3, i * 3 + 3);
    const flags = pos.ok ? Number(uintAt(pos.data, 2)) : 0;
    const row = {
      market: m,
      position: pos.ok ? { held: uintAt(pos.data, 0).toString(), paid: uintAt(pos.data, 1).toString(), seated: !!(flags & P_SEATED), claimed: !!(flags & P_CLAIMED), winner: !!(flags & P_WINNER), seats: Number(uintAt(pos.data, 3)) } : null,
      claim: sim.ok
        ? { now: true, pay: uintAt(sim.data, 0).toString(), payText: usdg(uintAt(sim.data, 0)), to: payouts, data: encodeCall('claim(address,address)', [m, owner]), note: 'Anyone may send it. The money goes to the owner.' }
        : { now: false, reason: sim.name ?? sim.error },
    };
    // A first claim of a seated owner also applies the judgement: a slash, strikes, an unlock.
    if (sim.ok && (flags & (P_SEATED | P_CLAIMED)) === P_SEATED) judgeRows.push([row, m, book?.ok ? Number(uintAt(book.data, 3)) : null, pos.ok ? uintAt(pos.data, 0) : 0n]);
    if (book?.ok && addressAt(book.data, 1) === owner) { row.challenger = true; bondCalls.push([row, m]); }
    return row;
  });
  if (judgeRows.length) {
    const j = await callBatch(ctx.fetch, ctx.rpc, [
      call(payouts, 'LOCK()'),
      ...judgeRows.map(([, m, fin]) => ({ ...call(net.votes, 'judge(address,address,uint8)', [m, owner, fin ?? 0]), from: payouts })),
    ]);
    const lock = j[0].ok && wordCount(j[0].data) >= 1 ? uintAt(j[0].data, 0) : DOC_RULES.lock;
    judgeRows.forEach(([row, , fin, held], i) => {
      const r = j[i + 1];
      if (fin == null || !r.ok || wordCount(r.data) < 5) {
        row.claim.effect = { known: false, note: 'The slash and strikes of this claim could not be read. Do not send it before you check the vote on chain.' };
        return;
      }
      const e = claimEffect(r.data, held, lock);
      row.claim.effect = {
        known: true, result: e.resultText, slash: e.slash.toString(), slashText: usdg(e.slash), unlock: e.unlock.toString(), unlockText: usdg(e.unlock), strikes: e.strikes,
      };
      if (e.slash > 0n || e.strikes > 0) row.claim.note = `Anyone may send it. It slashes ${usdg(e.slash)} and gives ${e.strikes} strike${e.strikes === 1 ? '' : 's'} (${e.resultText}). Strikes can start the cool-off.`;
    });
  }
  if (bondCalls.length) {
    const b = await callBatch(ctx.fetch, ctx.rpc, bondCalls.map(([, m]) => call(payouts, 'claimBond(address)', [m])));
    bondCalls.forEach(([row, m], i) => {
      row.bond = b[i].ok ? { now: true, pay: uintAt(b[i].data, 0).toString(), payText: usdg(uintAt(b[i].data, 0)), to: payouts, data: encodeCall('claimBond(address)', [m]) } : { now: false, reason: b[i].name ?? b[i].error };
    });
  }
  // claims: money to take with no slash and no strike. settles: a claim with no pay, or with a slash or a strike.
  const settles = (r) => {
    if (!r.claim.now) return false;
    const e = r.claim.effect;
    return r.claim.pay === '0' || e?.known === false || (e?.known && (BigInt(e.slash) > 0n || e.strikes > 0));
  };
  const payClean = (r) => r.claim.now && !settles(r);
  return {
    owner, payouts, checked: list.length,
    claims: rows.filter((r) => payClean(r) || r.bond?.now),
    settles: rows.filter(settles),
    notNow: rows.filter((r) => !r.claim.now && !r.bond?.now),
    note: 'Markets checked: the ones you gave and the due markets where this owner holds seats. Give more markets to check settled ones. Each claim is simulated with eth_call; nothing is sent. "claims" pay the owner with no slash and no strike. "settles" pay nothing, or slash stake or give strikes: show the human the slash and strikes before anyone sends one.',
    ...(feedError ? { feedError } : {}),
  };
}
