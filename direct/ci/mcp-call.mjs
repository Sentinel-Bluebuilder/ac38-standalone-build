#!/usr/bin/env node
// ─── direct/ci/mcp-call.mjs: one MCP tool call against mcp/server.js over stdio (the live proof's MCP cell) ───
//
//   node direct/ci/mcp-call.mjs <tool> '<json arguments>'
//
// Starts the server the way an MCP client does (newline JSON-RPC on stdio), sends initialize, then
// notifications/initialized, then one tools/call. It prints the call's structuredContent as one JSON line
// on stdout. Exit codes: 0 = the tool answered without isError (a preview counts as 0), 1 = isError, 2 = no
// answer (a protocol error, or no reply within the time limit). The server's stderr passes through.
import { spawn } from 'node:child_process';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const LIMIT_MS = 420_000;   // above the server's own per-tool limits (vpn_up 300 s, vpn_down 2 x 180 s)

const [tool, rawArgs = '{}'] = process.argv.slice(2);
if (!tool) {
  console.error('usage: node direct/ci/mcp-call.mjs <tool> \'<json arguments>\'');
  process.exit(2);
}
let args;
try {
  args = JSON.parse(rawArgs);
} catch (e) {
  console.error(`arguments are not JSON: ${e.message}`);
  process.exit(2);
}

const child = spawn(process.execPath, [join(ROOT, 'mcp', 'server.js')], { cwd: ROOT, stdio: ['pipe', 'pipe', 'inherit'] });
const send = (msg) => child.stdin.write(`${JSON.stringify(msg)}\n`);
const finish = (code, line) => {
  if (line) process.stdout.write(`${line}\n`);
  clearTimeout(timer);
  child.stdin.end();
  child.kill();
  process.exitCode = code;
};
const timer = setTimeout(() => {
  console.error(`no answer to ${tool} within ${LIMIT_MS / 1000} s`);
  finish(2, '');
}, LIMIT_MS);

child.on('error', (e) => {
  console.error(`could not start mcp/server.js: ${e.message}`);
  finish(2, '');
});

let buf = '';
child.stdout.on('data', (chunk) => {
  buf += chunk;
  let nl;
  while ((nl = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    let msg;
    try {
      msg = JSON.parse(line);
    } catch (e) {
      console.error(`server printed a line that is not JSON (${e.message}): ${line.slice(0, 200)}`);
      continue;
    }
    if (msg.id === 1) {
      if (msg.error) {
        console.error(`initialize failed: ${JSON.stringify(msg.error)}`);
        finish(2, '');
        return;
      }
      send({ jsonrpc: '2.0', method: 'notifications/initialized' });
      send({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: tool, arguments: args } });
    } else if (msg.id === 2) {
      if (msg.error) {
        console.error(`tools/call failed: ${JSON.stringify(msg.error)}`);
        finish(2, JSON.stringify({ rpcError: msg.error }));
        return;
      }
      const r = msg.result ?? {};
      finish(r.isError ? 1 : 0, JSON.stringify(r.structuredContent ?? r));
    }
  }
});

send({
  jsonrpc: '2.0',
  id: 1,
  method: 'initialize',
  params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'linux-walk', version: '1' } },
});
