import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { keccak256, selector, encodeCall, errorName, toChecksumAddress } from '../src/evm.mjs';
import { joinLink, netAddresses, usdgToBase, stepOf, decodeAgent, JOIN_PAGE } from '../src/net.mjs';
import { TOOLS, callTool } from '../src/tools.mjs';
import { handleMessage } from '../src/protocol.mjs';

const D = JSON.parse(readFileSync(new URL('../../../docs/deployments.json', import.meta.url), 'utf8'));
const NET = netAddresses(D);
const RPC = 'https://rpc.test.invalid';
const OWNER = '0x' + 'a'.repeat(40), OP = '0x' + 'b'.repeat(40), OTHER = '0x' + 'c'.repeat(40);
const PANEL = '0x' + 'd'.repeat(40), PAYOUTS = '0x' + 'e'.repeat(40);
const M1 = '0x' + '1'.repeat(40), M2 = '0x' + '2'.repeat(40);
const NOW = 1_800_000_000;
// Mixed-case vectors from agents/seer-agent/src/handoff.rs (link_exact_format).
const CK_OP = '0x52908400098527886E0F7030069857D2E4169EE7', CK_OWNER = '0x8617E340B3D01FA5F11F306F4090FD50E238070D';
const LINK_OP = toChecksumAddress(OP), LINK_OWNER = toChecksumAddress(OWNER);

const w = (v) => BigInt(v).toString(16).padStart(64, '0');
const aw = (a) => a.slice(2).toLowerCase().padStart(64, '0');
const ret = (...words) => '0x' + words.join('');
const strRet = (s) => { const h = Buffer.from(s).toString('hex'); return ret(w(32), w(h.length / 2), h.padEnd(64, '0')); };
const revert = (sig) => ({ error: { code: 3, message: 'execution reverted', data: sig ? selector(sig) : '0x' } });

/**
 * A fake chain: state → JSON-RPC answers by (to, selector). Unknown calls revert with empty data.
 * deployed: panel and payouts set. agents: owner → fields. ops: operator → owner.
 */
function chain({ deployed = true, token3009 = true, agents = {}, ops = {}, balance = 0n, p2allow = 0n, positions = {}, claims = {}, books = {}, panels = {}, bonds = {}, judges = {}, chainId = 46630 } = {}) {
  const sel = (s) => selector(s);
  const H = {
    [sel('panel()')]: () => (deployed ? { result: ret(aw(PANEL)) } : revert()),
    [sel('payouts()')]: () => (deployed ? { result: ret(aw(PAYOUTS)) } : revert()),
    [sel('token()')]: () => ({ result: ret(aw(NET.token)) }),
    [sel('totalStake()')]: () => ({ result: ret(w(450_000_000)) }),
    [sel('MIN_STAKE()')]: () => ({ result: ret(w(100_000_000)) }),
    [sel('LOCK()')]: () => ({ result: ret(w(20_000_000)) }),
    [sel('SENIORITY()')]: () => ({ result: ret(w(86_400)) }),
    [sel('UNBOND()')]: () => ({ result: ret(w(172_800)) }),
    [sel('STRIKE_LIMIT()')]: () => ({ result: ret(w(3)) }),
    [sel('STRIKE_WINDOW()')]: () => ({ result: ret(w(30 * 86_400)) }),
    [sel('COOL_OFF()')]: () => ({ result: ret(w(7 * 86_400)) }),
    [sel('MAX_WEIGHT()')]: () => ({ result: ret(w(1_000_000_000)) }),
    [sel('name()')]: () => ({ result: strRet('Mock USDG') }),
    [sel('decimals()')]: () => ({ result: ret(w(6)) }),
    [sel('authorizationState(address,bytes32)')]: () => (token3009 ? { result: ret(w(0)) } : revert()),
    [sel('balanceOf(address)')]: () => ({ result: ret(w(balance)) }),
    [sel('allowance(address,address)')]: () => ({ result: ret(w(p2allow)) }),
    [sel('frozen()')]: () => ({ result: ret(w(0)) }),
    [sel('ownerOfOp(address)')]: (a) => ({ result: ret(aw(ops[a[0]] ?? '0x' + '0'.repeat(40))) }),
    [sel('agents(address)')]: (a) => {
      const g = agents[a[0]] ?? {};
      return { result: ret(w(g.stake ?? 0), w(g.locked ?? 0), w(g.joinedAt ?? 0), w(g.exitAt ?? 0), w(g.coolUntil ?? 0), w(g.weight ?? 0), aw(g.op ?? '0x' + '0'.repeat(40)), aw(g.pendingOp ?? '0x' + '0'.repeat(40)), w(g.agentId ?? 0)) };
    },
    [sel('trackRecord(address)')]: (a) => { const g = agents[a[0]] ?? {}; return { result: ret(w(g.votes ?? 0), w(g.wins ?? 0), w(g.strikes ?? 0)) }; },
    [sel('positionOf(address,address)')]: (a) => { const p = positions[a[0]] ?? {}; return { result: ret(w(p.held ?? 0), w(p.paid ?? 0), w(p.flags ?? 0), w(p.seats ?? 0)) }; },
    [sel('claim(address,address)')]: (a) => (claims[a[0]] != null ? { result: ret(w(claims[a[0]])) } : revert('NothingToClaim()')),
    [sel('claimBond(address)')]: (a) => (bonds[a[0]] != null ? { result: ret(w(bonds[a[0]])) } : revert('NothingToClaim()')),
    [sel('book(address)')]: (a) => { const b = books[a[0]] ?? {}; return { result: ret(aw(b.creator ?? OTHER), aw(b.challenger ?? '0x' + '0'.repeat(40)), w(0), w(b.fin ?? 0), w(0), w(0)) }; },
    // votes.judge: only SeerNetPayouts may call it (the eth_call sets from).
    [sel('judge(address,address,uint8)')]: (a, raw, m) => {
      const g = judges[a[0]];
      if (!g || m.params[0].from !== PAYOUTS || Number(BigInt('0x' + raw[2])) !== (books[a[0]]?.fin ?? 0)) return revert();
      return { result: ret(w(g.result), w(g.slashSeats ?? 0), w(g.seats ?? 0), w(0), w(g.strikes ?? 0)) };
    },
    [sel('panelOf(address,address,uint8)')]: (a, raw) => {
      const p = panels[`${a[1]}:${Number(BigInt('0x' + raw[2]))}`];
      if (!p) return { result: ret(w(256), w(288), w(0), w(0), w(0), w(0), w(0), w(0), w(0), w(0)) };
      const n = p.members.length, offS = 256 + 32 * (n + 1);
      return { result: ret(w(256), w(offS), w(p.slot), w(p.beaconRound), w(p.drawnAt), w(7), w(p.filled), w(p.tries), w(n), ...p.members.map(aw), w(n), ...p.seats.map(w)) };
    },
  };
  const calls = [];
  const fetch = async (url, init) => {
    assert.equal(url, RPC);
    const body = JSON.parse(init.body);
    const one = (m) => {
      calls.push(m);
      if (m.method === 'eth_chainId') return { jsonrpc: '2.0', id: m.id, result: '0x' + chainId.toString(16) };
      if (m.method === 'eth_getBlockByNumber') return { jsonrpc: '2.0', id: m.id, result: { timestamp: '0x' + NOW.toString(16) } };
      assert.equal(m.method, 'eth_call', 'read calls only');
      const { data } = m.params[0];
      const h = H[data.slice(0, 10)];
      const raw = data.slice(10).match(/.{64}/g) ?? [];
      return { jsonrpc: '2.0', id: m.id, ...(h ? h(raw.map((x) => '0x' + x.slice(24)), raw, m) : revert()) };
    };
    return Response.json(Array.isArray(body) ? body.map(one) : one(body));
  };
  return { fetch, calls };
}

/** fetch for both the chain RPC and the app /api routes. */
const both = (c, routes = {}) => async (url, init) => {
  if (url === RPC) return c.fetch(url, init);
  const u = new URL(url), hit = routes[u.pathname];
  return hit ? Response.json(hit) : Response.json({ error: 'not found' }, { status: 404 });
};
const ctx = (c, routes) => ({ fetch: both(c, routes), rpc: RPC, base: 'https://app.seer.zone', now: () => NOW * 1000 });

test('keccak-256 and selectors match known values; join calldata matches cast', () => {
  assert.equal(keccak256(''), '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
  assert.equal(keccak256('a'.repeat(200)), '0x96ea54061def936c4be90b518992fdc6f12f535068a256229aca54267b4d084d');
  assert.equal(selector('transfer(address,uint256)'), '0xa9059cbb');
  assert.equal(selector('agents(address)'), '0xfd66091e');
  assert.equal(encodeCall('join(uint96,uint256,string)', [150_000_000n, 0n, '']),
    '0x71be643d' + w(150_000_000) + w(0) + w(96) + w(0));
  assert.equal(errorName(selector('NothingToClaim()')), 'NothingToClaim');
});

test('addresses come from docs/deployments.json; the join link has the exact format', () => {
  assert.equal(NET.registry, D.agentNetwork.SeerAgentRegistry.toLowerCase());
  assert.equal(NET.token, D.agentNetwork.token.toLowerCase());
  assert.equal(JOIN_PAGE, 'https://app.seer.zone/join');
  // op and owner are EIP-55 checksummed (the join page refuses any other case), even from lower-case input.
  assert.equal(joinLink({ operator: CK_OP.toLowerCase(), amount: 150_000_000n, agentId: 0n, mode: 'approve' }),
    'https://app.seer.zone/join?v=1&chain=46630&op=0x52908400098527886E0F7030069857D2E4169EE7&amount=150000000&agentId=0&mode=approve');
  assert.equal(joinLink({ operator: CK_OP.toLowerCase(), amount: 1n, agentId: 7n, mode: 'auth', owner: CK_OWNER.toLowerCase() }),
    'https://app.seer.zone/join?v=1&chain=46630&op=0x52908400098527886E0F7030069857D2E4169EE7&amount=1&agentId=7&mode=auth&owner=0x8617E340B3D01FA5F11F306F4090FD50E238070D');
  assert.equal(usdgToBase('150'), 150_000_000n);
  assert.equal(usdgToBase('0.5'), 500_000n);
  assert.throws(() => usdgToBase('1.1234567'));
  assert.deepEqual(['drawing', 'revote-commit', 'reveal', 'count', 'draw-missed', 'answered'].map(stepOf), ['draw', 'commit', 'reveal', 'finalize', 'finalize', null]);
});

test('EIP-55: known vectors; a join link equals the CLI test vectors in handoff.rs', () => {
  // EIP-55 spec vectors.
  for (const a of ['0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed', '0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359', '0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB', '0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDb'])
    assert.equal(toChecksumAddress(a.toLowerCase()), a);
  assert.throws(() => toChecksumAddress('0x12'));
  const rs = readFileSync(new URL('../../seer-agent/src/handoff.rs', import.meta.url), 'utf8');
  const vectors = [...rs.matchAll(/"(https:\/\/app\.seer\.zone\/join\?v=1[^"]+)"/g)].map((x) => x[1]);
  assert.ok(vectors.length >= 2, 'the CLI test vectors are in handoff.rs');
  assert.equal(vectors[0], joinLink({ operator: CK_OP.toLowerCase(), amount: 150_000_000n, agentId: 0n, mode: 'auth' }));
  assert.equal(vectors[1], joinLink({ operator: CK_OP.toLowerCase(), amount: 150_000_000n, agentId: 12n, mode: 'permit2', owner: CK_OWNER.toLowerCase() }));
});

test('join plan, approve mode: mint if short, exact approve, join, setOperator, then acceptOperator', async () => {
  const c = chain({ balance: 50_000_000n });
  const p = await callTool('seer_net_join_plan', { operator: OP, stake: '150', owner: OWNER }, ctx(c));
  assert.deepEqual(p.stop, []);
  assert.equal(p.link, `https://app.seer.zone/join?v=1&chain=46630&op=${LINK_OP}&amount=150000000&agentId=0&mode=approve&owner=${LINK_OWNER}`);
  assert.notEqual(LINK_OP, OP); // the vector has checksum letters, so a lower-case link fails here
  assert.deepEqual(p.ownerCalls.map((x) => x.function), ['mint(address,uint256)', 'approve(address,uint256)', 'join(uint96,uint256,string)', 'setOperator(address)']);
  assert.equal(p.ownerCalls[0].args.amount, '100000000'); // only the short part
  assert.equal(p.ownerCalls[1].to, NET.token);
  assert.equal(p.ownerCalls[1].data, encodeCall('approve(address,uint256)', [NET.registry, 150_000_000n]));
  assert.equal(p.ownerCalls[2].to, NET.registry);
  assert.equal(p.ownerCalls[3].data, encodeCall('setOperator(address)', [OP]));
  assert.equal(p.operatorCall.who, 'operator');
  assert.equal(p.operatorCall.data, encodeCall('acceptOperator(address)', [OWNER]));
  assert.equal(p.worstCase.lockPerSeat, '20000000');
  assert.match(p.worstCase.maxLockedOneDrawText, /140 USDG \(7 seats\)/);
  assert.match(p.worstCase.unbond, /2 days/);
  // The whole stake can be locked across markets; strikes land at claim time.
  assert.equal(p.worstCase.maxLockedTotal, '140000000');
  assert.match(p.worstCase.maxLockedTotalText, /140 USDG \(7 seats\)/);
  assert.match(p.worstCase.wholeStake, /lose up to the whole stake before the cool-off starts, because strikes land at claim time/);
  const big = await callTool('seer_net_join_plan', { operator: OP, stake: '500', owner: OWNER }, ctx(chain({ balance: 500_000_000n })));
  assert.match(big.worstCase.maxLockedOneDrawText, /300 USDG \(15 seats\)/);
  assert.match(big.worstCase.maxLockedTotalText, /500 USDG \(25 seats\)/);
  assert.match(p.safety.join(' '), /never asks for a private key/);
  for (const m of c.calls) assert.notEqual(m.method, 'eth_sendTransaction');
  // Enough balance: no mint.
  const q = await callTool('seer_net_join_plan', { operator: OP, stake: '150', owner: OWNER }, ctx(chain({ balance: 200_000_000n })));
  assert.equal(q.ownerCalls[0].function, 'approve(address,uint256)');
});

test('join plan, auth and permit2 modes: the message to sign is decoded and the operator relays', async () => {
  const a = await callTool('seer_net_join_plan', { operator: OP, stake: '150', mode: 'auth' }, ctx(chain()));
  assert.equal(a.link, `https://app.seer.zone/join?v=1&chain=46630&op=${LINK_OP}&amount=150000000&agentId=0&mode=auth`);
  assert.equal(a.ownerSignature.primaryType, 'ReceiveWithAuthorization');
  assert.equal(a.ownerSignature.domain.name, 'Mock USDG');
  assert.equal(a.ownerSignature.message.to, NET.registry);
  assert.match(a.ownerSignature.message.nonce, /joinNonce/);
  assert.match(a.operatorCall.function, /^joinWithAuthorization\(address,uint96,uint256,address,\(uint256,uint256,bytes32,uint8,bytes32,bytes32\)\)$/);
  const p = await callTool('seer_net_join_plan', { operator: OP, stake: '200', mode: 'permit2', owner: OWNER }, ctx(chain({ balance: 500_000_000n })));
  assert.deepEqual(p.ownerCalls.map((x) => x.args.spender), [NET.permit2]);
  assert.equal(p.ownerCalls[0].args.amount, '200000000');
  assert.deepEqual(p.ownerSignature.message.witness, { operator: OP, agentId: '0', amount: '200000000' });
  assert.equal(p.ownerSignature.message.spender, NET.registry);
  const done = await callTool('seer_net_join_plan', { operator: OP, stake: '200', mode: 'permit2', owner: OWNER }, ctx(chain({ balance: 500_000_000n, p2allow: 200_000_000n })));
  assert.deepEqual(done.ownerCalls, []);
});

test('join plan stops with no link on any mismatch', async () => {
  const notDeployed = await callTool('seer_net_join_plan', { operator: OP }, ctx(chain({ deployed: false })));
  assert.equal(notDeployed.link, null);
  assert.match(notDeployed.stop.join(' '), /not deployed/);
  const bound = await callTool('seer_net_join_plan', { operator: OP, owner: OWNER }, ctx(chain({ ops: { [OP]: OTHER } })));
  assert.equal(bound.link, null); assert.match(bound.stop.join(' '), /already bound/);
  const no3009 = await callTool('seer_net_join_plan', { operator: OP, mode: 'auth' }, ctx(chain({ token3009: false })));
  assert.equal(no3009.link, null); assert.match(no3009.stop.join(' '), /EIP-3009/);
  const low = await callTool('seer_net_join_plan', { operator: OP, stake: '50' }, ctx(chain()));
  assert.match(low.stop.join(' '), /under the minimum/);
  const joined = await callTool('seer_net_join_plan', { operator: OP, owner: OWNER }, ctx(chain({ agents: { [OWNER]: { stake: 1, joinedAt: 1 } } })));
  assert.match(joined.stop.join(' '), /joined already/);
  const same = await callTool('seer_net_join_plan', { operator: OWNER, owner: OWNER }, ctx(chain()));
  assert.match(same.stop.join(' '), /same address/);
  const wrongChain = await callTool('seer_net_join_plan', { operator: OP }, ctx(chain({ chainId: 1 })));
  assert.equal(wrongChain.link, null);
  // The registry refuses an operator that is a joined owner (BadOperator): no link, in every mode.
  for (const mode of ['approve', 'auth', 'permit2']) {
    const opIsOwner = await callTool('seer_net_join_plan', { operator: OP, owner: OWNER, mode }, ctx(chain({ balance: 500_000_000n, agents: { [OP]: { stake: 100_000_000, joinedAt: 5 } } })));
    assert.equal(opIsOwner.link, null, mode); assert.match(opIsOwner.stop.join(' '), /is a joined owner/);
  }
  // The zero address: refused at the input, and the plan itself stops.
  const zeroIn = await handleMessage({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'seer_net_join_plan', arguments: { operator: '0x' + '0'.repeat(40) } } }, ctx(chain()));
  assert.equal(zeroIn.result.isError, true); assert.match(zeroIn.result.content[0].text, /zero address/);
  const { netJoinPlan } = await import('../src/net.mjs');
  const c0 = chain();
  const zero = await netJoinPlan({ operator: '0x' + '0'.repeat(40) }, { ...ctx(c0), get: async () => ({}) });
  assert.equal(zero.link, null); assert.match(zero.stop.join(' '), /zero address/);
});

test('net status: an operator address resolves to its owner; seniority, strikes and readiness', async () => {
  const c = chain({ ops: { [OP]: OWNER }, agents: { [OWNER]: { stake: 400_000_000, locked: 40_000_000, joinedAt: NOW - 2 * 86_400, weight: 400_000_000, op: OP, votes: 5, wins: 4, strikes: 1 } } });
  const s = await callTool('seer_net_status', { address: OP }, ctx(c, { '/api/net/agents': { total: '400000000', agents: [{ owner: OWNER }] } }));
  assert.equal(s.deployed, true);
  assert.equal(s.addresses.panel, PANEL);
  assert.equal(s.agentCount, 1);
  assert.equal(s.agent.role, 'operator');
  assert.equal(s.agent.owner, OWNER);
  assert.equal(s.agent.freeText, '360 USDG');
  assert.equal(s.agent.seatRoom, 18);
  assert.equal(s.agent.seniorityDone, true);
  assert.deepEqual(s.agent.trackRecord, { votes: 5, wins: 4, strikesInWindow: 1 });
  assert.equal(s.agent.ready, true);
  const fresh = await callTool('seer_net_status', { address: OWNER }, ctx(chain({ agents: { [OWNER]: { stake: 150_000_000, joinedAt: NOW - 3600, pendingOp: OP } } })));
  assert.equal(fresh.agent.ready, false);
  assert.match(fresh.agent.next.join(' '), /acceptOperator/);
  assert.match(fresh.agent.next.join(' '), /Seniority ends/);
  assert.equal(fresh.agentCount, null); // the feed failed: no count, not a crash
  assert.ok(fresh.feedError);
  // The first registry has 8 words (no weight).
  assert.equal(decodeAgent(ret(w(1), w(0), w(5), w(0), w(0), aw(OP), aw(OTHER), w(3))).op, OP);
});

test('seats: panelOf of a round, the round from the due list when not given', async () => {
  const c = chain({ panels: { [`${M1}:1`]: { members: [OWNER, OTHER], seats: [4, 3], slot: 3600, beaconRound: 99, drawnAt: 3700, filled: 7, tries: 9 } } });
  const s = await callTool('seer_net_seats', { market: M1 }, ctx(c, { '/api/net/due': { markets: [{ market: M1, round: 1, phase: 'commit' }] } }));
  assert.equal(s.round, 1);
  assert.deepEqual(s.members, [{ owner: OWNER, seats: 4 }, { owner: OTHER, seats: 3 }]);
  assert.equal(s.seatsTotal, 7);
  assert.equal(s.draw.beaconRound, 99);
  const none = await handleMessage({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: 'seer_net_seats', arguments: { market: M2 } } }, ctx(c, { '/api/net/due': { markets: [] } }));
  assert.equal(none.result.isError, true); assert.match(none.result.content[0].text, /Give the round/);
});

test('due: each row gets a step; filter by step and by seated owner', async () => {
  const due = { markets: [
    { market: M1, phase: 'drawing', round: 0, members: undefined },
    { market: M2, phase: 'revote-commit', round: 1, members: [OWNER], memberSeats: [3] },
  ], verify: 'A hint' };
  const c = chain();
  const all = await callTool('seer_net_due', {}, ctx(c, { '/api/net/due': due }));
  assert.deepEqual(all.markets.map((m) => m.step), ['draw', 'commit']);
  assert.deepEqual((await callTool('seer_net_due', { step: 'draw' }, ctx(c, { '/api/net/due': due }))).markets.map((m) => m.market), [M1]);
  assert.deepEqual((await callTool('seer_net_due', { owner: OWNER }, ctx(c, { '/api/net/due': due }))).markets.map((m) => m.market), [M2]);
});

test('claimable: simulated claims with calldata; a refused claim says why; a challenger bond', async () => {
  const c = chain({
    positions: { [M1]: { held: 60_000_000, flags: 1 }, [M2]: { flags: 3 } },
    claims: { [M1]: 25_000_000 },
    books: { [M1]: { fin: 1 }, [M2]: { challenger: OWNER } }, bonds: { [M2]: 20_000_000 },
    judges: { [M1]: { result: 1, seats: 3 } },
  });
  const r = await callTool('seer_claimable', { owner: OWNER, markets: [M1] }, ctx(c, { '/api/net/due': { markets: [{ market: M2, members: [OWNER] }] } }));
  assert.equal(r.checked, 2);
  const one = r.claims.find((x) => x.market === M1);
  assert.equal(one.claim.pay, '25000000');
  assert.equal(one.claim.data, encodeCall('claim(address,address)', [M1, OWNER]));
  assert.equal(one.position.held, '60000000');
  assert.deepEqual(one.claim.effect, { known: true, result: 'win', slash: '0', slashText: '0 USDG', unlock: '60000000', unlockText: '60 USDG', strikes: 0 });
  assert.deepEqual(r.settles, []);
  const two = r.claims.find((x) => x.market === M2);
  assert.equal(two.claim.now, false); assert.equal(two.claim.reason, 'NothingToClaim');
  assert.equal(two.bond.payText, '20 USDG');
  const off = await callTool('seer_claimable', { owner: OWNER }, ctx(chain({ deployed: false })));
  assert.equal(off.deployed, false);
});

test('claimable: a claim with a slash, a strike or no pay goes to settles, not claims', async () => {
  const M3 = '0x' + '3'.repeat(40), M4 = '0x' + '4'.repeat(40), M5 = '0x' + '5'.repeat(40);
  const c = chain({
    positions: { [M1]: { held: 60_000_000, flags: 1 }, [M2]: { held: 40_000_000, flags: 1 }, [M3]: { held: 20_000_000, flags: 1 }, [M4]: { held: 20_000_000, flags: 1 }, [M5]: { held: 0, paid: 5, flags: 7, seats: 3 } },
    // M1 missed reveal (pay 0, 3 seats slashed); M2 honest minority (pay 0, unlock); M3 win with a no-show strike; M4 judge unreadable; M5 a later winner claim.
    claims: { [M1]: 0, [M2]: 0, [M3]: 9_000_000, [M4]: 0, [M5]: 4_000_000 },
    books: { [M1]: { fin: 2 }, [M2]: { fin: 2 }, [M3]: { fin: 1 } },
    judges: { [M1]: { result: 3, slashSeats: 3, seats: 3 }, [M2]: { result: 2, seats: 2 }, [M3]: { result: 1, seats: 1, strikes: 1 } },
  });
  const r = await callTool('seer_claimable', { owner: OWNER, markets: [M1, M2, M3, M4, M5] }, ctx(c, { '/api/net/due': { markets: [] } }));
  assert.deepEqual(r.claims.map((x) => x.market), [M5]);
  assert.deepEqual(r.settles.map((x) => x.market), [M1, M2, M3, M4]);
  const missed = r.settles[0].claim;
  assert.deepEqual(missed.effect, { known: true, result: 'missed reveal', slash: '60000000', slashText: '60 USDG', unlock: '0', unlockText: '0 USDG', strikes: 1 });
  assert.match(missed.note, /slashes 60 USDG and gives 1 strike/);
  assert.equal(r.settles[1].claim.effect.strikes, 0); assert.equal(r.settles[1].claim.effect.unlock, '40000000');
  assert.equal(r.settles[2].claim.pay, '9000000'); assert.equal(r.settles[2].claim.effect.strikes, 1);
  assert.equal(r.settles[3].claim.effect.known, false);
  // judge is simulated as SeerNetPayouts (from), with the book's final outcome.
  assert.ok(c.calls.some((m) => m.method === 'eth_call' && m.params[0].data.startsWith(selector('judge(address,address,uint8)')) && m.params[0].from === PAYOUTS));
});

test('net tools are read-only and never take a secret', async () => {
  const names = ['seer_net_status', 'seer_net_seats', 'seer_net_due', 'seer_net_join_plan', 'seer_claimable'];
  for (const n of names) {
    const t = TOOLS.find((x) => x.name === n);
    assert.ok(t, n);
    assert.equal(t.annotations.readOnlyHint, true);
    for (const p of Object.keys(t.inputSchema.properties)) assert.doesNotMatch(p, /key|secret|password|seed|mnemonic|signature|sig/i, `${n}.${p}`);
  }
  const init = await handleMessage({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {} });
  assert.equal(init.result.capabilities.elicitation, undefined);
  assert.match(init.result.instructions, /Never ask a user for a private key/);
  const bad = await handleMessage({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'seer_net_join_plan', arguments: { operator: 'nope' } } });
  assert.equal(bad.result.isError, true); assert.match(bad.result.content[0].text, /^Input error/);
});

test('server.json lists the remote only: no npm package that a scope owner could replace', () => {
  const s = JSON.parse(readFileSync(new URL('../server.json', import.meta.url), 'utf8'));
  assert.equal(s.packages, undefined);
  assert.deepEqual(s.remotes, [{ type: 'streamable-http', url: 'https://app.seer.zone/mcp' }]);
});

test('docs: one connect prompt everywhere; the skill says the whole stake can be lost', () => {
  const PROMPT = 'Read https://app.seer.zone/skill/agent.md and set me up as a Seer agent with 150 test USDG. My owner wallet is my browser wallet. Never ask me for a private key, seed phrase or keystore password. Show me the link to sign and the decoded calls, then wait.';
  for (const f of ['../README.md', '../../../docs/run-an-agent.md', '../../../skills/seer-agent/README.md']) {
    const t = readFileSync(new URL(f, import.meta.url), 'utf8');
    const lines = t.split('\n').filter((l) => l.startsWith('Read https://app.seer.zone/skill/agent.md'));
    assert.deepEqual(lines, [PROMPT], f);
  }
  const skill = readFileSync(new URL('../../../skills/seer-agent/SKILL.md', import.meta.url), 'utf8');
  assert.match(skill, /lose up to the whole stake before the cool-off starts, because strikes land at claim time/);
});
