// Small EVM helpers for the read-only net tools: keccak-256, function selectors, ABI words and one
// JSON-RPC batch of eth_call. No dependency and no Node-only API (it runs in Cloudflare Pages too).
// Nothing here signs or sends a transaction.

// ---------------------------------------------------------------- keccak-256 (Keccak-f[1600], rate 136)

const M64 = (1n << 64n) - 1n;
const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n, 0x000000000000808bn, 0x0000000080000001n,
  0x8000000080008081n, 0x8000000000008009n, 0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n, 0x8000000000008002n, 0x8000000000000080n,
  0x000000000000800an, 0x800000008000000an, 0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
const rotl = (v, n) => (n === 0 ? v : ((v << BigInt(n)) | (v >> BigInt(64 - n))) & M64);

function keccakF(A) {
  const C = new Array(5), B = new Array(25);
  for (let r = 0; r < 24; r++) {
    for (let x = 0; x < 5; x++) C[x] = A[x] ^ A[x + 5] ^ A[x + 10] ^ A[x + 15] ^ A[x + 20];
    for (let x = 0; x < 5; x++) {
      const d = C[(x + 4) % 5] ^ rotl(C[(x + 1) % 5], 1);
      for (let y = 0; y < 25; y += 5) A[x + y] ^= d;
    }
    for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) B[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(A[x + 5 * y], ROT[x + 5 * y]);
    for (let y = 0; y < 25; y += 5) for (let x = 0; x < 5; x++) A[x + y] = B[x + y] ^ (~B[((x + 1) % 5) + y] & M64 & B[((x + 2) % 5) + y]);
    A[0] ^= RC[r];
  }
}

/** keccak-256 of bytes (Uint8Array) or a UTF-8 string → '0x' + 64 hex digits. */
export function keccak256(input) {
  const data = typeof input === 'string' ? new TextEncoder().encode(input) : input;
  const rate = 136, padded = new Uint8Array(Math.floor(data.length / rate) * rate + rate);
  padded.set(data);
  padded[data.length] ^= 0x01;
  padded[padded.length - 1] ^= 0x80;
  const A = new Array(25).fill(0n);
  for (let off = 0; off < padded.length; off += rate) {
    for (let i = 0; i < rate / 8; i++) {
      let lane = 0n;
      for (let b = 7; b >= 0; b--) lane = (lane << 8n) | BigInt(padded[off + i * 8 + b]);
      A[i] ^= lane;
    }
    keccakF(A);
  }
  let out = '';
  for (let i = 0; i < 4; i++) for (let b = 0; b < 8; b++) out += Number((A[i] >> BigInt(8 * b)) & 0xffn).toString(16).padStart(2, '0');
  return '0x' + out;
}

/** The 4-byte selector of a function or error signature, for example 'agents(address)'. */
export const selector = (sig) => keccak256(sig).slice(0, 10);

/** EIP-55 mixed-case form of a 20-byte address (keccak of the lower-case hex text). Throws on anything else. */
export function toChecksumAddress(a) {
  if (!/^0x[0-9a-fA-F]{40}$/.test(String(a))) throw new Error(`bad address: ${a}`);
  const hex = String(a).slice(2).toLowerCase();
  const hash = keccak256(hex).slice(2);
  return '0x' + [...hex].map((c, i) => (parseInt(hash[i], 16) >= 8 ? c.toUpperCase() : c)).join('');
}

// ---------------------------------------------------------------- ABI words

const utf8Hex = (s) => Array.from(new TextEncoder().encode(s), (b) => b.toString(16).padStart(2, '0')).join('');
const strip = (s) => String(s ?? '').replace(/^0x/, '');
const pad = (h) => h.padStart(64, '0');
/** One static argument as a 32-byte word: an address, a bool, a bytes32 or a uint. */
function word(type, v) {
  if (type === 'address') return pad(strip(v).toLowerCase());
  if (type === 'bool') return pad(v ? '1' : '0');
  if (type === 'bytes32') return strip(v).toLowerCase().padEnd(64, '0');
  if (/^uint\d*$/.test(type)) { const n = BigInt(v); if (n < 0n) throw new Error('negative uint'); return pad(n.toString(16)); }
  throw new Error(`unsupported ABI type ${type}`);
}

/** Calldata for `sig` ('join(uint96,uint256,string)') with args. Dynamic types: string and bytes only. */
export function encodeCall(sig, args = []) {
  const types = sig.slice(sig.indexOf('(') + 1, -1).split(',').filter(Boolean);
  if (types.length !== args.length) throw new Error(`${sig}: want ${types.length} args`);
  const heads = [], tails = [];
  let tailLen = types.length * 32;
  types.forEach((t, i) => {
    if (t === 'string' || t === 'bytes') {
      const bytes = t === 'string' ? utf8Hex(String(args[i])) : strip(args[i]);
      const body = pad((bytes.length / 2).toString(16)) + bytes.padEnd(Math.ceil(bytes.length / 64) * 64, '0');
      heads.push(pad(tailLen.toString(16)));
      tails.push(body);
      tailLen += body.length / 2;
    } else heads.push(word(t, args[i]));
  });
  return selector(sig) + heads.join('') + tails.join('');
}

/** Word i of return data as a BigInt. */
export const uintAt = (hex, i) => BigInt('0x' + (strip(hex).slice(i * 64, i * 64 + 64) || '0'));
/** Word i of return data as a lower-case address. */
export const addressAt = (hex, i) => '0x' + strip(hex).slice(i * 64 + 24, i * 64 + 64).toLowerCase();
/** The number of 32-byte words in return data. */
export const wordCount = (hex) => Math.floor(strip(hex).length / 64);
/** A dynamic array of static words at the offset held in word i: its items as BigInt. */
export function arrayAt(hex, i) {
  const h = strip(hex), off = Number(uintAt(hex, i)) / 32, n = Number(uintAt(hex, off));
  return Array.from({ length: n }, (_, k) => BigInt('0x' + h.slice((off + 1 + k) * 64, (off + 2 + k) * 64)));
}
/** A dynamic string at the offset held in word i. */
export function stringAt(hex, i) {
  const h = strip(hex), off = Number(uintAt(hex, i)) * 2, len = Number(BigInt('0x' + h.slice(off, off + 64))) * 2;
  const bytes = h.slice(off + 64, off + 64 + len).match(/../g) ?? [];
  return new TextDecoder().decode(Uint8Array.from(bytes, (b) => parseInt(b, 16)));
}

// ---------------------------------------------------------------- errors

const ERRORS = ['NothingToClaim()', 'Frozen()', 'NotFinal()', 'WrongPhase()', 'NotNetMarket()', 'NotJoined()', 'AlreadyJoined()',
  'StakeTooLow()', 'IsOperator()', 'NotPaid()', 'Expired()', 'BadSignature()', 'CoolingOff()', 'StakeLocked()', 'Unbonding()'];
const ERROR_NAMES = new Map(ERRORS.map((e) => [selector(e), e.slice(0, -2)]));
/** The custom error name of revert data, or null. */
export const errorName = (data) => (typeof data === 'string' && data.length >= 10 ? ERROR_NAMES.get(data.slice(0, 10).toLowerCase()) ?? null : null);

// ---------------------------------------------------------------- JSON-RPC

/** The public Robinhood Chain testnet RPC. Read calls only. */
export const DEFAULT_RPC = 'https://rpc.testnet.chain.robinhood.com';
const MAX_BATCH = 50;

/**
 * eth_call batch: calls = [{ to, data }] → [{ ok: true, data } | { ok: false, error, revert }], in order.
 * Throws when the RPC fails as a whole. A reverted call is a result, not a throw.
 */
export async function callBatch(doFetch, rpc, calls) {
  const out = [];
  for (let i = 0; i < calls.length; i += MAX_BATCH) {
    const part = calls.slice(i, i + MAX_BATCH);
    const body = part.map((c, id) => (c.method
      ? { jsonrpc: '2.0', id, method: c.method, params: c.params ?? [] }
      : { jsonrpc: '2.0', id, method: 'eth_call', params: [{ to: c.to, data: c.data, ...(c.from ? { from: c.from } : {}) }, 'latest'] }));
    const r = await doFetch(rpc, { method: 'POST', headers: { 'content-type': 'application/json', 'user-agent': 'seer-mcp' }, body: JSON.stringify(body), signal: AbortSignal.timeout(20_000) });
    if (!r.ok) throw new Error(`chain RPC: HTTP ${r.status}`);
    const j = await r.json().catch(() => null);
    if (!Array.isArray(j)) throw new Error('chain RPC: not a batch answer');
    const byId = new Map(j.map((a) => [a.id, a]));
    for (let k = 0; k < part.length; k++) {
      const a = byId.get(k);
      if (a && typeof a.result === 'string') out.push({ ok: true, data: a.result });
      else {
        const revert = typeof a?.error?.data === 'string' ? a.error.data : typeof a?.error?.data?.data === 'string' ? a.error.data.data : null;
        out.push({ ok: false, error: String(a?.error?.message ?? 'no answer'), revert, name: errorName(revert) });
      }
    }
  }
  return out;
}
