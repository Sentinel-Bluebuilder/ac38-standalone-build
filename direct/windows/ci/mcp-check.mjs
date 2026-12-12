// --- mcp-check.mjs: drive the real mcp/server.js over stdio on Windows: previews and refusals only, nothing is paid ---
//   node direct/windows/ci/mcp-check.mjs <evidence dir>     (administrator, after direct\install.ps1; from the repo root)
// Last stdout line: {"ok":...,"step":"mcp-check","pass":n,"fail":n}. Exit 0 only when every check passed.
import { spawn } from 'node:child_process';
import { appendFileSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { join } from 'node:path';

const LOG = join(process.argv[2] ?? '.', 'mcp-check.log');
writeFileSync(LOG, `node ${process.version} on ${process.platform}\n`);
const log = (l) => { process.stderr.write(`${l}\n`); appendFileSync(LOG, `${l}\n`); };
let pass = 0;
let fail = 0;
const check = (name, ok, detail) => { if (ok) pass += 1; else fail += 1; log(`${name} | ${detail} | ${ok ? 'PASS' : 'FAIL'}`); };

// One server with extra environment; sends the calls one after another and returns the answers in order.
const session = (extra, calls) => new Promise((done, reject) => {
  const env = { ...process.env, ...extra };
  const child = spawn(process.execPath, ['mcp/server.js'], { env, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
  const answers = [];
  child.stderr.setEncoding('utf8').on('data', (c) => log(`  server: ${c.trim()}`));
  const timer = setTimeout(() => { child.kill(); reject(new Error(`no answer in 10 min (${answers.length} of ${calls.length})`)); }, 600_000);
  createInterface({ input: child.stdout }).on('line', (l) => { log(`  < ${l.slice(0, 1500)}`); answers.push(JSON.parse(l)); });
  child.on('error', reject);
  child.on('close', () => { clearTimeout(timer); done(answers); });
  calls.forEach(([method, params], i) => child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id: i + 1, method, params })}\n`));
  child.stdin.end();   // the server finishes what is pending, then ends
});
const tool = (name, args = {}) => ['tools/call', { name, arguments: args }];
const sc = (a) => a?.result?.structuredContent ?? {};

try {
  const [init, up, nodes] = await session({ MAX_PRICE: '', ESCROW: '' }, [['initialize', {}], tool('vpn_up'), tool('vpn_nodes', { protocol: 'wireguard', sort: 'price' })]);
  check('initialize', /direct\\connect\.ps1` maps to vpn_up/.test(init?.result?.instructions ?? ''), 'the instructions name the .ps1 scripts');
  check('vpn_up-preview', sc(up).exitCode === 2 && sc(up).preview === true && sc(up).backend === 'direct' && sc(up).isError === false, `exit ${sc(up).exitCode}, preview ${sc(up).preview}, code ${sc(up).code}`);
  const deposit = (a) => (sc(a).result?.payees ?? []).find((p) => p.role === 'deposit')?.baseUnits;
  check('vpn_up-deposit', deposit(up) > 0, `deposit ${deposit(up)}`);
  check('vpn_nodes', sc(nodes).exitCode === 0 && sc(nodes).result?.count > 0 && /direct\\connect\.ps1$/.test(sc(nodes).result?.next ?? ''), `count ${sc(nodes).result?.count}`);

  const [esc] = await session({ MAX_PRICE: '', ESCROW: '5000000' }, [tool('vpn_up')]);
  check('operator-escrow', sc(esc).exitCode === 2 && deposit(esc) === 5000000, `exit ${sc(esc).exitCode}, deposit ${deposit(esc)} (want 5000000)`);

  // 0.000001 tDVPN per GB: below every node, so a limit that reaches connect.ps1 must give price-cap
  const [over, cap] = await session({ MAX_PRICE: '0.000001', ESCROW: '' }, [tool('vpn_up', { max_price: '70' }), tool('vpn_up')]);
  check('operator-price-above', sc(over).exitCode === null && sc(over).isError !== false && over.result.isError === true && /operator's limit/.test(sc(over).error ?? ''), `${sc(over).error}`);
  check('operator-price-kept', sc(cap).code === 'price-cap' && sc(cap).exitCode === 4, `code ${sc(cap).code}, exit ${sc(cap).exitCode}`);
} catch (err) {
  check('mcp-check', false, `stopped: ${err.stack ?? err}`);
}
process.stdout.write(`${JSON.stringify({ ok: fail === 0, step: 'mcp-check', pass, fail })}\n`);
process.exitCode = fail === 0 ? 0 : 1;
