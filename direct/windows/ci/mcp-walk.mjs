// --- mcp-walk.mjs: one PAID session through the real mcp/server.js on Windows: vpn_up, vpn_agent_status, vpn_down ---
//   node direct/windows/ci/mcp-walk.mjs <evidence dir> [protocol]     (administrator; from the repo root; a funded key)
// ESCROW must be set: it is the operator's deposit size, so the deposit is never the default 1 GB.
// vpn_down runs after every vpn_up, except one that says nothing was paid (money none).
// Last stdout line: {"ok":...,"step":"mcp-walk",...}. Exit 0 only when every check passed, 3 when ESCROW is missing.
import { spawn } from 'node:child_process';
import { appendFileSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { join } from 'node:path';

const LOG = join(process.argv[2] ?? '.', 'mcp-walk.log');
const protocol = process.argv[3] ?? 'wireguard';
writeFileSync(LOG, `node ${process.version} on ${process.platform}, ${protocol}\n`);
const log = (l) => { process.stderr.write(`${l}\n`); appendFileSync(LOG, `${l}\n`); };
let pass = 0;
let fail = 0;
const check = (name, ok, detail) => { if (ok) pass += 1; else fail += 1; log(`${name} | ${detail} | ${ok ? 'PASS' : 'FAIL'}`); };
const finish = (more, code) => { process.stdout.write(`${JSON.stringify({ ok: code === 0, step: 'mcp-walk', pass, fail, ...more })}\n`); process.exitCode = code; };

if (!/^[1-9]\d*$/.test(process.env.ESCROW ?? '')) {
  log('ESCROW must be set to the deposit in base units; nothing was run');
  finish({ code: 'usage', money: 'none' }, 3);
} else {
  const child = spawn(process.execPath, ['mcp/server.js'], { env: process.env, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
  const waiting = new Map();
  let id = 0;
  child.stderr.setEncoding('utf8').on('data', (c) => log(`  server: ${c.trim()}`));
  child.on('error', (err) => log(`  server: ${err.message}`));
  child.on('close', (code) => { log(`  server ended, exit ${code}`); for (const done of waiting.values()) done(null); waiting.clear(); });
  createInterface({ input: child.stdout }).on('line', (l) => {
    log(`  < ${l.slice(0, 3000)}`);
    const a = JSON.parse(l);
    waiting.get(a.id)?.(a);
    waiting.delete(a.id);
  });
  // the server has its own limit per tool (5 min at most); 7 min here means the server itself hangs
  const call = (name, args = {}) => new Promise((done) => {
    id += 1;
    const me = id;
    const timer = setTimeout(() => { if (waiting.delete(me)) { log(`  ${name}: no answer in 7 min`); done(null); } }, 420_000);
    waiting.set(me, (a) => { clearTimeout(timer); done(a?.result?.structuredContent ?? null); });
    const started = new Date().toISOString();
    log(`  > ${started} ${name} ${JSON.stringify(args)}`);
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: me, method: 'tools/call', params: { name, arguments: args } })}\n`);
  });

  const up = await call('vpn_up', { protocol, yes: true });
  const r = up?.result ?? {};
  check('vpn_up', up?.exitCode === 0 && r.ok === true && r.step === 'connect', `exit ${up?.exitCode}, code ${up?.code}, money ${up?.money}`);
  check('exit-ip', Boolean(r.exitIp && r.beforeIp && r.exitIp !== r.beforeIp), `before ${r.beforeIp}, exit ${r.exitIp}`);
  if (up?.exitCode === 0) {
    const st = await call('vpn_agent_status');
    check('vpn_agent_status', st?.exitCode === 0 && st.result?.connected === true && st.result?.session === r.session, `exit ${st?.exitCode}, connected ${st?.result?.connected}`);
  }
  let down = null;
  if (up?.exitCode === 0 || up?.money !== 'none') {
    await new Promise((done) => setTimeout(done, 7000));   // at least 7 s between transactions
    down = await call('vpn_down', { yes: true });
    check('vpn_down', down?.exitCode === 0 && down.result?.step === 'refund', `exit ${down?.exitCode}, step ${down?.result?.step}, code ${down?.code}`);
    const after = await call('vpn_status');
    check('status-after', after?.exitCode === 0 && after.result?.connected === false, `exit ${after?.exitCode}, connected ${after?.result?.connected}`);
  } else log('vpn_up says nothing was paid: no vpn_down');
  child.stdin.end();
  finish({ beforeIp: r.beforeIp ?? null, exitIp: r.exitIp ?? null, node: r.node ?? null, channel: r.channel ?? null, code: up?.code ?? down?.code ?? '', money: fail === 0 ? '' : (down?.money ?? up?.money ?? 'unclear') }, fail === 0 ? 0 : 1);
}
