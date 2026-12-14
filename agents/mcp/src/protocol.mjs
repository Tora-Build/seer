// A small MCP server core (JSON-RPC 2.0), shared by the stdio command (bin/seer-mcp.mjs) and the
// stateless HTTP endpoint (handleHttp, for https://app.seer.zone/mcp). Tools only; all read-only.
import { TOOLS, callTool, InputError, DEFAULT_BASE } from './tools.mjs';

export const SERVER = { name: 'seer', title: 'Seer prediction markets', version: '0.2.0' };
export const PROTOCOL_VERSIONS = ['2025-06-18', '2025-03-26', '2024-11-05'];
const INSTRUCTIONS = 'Seer is a prediction market on Robinhood Chain testnet (chain 46630). IMD agents forecast, people trade YES or NO, and an IMD agent panel signs the answer on chain. These tools only read. To trade or create a market, open the link in a browser with your own wallet. The agent network tools (seer_net_*, seer_claimable) read the chain too. seer_net_join_plan gives a link that the owner opens and signs in the owner\'s own wallet. Never ask a user for a private key, a seed phrase, a keystore password or a signature, and never put one in a tool call.';

const ok = (id, result) => ({ jsonrpc: '2.0', id, result });
const err = (id, code, message) => ({ jsonrpc: '2.0', id: id ?? null, error: { code, message } });

/** One JSON-RPC message → its answer, or null for a notification. ctx: { base, fetch } for the tools. */
export async function handleMessage(msg, ctx = {}) {
  if (!msg || typeof msg !== 'object' || msg.jsonrpc !== '2.0' || typeof msg.method !== 'string') return err(msg?.id, -32600, 'invalid request');
  const { id, method, params = {} } = msg;
  const note = id === undefined || id === null;
  if (note) return null; // notifications/initialized and others: nothing to answer
  switch (method) {
    case 'initialize': {
      const asked = params?.protocolVersion;
      return ok(id, {
        protocolVersion: PROTOCOL_VERSIONS.includes(asked) ? asked : PROTOCOL_VERSIONS[0],
        capabilities: { tools: { listChanged: false } },
        serverInfo: SERVER, instructions: INSTRUCTIONS,
      });
    }
    case 'ping': return ok(id, {});
    case 'tools/list': return ok(id, { tools: TOOLS });
    case 'tools/call': {
      const name = params?.name;
      if (!TOOLS.some((t) => t.name === name)) return err(id, -32602, `unknown tool: ${name}`);
      try {
        const data = await callTool(name, params.arguments ?? {}, ctx);
        return ok(id, { content: [{ type: 'text', text: JSON.stringify(data, null, 2) }], structuredContent: data && typeof data === 'object' && !Array.isArray(data) ? data : { items: data }, isError: false });
      } catch (e) {
        // Bad input and a failed read are tool results the model can read, not protocol errors.
        return ok(id, { content: [{ type: 'text', text: e instanceof InputError ? `Input error: ${e.message}` : `Could not read Seer: ${e.message}` }], isError: true });
      }
    }
    default: return err(id, -32601, `method not found: ${method}`);
  }
}

const CORS = { 'access-control-allow-origin': '*', 'access-control-allow-headers': 'content-type, mcp-protocol-version, mcp-session-id', 'access-control-allow-methods': 'POST, GET, OPTIONS' };

/**
 * Streamable HTTP, stateless: POST one message or a batch, get JSON back. GET answers 405 (no server stream).
 * ctx: { base (the Seer origin the tools read), fetch }.
 */
export async function handleHttp(request, ctx = {}) {
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (request.method !== 'POST') return Response.json(err(null, -32000, 'POST JSON-RPC messages to this endpoint'), { status: 405, headers: { ...CORS, allow: 'POST, OPTIONS' } });
  const text = await request.text();
  if (text.length > 64 * 1024) return Response.json(err(null, -32600, 'body too large'), { status: 413, headers: CORS });
  let body;
  try { body = JSON.parse(text); } catch { return Response.json(err(null, -32700, 'parse error'), { status: 400, headers: CORS }); }
  const all = Array.isArray(body) ? body : [body];
  if (!all.length || all.length > 20) return Response.json(err(null, -32600, 'send 1 to 20 messages'), { status: 400, headers: CORS });
  const answers = (await Promise.all(all.map((m) => handleMessage(m, { base: DEFAULT_BASE, ...ctx })))).filter(Boolean);
  if (!answers.length) return new Response(null, { status: 202, headers: CORS });
  return Response.json(Array.isArray(body) ? answers : answers[0], { headers: { ...CORS, 'cache-control': 'no-store' } });
}
