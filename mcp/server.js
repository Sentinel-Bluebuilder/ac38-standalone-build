#!/usr/bin/env node
// ─── MCP server over the installed devnet-dvpn CLI ──────────────────────────
// Speaks the Model Context Protocol on stdio (newline-delimited JSON-RPC 2.0).
// No SDK, no build step, no dependency. Each tool runs ONE installed
// `devnet-dvpn <command> --json` (reference: devnet-dvpn docs/CLI.md) and
// returns the CLI's JSON line and exit code untouched.
//
//   node mcp/server.js          # in an MCP config: {"command":"node","args":["<repo>/mcp/server.js"]}
//
// Two backends, picked per call:
//   cli     devnet-dvpn is installed (on PATH, DEVNET_DVPN_BIN, or the app's usual folders): today's behaviour
//   direct  no devnet-dvpn, and this repository's standalone scripts are here (direct/*.sh on Linux and macOS,
//           direct\*.ps1 on Windows, run by Windows PowerShell): each tool runs one script (vpn_down: disconnect
//           then refund) from the repository root and returns the script's last JSON line and exit code untouched
//           (direct/schema/, docs/DIRECT.md). On Windows this server must run as administrator, like the scripts.
//           Inputs travel as the scripts' own env vars (PROTOCOL, NODE, UNITS, MAX_PRICE), never as argv.
//           MAX_PRICE, UNITS and ESCROW set in this server's own environment are the operator's limits: max_price and
//           units may ask for less, never for more, and ESCROW is the size of each deposit. No tool can raise them.
//   AGENTIC_PRIVACY_BACKEND=cli|direct forces one.
//
// Environment (passed through to the CLI / scripts unchanged): DVPN_KEYFILE, DVPN_DATA_DIR, INSTANCE, RPC_URL, …
//   DEVNET_DVPN_BIN   path to the CLI if it is not on PATH
//                     (Windows: …\Devnet dVPN\bin\devnet-dvpn.cmd; Linux: /usr/bin/devnet-dvpn;
//                     macOS: /usr/local/bin/devnet-dvpn after `daemon install`, else
//                     /Applications/Devnet dVPN.app/Contents/Resources/bin/devnet-dvpn, which is
//                     also searched by itself when PATH has no devnet-dvpn)
//
// stdout carries protocol messages only; diagnostics go to stderr.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, dirname, join, resolve, win32 } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const SUPPORTED_VERSIONS = ['2025-06-18', '2025-03-26', '2024-11-05'];
const SERVER_NAME = 'agentic-privacy';
const SERVER_VERSION = '0.1.0';
const CLI_TIMEOUT_MS = { default: 60_000, vpn_connect: 300_000, vpn_up: 300_000, vpn_settle: 180_000, vpn_down: 180_000, vpn_nodes: 120_000 };
const MAX_OUTPUT_BYTES = 4_000_000;

// Same list as devnet-dvpn src/shared/protocols.ts.
export const PROTOCOLS = ['wireguard', 'amneziawg', 'openvpn', 'v2ray', 'xray', 'hysteria2'];
const BASE58_ADDRESS = /^[1-9A-HJ-NP-Za-km-z]{32,44}$/;
const TDVPN_AMOUNT = /^\d+(\.\d{1,6})?$/;

// Released CLIs before `agent` existed (v0.3.0-rc2 and older) answer `agent …` with
// "unknown command: agent" on stderr and exit 3 (devnet-dvpn src/cli/index.ts:69).
const NO_AGENT_FIX = 'This installed devnet-dvpn has no `agent` command (it was released before `agent up/down/status`). '
  + 'Use vpn_nodes to pick a node, then vpn_connect {node}; disconnect with vpn_disconnect and refund with vpn_settle. '
  + 'Or install a newer release that has `agent`.';
const YES = { type: 'boolean', description: 'true = do it (spends / signs). Omitted or false = only show what would happen (exit code 2, nothing spent).' };

// ─── Tools ───────────────────────────────────────────────────────────────────
// `args(input)` builds the CLI argv; every value is checked first, so nothing
// an agent sends can become a flag or reach a shell (none is used anyway).

const address = (what) => ({ type: 'string', pattern: BASE58_ADDRESS.source, description: what });

export const TOOLS = [
  {
    name: 'vpn_status',
    description: 'Wallet, device, service and session at a glance, for a person reading it. Agents: prefer vpn_agent_status, which adds `next`. Runs: devnet-dvpn status --json',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    args: () => ['status'],
  },
  {
    name: 'vpn_wallet',
    description: 'Address and balances (SOL, tDVPN, the amount held in deposits, the approved spending limit). Read-only. Not for: deciding the next step (use vpn_agent_status, which adds next). Runs: devnet-dvpn wallet show --json',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    args: () => ['wallet', 'show'],
  },
  {
    name: 'vpn_nodes',
    description: 'Online nodes, checked live, with protocol, country and prices (about 7 s). Read-only. Use it to pick a node for vpn_connect or vpn_up {node}. Not for: connecting (vpn_up picks the best node itself). Runs: devnet-dvpn nodes list --online --json',
    inputSchema: {
      type: 'object',
      properties: {
        country: { type: 'string', pattern: '^[A-Za-z]{2}$', description: 'two-letter country code, e.g. DE' },
        protocol: { type: 'string', enum: PROTOCOLS },
        sort: { type: 'string', enum: ['price'], description: 'cheapest first' },
      },
      additionalProperties: false,
    },
    args: (i) => [
      'nodes', 'list', '--online',
      ...(i.country ? ['--country', i.country.toUpperCase()] : []),
      ...(i.protocol ? ['--protocol', i.protocol] : []),
      ...(i.sort ? ['--sort', i.sort] : []),
    ],
  },
  {
    name: 'vpn_connect',
    description: 'Pay a deposit (or use a plan) and connect to one exact node. Not for: agents that want the best node picked for them (use vpn_up). Spends tDVPN, so it runs only with yes:true; '
      + 'without it, a preview (exit 2): what, and the deposit it would pay. '
      + 'Runs: devnet-dvpn connect <node> [--basis per_gb|per_hour] [--units N] [--plan <subscription>] [--yes] --json',
    inputSchema: {
      type: 'object',
      properties: {
        node: address('node address from vpn_nodes'),
        basis: { type: 'string', enum: ['per_gb', 'per_hour'], description: 'pay per GB (default) or per hour' },
        units: { type: 'integer', minimum: 1, maximum: 1000, description: 'GB (per_gb) or hours (per_hour) the deposit covers' },
        plan: address('subscription address: connect on a plan instead of a deposit'),
        yes: YES,
      },
      required: ['node'],
      additionalProperties: false,
    },
    args: (i) => [
      'connect', i.node,
      ...(i.basis ? ['--basis', i.basis] : []),
      ...(i.units !== undefined ? ['--units', String(i.units)] : []),
      ...(i.plan ? ['--plan', i.plan] : []),
      ...(i.yes === true ? ['--yes'] : []),
    ],
  },
  {
    name: 'vpn_disconnect',
    description: 'Stop the session at once, with no deposit close; the deposit settles later (then call vpn_settle). Needs no wallet. Not for: getting money back (vpn_down does disconnect + refunds in one call). Runs: devnet-dvpn disconnect --json',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    args: () => ['disconnect'],
  },
  {
    name: 'vpn_settle',
    description: 'Start / finish closing finished deposits so unused tDVPN comes back. Signs transactions, so it runs only '
      + 'with yes:true; without it, a preview (exit 2): what, pending (the deposits it would settle). '
      + 'Runs: devnet-dvpn settle run [--channel C] [--yes] --json',
    inputSchema: {
      type: 'object',
      properties: { channel: address('one deposit (channel) address; default: all finished ones'), yes: YES },
      additionalProperties: false,
    },
    args: (i) => ['settle', 'run', ...(i.channel ? ['--channel', i.channel] : []), ...(i.yes === true ? ['--yes'] : [])],
  },
  // ─── agent up / down / status (devnet-dvpn releases after v0.3.0-rc2) ───
  {
    name: 'vpn_up',
    agent: true,
    description: 'Connect in one call: picks the best online node that matches, pays a deposit (or uses a plan) and connects. '
      + 'Result: session, node, protocol, country, exitIp, directIp, socks (socks5h://host:port or null), channel, '
      + 'deposit ({basis, units, tdvpn, baseUnits}; null when reused), next. Already connected to a match: reused:true, pays nothing. '
      + 'Without yes:true it pays nothing and answers a preview: what, node, deposit, switchFrom. '
      + 'Failure: {ok:false, error, code, action}; do what `action` says. Not for: reading state (use vpn_agent_status) or a second session (one at a time). '
      + 'Runs: devnet-dvpn agent up [--protocol P] [--country CC] [--node N] [--basis per_gb|per_hour] [--units N] [--plan S] [--max-price N] [--yes] --json',
    inputSchema: {
      type: 'object',
      properties: {
        protocol: { type: 'string', enum: ['any', ...PROTOCOLS], description: 'default any' },
        country: { type: 'string', pattern: '^[A-Za-z]{2}$', description: 'two-letter country code, e.g. DE' },
        node: address('exact node address (otherwise the best match is picked)'),
        basis: { type: 'string', enum: ['per_gb', 'per_hour'], description: 'pay per GB or per hour; default: the saved setting (not always per_gb)' },
        units: { type: 'integer', minimum: 1, maximum: 1000, description: 'GB (per_gb) or hours (per_hour) the deposit covers; default from settings' },
        plan: address('subscription address you hold: connect on the plan (no deposit, its live nodes only)'),
        max_price: { type: 'string', pattern: TDVPN_AMOUNT.source, description: 'highest price per unit of `basis` in tDVPN, e.g. "0.5"; needs `basis` too' },
        raise_limit: { type: 'boolean', description: 'devnet-dvpn 0.3.0-rc.6+: allow raising this computer\'s spending limit when the deposit is above it. Without it such a call fails with code "spending-limit" and pays nothing. Set it only after reading that failure.' },
        yes: YES,
      },
      additionalProperties: false,
    },
    // --max-price is per unit of --basis, and the basis defaults to the saved setting: never send one without the other.
    check: (i) => (i.max_price && !i.basis ? 'max_price is per unit of basis, which otherwise defaults to the saved setting: pass basis ("per_gb" or "per_hour") too' : null),
    args: (i) => [
      'agent', 'up',
      ...(i.protocol ? ['--protocol', i.protocol] : []),
      ...(i.country ? ['--country', i.country.toUpperCase()] : []),
      ...(i.node ? ['--node', i.node] : []),
      ...(i.basis ? ['--basis', i.basis] : []),
      ...(i.units !== undefined ? ['--units', String(i.units)] : []),
      ...(i.plan ? ['--plan', i.plan] : []),
      ...(i.max_price ? ['--max-price', i.max_price] : []),
      ...(i.raise_limit === true ? ['--raise-limit'] : []),
      ...(i.yes === true ? ['--yes'] : []),
    ],
  },
  {
    name: 'vpn_down',
    agent: true,
    description: 'Disconnect, close per-hour deposits at once (they bill until closed) and start the 2-hour close of per-GB ones. '
      + 'Result: disconnected, spent, refundable, readyAt (unix s), signatures, pending, next (run `settle run --yes` after readyAt, '
      + 'then `settle withdraw --yes`). Signs transactions, so it runs only with yes:true; without it, a preview: what, session, perHour, perGb. '
      + 'Runs: devnet-dvpn agent down [--yes] --json',
    inputSchema: { type: 'object', properties: { yes: YES }, additionalProperties: false },
    args: (i) => ['agent', 'down', ...(i.yes === true ? ['--yes'] : [])],
  },
  {
    name: 'vpn_agent_status',
    agent: true,
    description: 'Read-only: wallet, device, service and session in one answer, with `next`, the exact next step (what to fund, or vpn_up). '
      + 'Result: address, sol, tdvpn, held (decimal strings or null; rc.6 adds solLamports, tdvpnBase, heldBase), device, service, connected; when connected also '
      + 'session, node, protocol, spent, exitIp, socks. Runs: devnet-dvpn agent status --json',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
    args: () => ['agent', 'status'],
  },
];

// ─── Input checks (the schema, enforced: clients do not all validate) ────────

class InputError extends Error {}

export const checkInput = (tool, input, backend = 'cli') => {
  if (input === undefined || input === null) input = {};
  if (typeof input !== 'object' || Array.isArray(input)) throw new InputError('arguments must be an object');
  const { properties, required = [] } = tool.inputSchema;
  for (const k of Object.keys(input)) {
    if (!properties[k]) throw new InputError(`${tool.name} has no argument "${k}" (allowed: ${Object.keys(properties).join(', ') || 'none'})`);
  }
  for (const k of required) {
    if (input[k] === undefined || input[k] === null || input[k] === '') throw new InputError(`${k} is required`);
  }
  for (const [k, v] of Object.entries(input)) {
    if (v === undefined || v === null) continue;
    const p = properties[k];
    if (p.type === 'integer') {
      const n = typeof v === 'string' && /^\d+$/.test(v) ? Number(v) : v;
      if (!Number.isInteger(n) || n < p.minimum || n > p.maximum) throw new InputError(`${k} must be a whole number from ${p.minimum} to ${p.maximum}`);
      input[k] = n;
      continue;
    }
    if (p.type === 'boolean') {
      if (typeof v !== 'boolean') throw new InputError(`${k} must be true or false`);
      continue;
    }
    if (typeof v !== 'string') throw new InputError(`${k} must be a string`);
    if (p.enum && !p.enum.includes(v)) throw new InputError(`${k} must be one of: ${p.enum.join(', ')}`);
    if (p.pattern && !new RegExp(p.pattern).test(v)) throw new InputError(`${k} is not valid: "${v.slice(0, 60)}"`);
  }
  const problem = backend === 'direct' ? directProblem(tool.name, input) : tool.check?.(input);
  if (problem) throw new InputError(problem);
  return input;
};

// ─── Finding the installed CLI ───────────────────────────────────────────────

// The PATH of the env we were given (not always process.env). A plain object copy of the
// Windows environment keeps the key's real spelling, usually `Path`.
const pathOf = (env) => env.PATH ?? env.Path ?? Object.entries(env).find(([k]) => k.toUpperCase() === 'PATH')?.[1] ?? '';

const onPath = (names, env, exists = existsSync) => {
  for (const dir of pathOf(env).split(delimiter)) {
    if (!dir) continue;
    for (const n of names) {
      const p = join(dir.replace(/^"|"$/g, ''), n);
      if (exists(p)) return p;
    }
  }
  return null;
};

// macOS: before `daemon install` there is no /usr/local/bin/devnet-dvpn, and a client started as a
// GUI app gets launchd's short PATH (/usr/bin:/bin:/usr/sbin:/sbin). So look in the usual places.
const MAC_BUNDLE_CLI = 'Applications/Devnet dVPN.app/Contents/Resources/bin/devnet-dvpn';
const macFallback = (env, exists) => [
  '/usr/local/bin/devnet-dvpn',
  `/${MAC_BUNDLE_CLI}`,
  `${(env.HOME || homedir()).replace(/\/$/, '')}/${MAC_BUNDLE_CLI}`,
].find((p) => exists(p)) ?? null;

// Windows: a client started before the install still has the old PATH. Try the installer's
// default per-machine folder (`C:\Program Files\Devnet dVPN`, also on ARM64).
const winFallback = (env, exists) => {
  const p = win32.join(env.ProgramW6432 || env.ProgramFiles || 'C:\\Program Files', 'Devnet dVPN', 'bin', 'devnet-dvpn.cmd');
  return exists(p) ? p : null;
};

/**
 * The command to spawn, without a shell. On Windows the installer ships a .cmd shim
 * (`set ELECTRON_RUN_AS_NODE=1` + `"..\Devnet dVPN.exe" "..\resources\app.asar\out\cli\devnet-dvpn.cjs" %*`);
 * we run those two pieces directly so no argument ever passes through cmd.exe.
 */
export const resolveCli = (env = process.env, platform = process.platform, exists = existsSync) => {
  const given = env.DEVNET_DVPN_BIN;
  const found = given || onPath(platform === 'win32' ? ['devnet-dvpn.cmd', 'devnet-dvpn.exe'] : ['devnet-dvpn'], env, exists)
    || (platform === 'darwin' ? macFallback(env, exists) : platform === 'win32' ? winFallback(env, exists) : null);
  if (!found) return null;
  if (platform === 'win32' && /\.cmd$/i.test(found)) {
    // A Windows path (backslashes) keeps Windows path rules even when the tests run on Linux.
    const pp = found.includes('\\') ? win32 : { dirname, join, resolve };
    const root = pp.resolve(pp.dirname(found), '..');
    const exe = pp.join(root, 'Devnet dVPN.exe');
    const cjs = pp.join(root, 'resources', 'app.asar', 'out', 'cli', 'devnet-dvpn.cjs');
    if (!exists(exe)) return { error: `found ${found} but not ${exe}` };
    return { file: exe, pre: [cjs], env: { ELECTRON_RUN_AS_NODE: '1' }, shown: found };
  }
  if (platform === 'win32' && /\.(bat|ps1)$/i.test(found)) return { error: `${found}: point DEVNET_DVPN_BIN at devnet-dvpn.cmd or an .exe` };
  // A built CLI bundle (`out/cli/devnet-dvpn.cjs`) runs on this Node, as `npm run cli` does.
  if (/\.(c?js|mjs)$/i.test(found)) {
    if (!exists(found)) return { error: `DEVNET_DVPN_BIN=${found} does not exist` };
    return { file: process.execPath, pre: [found], env: {}, shown: found };
  }
  return { file: found, pre: [], env: {}, shown: found };
};

const INSTALL_FIX = 'Install Devnet dVPN v0.3.0-rc4 or newer for this OS (the agent tools need it; rc2 has only the six CLI tools) — Windows (puts devnet-dvpn on PATH for new shells): https://github.com/Sentinel-Bluebuilder/sentinel-solana-dvpn-windows/releases, '
  + 'Linux (/usr/bin/devnet-dvpn): https://github.com/Sentinel-Bluebuilder/sentinel-solana-dvpn-linux/releases, '
  + 'macOS (copy the app from the .dmg to /Applications; this server then finds "/Applications/Devnet dVPN.app/Contents/Resources/bin/devnet-dvpn"; '
  + '/usr/local/bin/devnet-dvpn appears only after `daemon install --yes`): https://github.com/Sentinel-Bluebuilder/sentinel-solana-dvpn-macos/releases — '
  + 'or set DEVNET_DVPN_BIN to its path, then restart this MCP server. '
  + 'Without the app (Linux / macOS): the standalone scripts of this repository, `sudo sh direct/install.sh` from its root '
  + '(docs/DIRECT.md), or on Windows `powershell -NoProfile -ExecutionPolicy Bypass -File direct\\install.ps1` as administrator; '
  + 'this server then uses them by itself.';

// ─── Running one CLI command ─────────────────────────────────────────────────

const lastJsonLine = (text) => {
  const lines = text.split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    if (!lines[i].startsWith('{') && !lines[i].startsWith('[')) continue;
    try {
      return { line: lines[i], json: JSON.parse(lines[i]) };
    } catch (err) {
      process.stderr.write(`[mcp] CLI line ${i + 1} looked like JSON but did not parse: ${err.message}\n`);
    }
  }
  return null;
};

export const runCli = (argv, { timeoutMs = CLI_TIMEOUT_MS.default, env = process.env, platform = process.platform, spawnFn = spawn } = {}) => new Promise((done) => {
  const cli = resolveCli(env, platform);
  if (!cli || cli.error) {
    done({ exitCode: null, stdout: '', stderr: '', notFound: cli?.error ?? 'devnet-dvpn is not on PATH' });
    return;
  }
  const args = [...cli.pre, ...argv, '--json'];
  let child;
  try {
    // env is inherited as-is (DVPN_KEYFILE, DVPN_DATA_DIR, …): the key path travels by env, never argv.
    child = spawnFn(cli.file, args, { env: { ...env, ...cli.env }, stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true, shell: false });
  } catch (err) {
    done({ exitCode: null, stdout: '', stderr: '', notFound: `could not start ${cli.shown}: ${err.message}` });
    return;
  }
  let stdout = '';
  let stderr = '';
  let timedOut = false;
  let truncated = false;
  const cap = (buf, chunk) => {
    if (buf.length + chunk.length <= MAX_OUTPUT_BYTES) return buf + chunk;
    truncated = true;
    return (buf + chunk).slice(0, MAX_OUTPUT_BYTES);
  };
  child.stdout.setEncoding('utf8').on('data', (c) => { stdout = cap(stdout, c); });
  child.stderr.setEncoding('utf8').on('data', (c) => { stderr = cap(stderr, c); });
  const timer = setTimeout(() => { timedOut = true; child.kill(); }, timeoutMs);
  child.on('error', (err) => {
    clearTimeout(timer);
    done({ exitCode: null, stdout, stderr, notFound: `could not start ${cli.shown}: ${err.message}` });
  });
  child.on('close', (code, signal) => {
    clearTimeout(timer);
    done({ exitCode: code, signal, stdout, stderr, timedOut, truncated, cli: cli.shown, argv: [...argv, '--json'] });
  });
});

// ─── Direct backend: the standalone scripts (direct/*.sh, direct\*.ps1), when no devnet-dvpn is installed ───

export const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DIRECT_DIR = join(REPO_ROOT, 'direct');
// Inputs the scripts read from env. Cleared from the inherited env first, so only what this call sets reaches them.
const DIRECT_VARS = ['PROTOCOL', 'NODE', 'YES'];
// The operator's limits: kept from the server's own env (empty = not set).
const LIMIT_VARS = ['MAX_PRICE', 'ESCROW', 'UNITS'];

// Windows environment names ignore case, but a plain object copy of process.env does not.
const envKeys = (env, name, platform) => Object.keys(env).filter((k) => (platform === 'win32' ? k.toUpperCase() === name.toUpperCase() : k === name));
const envValue = (env, name, platform) => env[envKeys(env, name, platform)[0]] ?? '';

/** The env every script of this call starts from: inherited, minus the call's own inputs, with the operator's limits. */
export const directEnv = (env, platform = process.platform) => {
  const base = { ...env };
  const limits = LIMIT_VARS.map((k) => [k, envValue(env, k, platform)]).filter(([, v]) => v !== '');
  // PSModulePath: one inherited from PowerShell 7 makes Windows PowerShell 5.1 load the wrong modules; unset, it uses its own
  for (const name of [...DIRECT_VARS, ...LIMIT_VARS, ...(platform === 'win32' ? ['PSModulePath'] : [])]) {
    for (const k of envKeys(base, name, platform)) delete base[k];
  }
  return { ...base, ...Object.fromEntries(limits) };
};

const baseUnits = (s) => { const [a, b = ''] = s.split('.'); return BigInt(a || '0') * 1_000_000n + BigInt(b.padEnd(6, '0')); };

/** Why the operator's limits forbid this call, or null. Checked before anything runs. */
export const limitProblem = (name, input, env, platform = process.platform) => {
  if (name !== 'vpn_up' && name !== 'vpn_connect') return null;
  const price = envValue(env, 'MAX_PRICE', platform);
  const escrow = envValue(env, 'ESCROW', platform);
  const units = envValue(env, 'UNITS', platform);
  // a limit nobody can read must stop the call: passing max_price instead would drop the operator's limit
  if (price && (!/^(\d+(\.\d{1,6})?|\.\d{1,6})$/.test(price) || baseUnits(price) === 0n)) return `MAX_PRICE="${price.slice(0, 40)}" in this server's environment is not a tDVPN price above 0; the operator must fix or remove it`;
  if (escrow && !/^[1-9]\d*$/.test(escrow)) return `ESCROW="${escrow.slice(0, 40)}" in this server's environment is not a whole number of base units above 0; the operator must fix or remove it`;
  if (units && !/^[1-9]\d{0,8}$/.test(units)) return `UNITS="${units.slice(0, 40)}" in this server's environment is not a whole number of GB above 0; the operator must fix or remove it`;
  if (units && input.units !== undefined && input.units > Number(units)) return `units ${input.units} is above the operator's limit of ${units} GB per deposit (UNITS in this server's environment); pass ${units} or less, or leave units out`;
  if (price && input.max_price && baseUnits(input.max_price) > baseUnits(price)) return `max_price ${input.max_price} is above the operator's limit of ${price} tDVPN per GB (MAX_PRICE in this server's environment); pass ${price} or less, or leave max_price out`;
  return null;
};

const scriptFile = (sh, platform) => (platform === 'win32' ? sh.replace(/\.sh$/, '.ps1') : sh);

/** 'cli' | 'direct' | null. A devnet-dvpn that is found (even a broken one, whose error is then shown) wins. */
export const pickBackend = ({ env = process.env, platform = process.platform, exists = existsSync, directDir = DIRECT_DIR } = {}) => {
  const forced = env.AGENTIC_PRIVACY_BACKEND;
  if (forced === 'cli' || forced === 'direct') return forced;
  if (resolveCli(env, platform, exists)) return 'cli';
  if (exists(join(directDir, scriptFile('connect.sh', platform)))) return 'direct';
  return null;
};

// What the scripts cannot do (the app's CLI can): refused before anything runs, saying why.
const DIRECT_UNSUPPORTED = {
  vpn_nodes: { country: 'the standalone scripts have no country filter (node search lists by protocol only)' },
  vpn_connect: {
    plan: 'the standalone scripts pay a per-GB deposit only; plans need the app (devnet-dvpn)',
    basis: (v) => (v === 'per_hour' ? 'the standalone scripts pay per GB only (basis "per_gb")' : null),
  },
  vpn_up: {
    country: 'the standalone scripts have no country filter: pass protocol, or node',
    plan: 'the standalone scripts pay a per-GB deposit only; plans need the app (devnet-dvpn)',
    raise_limit: 'the standalone scripts never raise the spending limit by themselves: a spending-limit failure names the owner command',
    basis: (v) => (v === 'per_hour' ? 'the standalone scripts pay per GB only (basis "per_gb")' : null),
  },
  vpn_settle: { channel: 'the refund script settles every finished deposit; it takes no single channel' },
};
export const directProblem = (name, input) => {
  for (const [k, why] of Object.entries(DIRECT_UNSUPPORTED[name] ?? {})) {
    if (input[k] === undefined || input[k] === null || input[k] === false) continue;
    const w = typeof why === 'function' ? why(input[k]) : why;
    if (w) return `${k}: ${w}`;
  }
  return null;
};

/** The script runs (in order) for one tool: [{ script, vars, flags }]. vpn_nodes runs the CLI itself (no script). */
export const directPlan = (name, i) => {
  const yes = i.yes === true ? ['--yes'] : [];
  const units = i.units !== undefined ? { UNITS: String(i.units) } : {};
  switch (name) {
    case 'vpn_status': return [{ script: 'status.sh', vars: {}, flags: [] }];
    case 'vpn_wallet': return [{ script: 'fund-request.sh', vars: {}, flags: [] }];
    case 'vpn_connect': return [{ script: 'connect.sh', vars: { NODE: i.node, ...units }, flags: yes }];
    case 'vpn_up': return [{
      script: 'connect.sh',
      vars: {
        ...(i.protocol && i.protocol !== 'any' ? { PROTOCOL: i.protocol } : {}),
        ...(i.node ? { NODE: i.node } : {}), ...units, ...(i.max_price ? { MAX_PRICE: i.max_price } : {}),
      },
      flags: yes,
    }];
    case 'vpn_disconnect': return [{ script: 'disconnect.sh', vars: {}, flags: [] }];
    case 'vpn_settle': return [{ script: 'refund.sh', vars: {}, flags: yes }];
    // Without yes nothing may change: only refund.sh's preview runs (disconnect.sh would end the session).
    case 'vpn_down': return i.yes === true
      ? [{ script: 'disconnect.sh', vars: {}, flags: [] }, { script: 'refund.sh', vars: {}, flags: ['--yes'] }]
      : [{ script: 'refund.sh', vars: {}, flags: [] }];
    // Read-only: status.sh; when nothing is connected (or the daemon is not running yet: it starts at the first
    // connect), fund-request.sh answers instead: balances + the next step (fund, or connect).
    case 'vpn_agent_status': return [
      { script: 'status.sh', vars: {}, flags: [], thenIf: (j) => j?.connected === false || j?.code === 'daemon-unavailable' },
      { script: 'fund-request.sh', vars: {}, flags: [] },
    ];
    default: return null;
  }
};
// The command line a person would type for a step, in the machine's own shell.
const PS_RUN = 'powershell -NoProfile -ExecutionPolicy Bypass -File direct\\';
const shown = (st, platform) => (platform === 'win32'
  ? [...Object.entries(st.vars).map(([k, v]) => `$env:${k}='${String(v).replace(/'/g, "''")}';`), `${PS_RUN}${scriptFile(st.script, platform)}`, ...st.flags].join(' ')
  : [...Object.entries(st.vars).map(([k, v]) => `${k}=${v}`), 'sh', `direct/${st.script}`, ...st.flags].join(' '));
/** What to spawn for a step, always without a shell. Windows PowerShell is started by its full path, not from PATH. */
const stepCommand = (st, directDir, env, platform) => {
  const script = join(directDir, scriptFile(st.script, platform));
  if (platform !== 'win32') return ['sh', [script, ...st.flags]];
  const ps = win32.join(envValue(env, 'SystemRoot', platform) || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
  return [ps, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, ...st.flags]];
};
// Windows: a client started before install.ps1 still has the old PATH, so look in the kit's folder too.
const nodeCli = (env, platform, exists) => {
  if (platform !== 'win32' || onPath(['sentinel-dvpn.exe'], env, exists)) return 'sentinel-dvpn';
  const kit = envValue(env, 'KIT_DIR', platform) || win32.join(envValue(env, 'ProgramW6432', platform) || envValue(env, 'ProgramFiles', platform) || 'C:\\Program Files', 'Agentic Privacy');
  const p = win32.join(kit, 'bin', 'sentinel-dvpn.exe');
  return exists(p) ? p : 'sentinel-dvpn';
};

const spawnOnce = (file, args, { env, cwd, timeoutMs, spawnFn }) => new Promise((done) => {
  let child;
  try {
    child = spawnFn(file, args, { env, cwd, stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true, shell: false });
  } catch (err) {
    done({ exitCode: null, stdout: '', stderr: '', notFound: `could not start ${file}: ${err.message}` });
    return;
  }
  let stdout = '';
  let stderr = '';
  let timedOut = false;
  let truncated = false;
  const cap = (buf, chunk) => {
    if (buf.length + chunk.length <= MAX_OUTPUT_BYTES) return buf + chunk;
    truncated = true;
    return (buf + chunk).slice(0, MAX_OUTPUT_BYTES);
  };
  child.stdout.setEncoding('utf8').on('data', (c) => { stdout = cap(stdout, c); });
  child.stderr.setEncoding('utf8').on('data', (c) => { stderr = cap(stderr, c); });
  const timer = setTimeout(() => { timedOut = true; child.kill(); }, timeoutMs);
  child.on('error', (err) => { clearTimeout(timer); done({ exitCode: null, stdout, stderr, notFound: `could not start ${file}: ${err.message}` }); });
  child.on('close', (code, signal) => { clearTimeout(timer); done({ exitCode: code, signal, stdout, stderr, timedOut, truncated }); });
});

/**
 * Run a tool's plan. Stops at the first step that does not exit 0 (vpn_down: a failed disconnect never refunds).
 * Returns the LAST step run, as runCli does, with `command` = every step joined by " && " (Windows: "; ", since 5.1
 * has no &&) and `steps` = each one.
 */
export const runDirect = async (name, input, { env = process.env, timeoutMs = CLI_TIMEOUT_MS.default, spawnFn = spawn, directDir = DIRECT_DIR, platform = process.platform, exists = existsSync } = {}) => {
  const root = dirname(directDir);
  const base = directEnv(env, platform);
  const sep = platform === 'win32' ? '; ' : ' && ';
  if (name === 'vpn_nodes') {
    // no script lists nodes: the same read connect.sh makes, per protocol, one after another (public RPC limits)
    const protos = input.protocol ? [input.protocol] : PROTOCOLS;
    const nodes = [];
    const steps = [];
    const cli = nodeCli(env, platform, exists);
    for (const p of protos) {
      const r = await spawnOnce(cli, ['node', 'search', '--service', p, '--live'], { env: base, cwd: root, timeoutMs, spawnFn });
      steps.push(`sentinel-dvpn node search --service ${p} --live`);
      if (r.notFound || r.exitCode !== 0) return { ...r, command: steps.join(sep), steps };
      let list;
      try {
        list = JSON.parse(r.stdout.trim() || '[]');
      } catch (err) {
        return { ...r, exitCode: 1, stdout: JSON.stringify({ ok: false, step: 'nodes', code: 'unknown', money: 'none', moneyNote: 'Nothing was paid.', error: `node search --service ${p} printed no JSON list: ${err.message}`, next: `sentinel-dvpn node search --service ${p} --live` }), command: steps.join(sep), steps };
      }
      for (const n of list) nodes.push({ protocol: p, ...n });
    }
    if (input.sort === 'price') nodes.sort((a, b) => (a.value?.channel_price_per_gb ?? Infinity) - (b.value?.channel_price_per_gb ?? Infinity));
    const best = nodes[0];
    const answer = { ok: true, step: 'nodes', count: nodes.length, nodes, next: best ? shown({ script: 'connect.sh', vars: { PROTOCOL: best.protocol, NODE: best.address }, flags: [] }, platform) : platform === 'win32' ? `Start-Sleep -Seconds 60; ${PS_RUN}connect.ps1` : 'sleep 60 && sh direct/connect.sh' };
    return { exitCode: 0, stdout: `${JSON.stringify(answer)}\n`, stderr: '', command: steps.join(sep), steps };
  }
  const plan = directPlan(name, input);
  const steps = [];
  let last = null;
  for (const st of plan) {
    steps.push(shown(st, platform));
    last = await spawnOnce(...stepCommand(st, directDir, env, platform), { env: { ...base, ...st.vars }, cwd: root, timeoutMs, spawnFn });
    if (last.notFound) break;
    // a step with thenIf decides by its answer whether the next one runs; any other step stops on a non-zero exit
    if (st.thenIf ? !st.thenIf(lastJsonLine(last.stdout)?.json) : last.exitCode !== 0) break;
  }
  return { ...last, command: steps.join(sep), steps };
};

// ─── R5: the CLI's own fields, lifted to the top of structuredContent, never re-worded ───
// Failure (non-zero exit, not a preview): what went wrong, what money is at stake, what to run.
export const FAIL_FIELDS = ['error', 'code', 'action', 'money', 'moneyNote', 'next', 'alsoNext', 'docUrl'];
// Success or preview: the next step and the defaults it used.
export const OK_FIELDS = ['next', 'defaults', 'alsoNext'];
/** The fields the CLI answered with, same values (same object references), absent ones left out. */
export const passThrough = (json, fields) => {
  const out = {};
  if (!json || typeof json !== 'object' || Array.isArray(json)) return out;
  for (const k of fields) if (Object.hasOwn(json, k)) out[k] = json[k];
  return out;
};

/** Call one tool. Never throws. The CLI's JSON and exit code come back as they are. */
export const callTool = async (name, input, opts = {}) => {
  const tool = TOOLS.find((t) => t.name === name);
  const fail = (text, extra = {}) => ({ content: [{ type: 'text', text }], structuredContent: { exitCode: null, ...extra }, isError: true });
  if (!tool) return fail(`unknown tool "${name}"; tools: ${TOOLS.map((t) => t.name).join(', ')}`, { error: 'unknown tool' });
  const backend = pickBackend(opts);
  let checked;
  try {
    checked = checkInput(tool, structuredClone(input ?? {}), backend ?? 'cli');
  } catch (err) {
    if (!(err instanceof InputError)) throw err;
    return fail(`bad input: ${err.message}`, { error: err.message, fix: `see the input schema of ${name}` });
  }
  const forbidden = backend === 'direct' ? limitProblem(name, checked, opts.env ?? process.env, opts.platform) : null;
  if (forbidden) return fail(`refused, nothing was run: ${forbidden}`, { error: forbidden, backend: 'direct' });
  const timeoutMs = CLI_TIMEOUT_MS[name] ?? CLI_TIMEOUT_MS.default;
  const r = backend === 'direct'
    ? await runDirect(name, checked, { timeoutMs, ...opts })
    : await runCli(tool.args(checked), { timeoutMs, ...opts });
  if (r.notFound) return fail(`${r.notFound}. ${INSTALL_FIX}`, { error: r.notFound, fix: INSTALL_FIX });
  if (tool.agent && r.exitCode === 3 && /unknown command:\s*agent\b/i.test(r.stderr)) {
    return fail(NO_AGENT_FIX, { exitCode: 3, command: `devnet-dvpn ${r.argv.join(' ')}`, error: 'no agent command in this CLI', fix: NO_AGENT_FIX });
  }
  const parsed = lastJsonLine(r.stdout);
  const content = [{ type: 'text', text: parsed ? parsed.line : r.stdout.trim() || '(no output)' }];
  if (r.exitCode !== 0 && r.stderr.trim()) content.push({ type: 'text', text: `stderr: ${r.stderr.trim().slice(-2000)}` });
  if (r.timedOut) {
    content.push({ type: 'text', text: `timed out after ${(opts.timeoutMs ?? CLI_TIMEOUT_MS[name] ?? CLI_TIMEOUT_MS.default) / 1000} s; check vpn_status before retrying` });
    if (name === 'vpn_connect' || name === 'vpn_up') {
      content.push({ type: 'text', text: 'a deposit may already be paid and open: vpn_agent_status (or vpn_status) shows it; vpn_disconnect then vpn_settle {"yes": true} (or vpn_down {"yes": true}) gets it back' });
    }
  }
  if (backend === 'direct' && parsed?.json?.code === 'price-cap' && envValue(opts.env ?? process.env, 'MAX_PRICE', opts.platform ?? process.platform)) {
    content.push({ type: 'text', text: 'the price limit is the operator\'s (MAX_PRICE in this server\'s environment): no tool can raise it; ask the operator, or pick a cheaper node' });
  }
  if (r.truncated) content.push({ type: 'text', text: `output passed ${MAX_OUTPUT_BYTES} bytes and was cut, so its JSON may be missing; narrow the request (e.g. vpn_nodes with country or protocol)` });
  // Exit 2 = "needs --yes": a preview, not a failure. Only tools with a `yes` input can get here.
  const preview = r.exitCode === 2 && 'yes' in tool.inputSchema.properties && checked.yes !== true;
  if (preview) content.push({ type: 'text', text: `preview only, nothing was spent; call ${name} again with "yes": true to do it` });
  const isError = r.exitCode !== 0 && !preview;
  const lifted = passThrough(parsed?.json, isError ? FAIL_FIELDS : OK_FIELDS);
  return {
    content,
    structuredContent: {
      exitCode: r.exitCode, command: backend === 'direct' ? r.command : `devnet-dvpn ${r.argv.join(' ')}`, result: parsed ? parsed.json : null,
      ...(backend === 'direct' ? { backend: 'direct' } : {}),
      ...(preview ? { preview: true } : {}), ...(r.timedOut ? { timedOut: true } : {}), ...lifted, isError,
    },
    isError,
  };
};

// ─── JSON-RPC over stdio ─────────────────────────────────────────────────────

const rpcError = (id, code, message) => ({ jsonrpc: '2.0', id: id ?? null, error: { code, message } });
// ─── MCP tool annotations (S15): hints a client uses to decide what needs a person's OK ───
// readOnly = never signs or changes the system; destructive = may spend tDVPN or end a session;
// idempotent = calling it twice with the same input does no more than once; openWorld = talks to the chain / nodes.
const RO = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true };
const SPEND = { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true };
export const ANNOTATIONS = {
  vpn_status: { title: 'Status (read-only)', ...RO },
  vpn_wallet: { title: 'Wallet balances (read-only)', ...RO },
  vpn_nodes: { title: 'Online nodes (read-only)', ...RO },
  vpn_agent_status: { title: 'Agent status + next step (read-only)', ...RO },
  vpn_connect: { title: 'Connect to one node (pays a deposit)', ...SPEND },
  vpn_up: { title: 'Connect in one call (pays a deposit)', ...SPEND, idempotentHint: true }, // already connected: reused, pays nothing
  vpn_disconnect: { title: 'Disconnect', readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false },
  vpn_down: { title: 'Disconnect and start refunds', readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
  vpn_settle: { title: 'Settle deposits (refunds)', readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
};
// S15: every tool's structuredContent has this shape. `result` is the CLI's one JSON line, described field by field
// in docs/agent-answers.schema.json (agent tools) and docs/AGENT-COMMANDS.md.
export const OUTPUT_SCHEMA = {
  type: 'object',
  properties: {
    exitCode: { type: ['integer', 'null'], description: '0 ok · 1 error · 2 preview (needs yes:true) · 3 wrong usage · rc.6+: 4 needs you/your operator · 5 refused for safety · 6 network, retry later; null = the CLI did not run' },
    command: { type: 'string', description: 'the exact devnet-dvpn command line that ran (direct backend: the script lines, joined by " && ", on Windows by "; ")' },
    backend: { type: 'string', description: 'present and "direct" when the standalone scripts answered (no devnet-dvpn installed)' },
    moneyNote: { type: 'string', description: 'failure only, direct backend: one sentence about the money, unchanged' },
    result: { type: ['object', 'null'], description: 'the CLI JSON answer: {ok:true,…,next} or {ok:false,error,code,action,money?}' },
    preview: { type: 'boolean', description: 'true when nothing was signed (exit 2): call again with yes:true to do it' },
    isError: { type: 'boolean', description: 'same as the tool result isError: the CLI failed (not a preview)' },
    error: { type: 'string', description: 'failure only: the CLI error sentence, unchanged' },
    code: { type: 'string', description: 'failure only: the CLI error code, unchanged (docs/AGENT-COMMANDS.md)' },
    action: { type: ['string', 'null'], description: 'failure only: what to do, unchanged' },
    money: { type: 'string', description: 'failure only: what money is at stake, unchanged' },
    next: { type: ['string', 'null'], description: 'the exact next command the CLI gave, unchanged' },
    alsoNext: { type: ['string', 'null'], description: 'the other way out the CLI gave, unchanged' },
    docUrl: { type: 'string', description: 'failure only, when the CLI gives one: the page that explains it' },
    defaults: { type: 'object', description: 'success or preview of vpn_up: each default used and where it came from, unchanged' },
  },
  required: ['exitCode'],
};
const publicTool = ({ name, description, inputSchema }) => ({ name, title: ANNOTATIONS[name]?.title ?? name, description, inputSchema, outputSchema: OUTPUT_SCHEMA, ...(ANNOTATIONS[name] ? { annotations: ANNOTATIONS[name] } : {}) });

export const handleMessage = async (msg, opts = {}) => {
  if (!msg || typeof msg !== 'object') return rpcError(null, -32600, 'invalid request');
  if (!('method' in msg)) return null; // a response to us; we send no requests
  if (msg.jsonrpc !== '2.0' || typeof msg.method !== 'string') return rpcError(msg.id, -32600, 'invalid request');
  const isNotification = !('id' in msg);
  const { id, method, params = {} } = msg;
  switch (method) {
    case 'initialize': {
      const asked = params.protocolVersion;
      return {
        jsonrpc: '2.0',
        id,
        result: {
          protocolVersion: SUPPORTED_VERSIONS.includes(asked) ? asked : SUPPORTED_VERSIONS[0],
          capabilities: { tools: { listChanged: false } },
          serverInfo: { name: SERVER_NAME, version: SERVER_VERSION },
          instructions: 'Private internet through a Sentinel dVPN node on Solana devnet, via the installed devnet-dvpn CLI. '
            + 'Short path (CLI with `agent`): vpn_agent_status → vpn_up {yes:true} → vpn_down {yes:true}. '
            + 'Without yes:true, vpn_up / vpn_down / vpn_connect / vpn_settle only preview what they would spend or sign. '
            + 'Older CLI (no `agent`): vpn_status → vpn_wallet (a human funds the address with SOL + tDVPN) → vpn_nodes '
            + '→ vpn_connect {node, yes:true} → vpn_disconnect → vpn_settle {yes:true}. '
            + 'A `next` field that runs `… agent up`, `… agent down` or `… agent status` (any path to devnet-dvpn, maybe quoted) '
            + 'maps to vpn_up / vpn_down / vpn_agent_status; `--yes` in it means yes:true. '
            + 'Each result is the CLI\'s own JSON; exitCode 0 ok, 1 error, 2 needs yes (preview), 3 usage. '
            + (pickBackend(opts) !== 'direct' ? '' : (opts.platform ?? process.platform) === 'win32'
              ? 'THIS MACHINE uses the standalone scripts (no devnet-dvpn): a `next` that runs `direct\\connect.ps1` maps to vpn_up '
                + '($env:PROTOCOL → protocol, $env:NODE → node, $env:MAX_PRICE → max_price), `direct\\disconnect.ps1` to vpn_disconnect, '
                + '`direct\\refund.ps1` to vpn_settle, `direct\\fund-request.ps1` to vpn_wallet, `direct\\status.ps1` to vpn_status; '
                + '`--yes` means yes:true. A `next` that runs install.ps1 or fund-device.ps1, or names sentinel-dvpn, is for a person, not a tool.'
              : 'THIS MACHINE uses the standalone scripts (no devnet-dvpn): a `next` of `sh direct/connect.sh` maps to vpn_up '
                + '(PROTOCOL=p → protocol, NODE=n → node, MAX_PRICE=x → max_price), `sh direct/disconnect.sh` to vpn_disconnect, '
                + '`sh direct/refund.sh` to vpn_settle, `sh direct/fund-request.sh` to vpn_wallet, `sh direct/status.sh` to vpn_status; '
                + '`--yes` means yes:true. A `next` that starts with sudo (install.sh) or names sentinel-dvpn is for a person, not a tool.'),
        },
      };
    }
    case 'ping':
      return isNotification ? null : { jsonrpc: '2.0', id, result: {} };
    case 'tools/list':
      return { jsonrpc: '2.0', id, result: { tools: TOOLS.map(publicTool) } };
    case 'tools/call':
      // A notification has no id and gets no answer, so it must not run a tool (it could spend).
      if (isNotification) return null;
      return { jsonrpc: '2.0', id, result: await callTool(params.name, params.arguments, opts) };
    default:
      if (isNotification) return null; // notifications/initialized, notifications/cancelled, …
      return rpcError(id, -32601, `method not found: ${method}`);
  }
};

export const serve = ({ input = process.stdin, output = process.stdout, ...opts } = {}) => new Promise((done) => {
  const write = (obj) => { if (obj) output.write(`${JSON.stringify(obj)}\n`); };
  const rl = createInterface({ input, crlfDelay: Infinity });
  let pending = Promise.resolve();
  rl.on('line', (line) => {
    if (!line.trim()) return;
    let msg;
    try {
      msg = JSON.parse(line);
    } catch (err) {
      process.stderr.write(`[mcp] bad JSON from client: ${err.message}\n`);
      write(rpcError(null, -32700, 'parse error'));
      return;
    }
    // One CLI call at a time: one session per machine, and chain transactions must not race.
    pending = pending.then(() => handleMessage(msg, opts)).then(write, (err) => {
      process.stderr.write(`[mcp] ${msg?.method} crashed: ${err?.stack ?? err}\n`);
      write(rpcError(msg?.id, -32603, String(err?.message ?? err)));
    });
  });
  rl.on('close', () => { pending.then(done); });
});

const isMain = process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href;
if (isMain) {
  serve().catch((err) => {
    process.stderr.write(`[mcp] server stopped: ${err?.stack ?? err}\n`);
    process.exitCode = 1;
  });
}
