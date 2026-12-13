# Path B: the standalone tools, no app

Connect to Sentinel's VPN nodes from a terminal on **Linux x64, macOS (Apple silicon) and Windows x64**. No app, no
account, no API key. Six protocols: WireGuard, AmneziaWG, OpenVPN, V2Ray, Xray and Hysteria2. Solana **devnet** only.

What has been proven on each system, protocol by protocol: [PROOF.md](https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/blob/main/docs/PROOF.md),
"Standalone path". Every code, exit, money class, error message and raw command: [DIRECT-REFERENCE.md](DIRECT-REFERENCE.md).
Other systems (Linux arm64, Intel Mac, Android): the scripts answer `unsupported-arch`; use
[the app](https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet).

## Quick path

**1. Install.** Nothing is paid. It downloads the release, checks every file's SHA-256 and makes a new, empty owner key.
**Already have a funded key file? Use the install line [further down](#already-have-a-funded-key-file) instead.**

**On a remote server over SSH?** Read ["Remote box"](#remote-box-ssh-kill-switch-and-lock-out) before you connect.

Linux or macOS (asks for `sudo`):

```sh
curl -fsSL https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.sh | sh
cd agentic-privacy
```

Windows, in an **administrator** PowerShell:

```powershell
cd $HOME
irm https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.ps1 | iex
cd agentic-privacy
```

On Linux this also installs packages with `apt` (compiler tools and a kernel module for AmneziaWG) and restarts some system
services. It can take a few minutes.

**2. Use it.** Run the scripts from that folder. On Windows, read `sh direct/<name>.sh` below as
`powershell -NoProfile -ExecutionPolicy Bypass -File direct\<name>.ps1`; the flags are the same.

```sh
sh direct/fund-request.sh       # prints the ONE funding message for your funder; --wait waits for the money
sh direct/fund-device.sh --yes  # only when fund-request's "next" names it: sends 0.02 SOL owner -> device
sh direct/connect.sh            # PREVIEW: says what it would sign and spend (exit 2)
sh direct/connect.sh --yes      # connect; prints {"ok":true,"exitIp":...}
sh direct/status.sh             # look only: the live session, if any (signs nothing)
sh direct/disconnect.sh         # stop (signs nothing)
sh direct/refund.sh --yes       # get the unused deposit back: starts a 2 h wait; run it again after the time it prints
sh direct/close-all.sh --to <address> --yes   # after that wait: refund, revoke, send both keys' funds to <address>
```

- **Check it yourself.** `connect` prints `beforeIp`, `exitIp` and `nodeIp`: it works when `exitIp` is `nodeIp` and not `beforeIp`.
  `systemWide` says whether all of this computer's traffic uses the node. If traffic does not really go through it, `connect` and
  `status` answer `tunnel-failed` and never claim success.
  For the same check by hand, run `curl https://api.ipify.org` before and after (V2Ray and Xray on Linux: through the proxy, see below).
- **The refund wait needs nobody.** `refund --yes` answers with a `next` that starts with a 2 hour sleep. You may stop the
  machine instead and run `refund --yes` after that time: the deposit is on the chain, not on your computer. Keep the owner key.
- **"RPC busy (429)"** means the free public Solana server limited you. The scripts wait 30 seconds and try again. If it happens
  often, set `RPC_URL` to your own devnet RPC.
- **Follow `next`.** Every script ends with one JSON line, and its `next` is the command to run, written for your system.
- **Funding is free, but a person has to do it** in a browser: devnet tDVPN from <https://faucet.sentinel.co> (one request =
  100 tDVPN) and devnet SOL from <https://faucet.solana.com>. `fund-request` prints the message to send them, with your address.
- **Only a little tDVPN?** One deposit covers 1 GB by default, often about 50 tDVPN. With less, set a small deposit for every
  step, and a spending cap to go with it. At 50 tDVPN per GB:

  ```sh
  ESCROW=5000000 ALLOWANCE=10000000 sh direct/fund-request.sh     # is 5 tDVPN per deposit, 10 in total, enough?
  ESCROW=5000000 ALLOWANCE=10000000 sh direct/connect.sh          # preview; then the same line with --yes
  ```

  `ALLOWANCE` is your total limit: for at most 6 tDVPN, use `ALLOWANCE=6000000`. Keep both settings on **every** line, or set
  them once with `export ESCROW=5000000 ALLOWANCE=10000000`. Without them, `connect --yes` deposits the price of a whole GB.

- **`<address>`** for `close-all` is the wallet that gets everything back, usually your funder's. It must already hold
  tDVPN, or `close-all` stops with `no-token-account` (exit 4) before it signs anything.

## Choose the protocol, the price and the deposit

Set these before the command: `PROTOCOL=v2ray sh direct/connect.sh`, or on Windows `$env:PROTOCOL = 'v2ray'` first. Give
`fund-request` the same settings as `connect`: it checks your balance against that deposit.

| Variable | What it does | Default |
|---|---|---|
| `PROTOCOL` | `wireguard`, `amneziawg`, `openvpn`, `v2ray`, `xray` or `hysteria2` | `wireguard` |
| `ESCROW` | the deposit, in base units (1 tDVPN = 1000000). At least one 100 MB block: a tenth of the node's price per GB | the price of 1 GB |
| `MAX_PRICE` | the most you accept, in tDVPN per GB | from the live market |
| `UNITS` | how many GB one deposit pays for, when `ESCROW` is not set | 1 |
| `ALLOWANCE` | **the spending cap:** the most the device may ever lock in deposits, in base units. A running total; refunds do not give it back | 10 deposits |
| `NODE` | one node's address | the cheapest node that runs only your protocol |

- **V2Ray and Xray on Linux change only the traffic you send through them.** They open a local SOCKS proxy and no system-wide
  tunnel: everything else still leaves from your own IP. `connect` prints the proxy's address as `proxy`; try
  `curl -x socks5h://127.0.0.1:1080 https://api.ipify.org`. On **Windows and macOS** they open the same proxy and also route the
  whole machine. The other four protocols route the whole machine on every system.
- **A first try with a small deposit:** at 50 tDVPN per GB, `ESCROW=5000000` locks 5 tDVPN for 100 MB. That is one signed block,
  so the node may keep **all of it**, even after a few KB. Without `ALLOWANCE` the cap is 10 such deposits, 50 tDVPN.
- **Cost:** the device signs for traffic 100 MB at a time, in advance, and the node may keep all of a signed block. The rest
  of the deposit comes back after a 2 hour wait. Measured examples: "What a short session can cost" in
  [DIRECT-REFERENCE.md](DIRECT-REFERENCE.md).
- **OpenVPN** has very few nodes on devnet. If none is under the price limit, the script may try a node that offers several
  protocols and stop with `protocol-mismatch`. A deposit is then open: run `disconnect`, then `refund --yes`.

## Already have a funded key file?

It is the standard Solana key file, a JSON array of 64 numbers. The same file works with the app.

```sh
chmod 600 ~/owner.json
curl -fsSL https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.sh | KEYFILE="$HOME/owner.json" sh
cd agentic-privacy
```

```powershell
$env:KEYFILE = "$HOME\owner.json"
irm https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.ps1 | iex
cd agentic-privacy
```

Then go on with step 2 above. The installer makes a new device key, and it starts with 0 SOL: `fund-request` names
`fund-device.sh --yes`, which moves 0.02 SOL from your key to it.

## For AI agents: the MCP server

`mcp/server.js` is in the same folder. It needs Node.js 20 or newer and no packages. When the app is not installed it uses
these scripts by itself.

```json
{"mcpServers":{"agentic-privacy":{"command":"node","args":["<folder>/agentic-privacy/mcp/server.js"]}}}
```

- `vpn_up` connects, `vpn_agent_status` looks, `vpn_down` disconnects and starts the refund. `vpn_up` and `vpn_down`
  only preview unless you pass `"yes": true`.
- To limit what an agent may spend, set these in the server's environment: `MAX_PRICE` and `UNITS` are upper limits (a
  request above them is refused), and `ESCROW` fixes the size of every deposit.
- On Windows, the program that starts the server must run as administrator.

## What you install

| File | Source |
|---|---|
| `sentinel-dvpn`, the command line. It holds your owner key | Sentinel's public source, [commit `26de5240`](https://github.com/sentinel-official/sentinel-solana/tree/26de52407c5b722cfecad1772dcbeefd984ef6d0), built for devnet |
| `sentinel-dvpnd`, the service. It holds the device key and runs the tunnel | **our patched build, the same file as in the v0.3.0 app; the patch source is not published** |
| the protocol programs | their public projects; versions, licenses and sources: [`direct/licenses/`](../direct/licenses/README.md) |

The installer checks the release's `SHA256SUMS` against the hash written into it, then every file against that list, and
stops on a mismatch (exit 5). Want only public source? `sh direct/build.sh` (Linux, Go 1.27.3) builds both
tools from Sentinel's commit and compares their hashes; `sudo BUILD=1 sh direct/install.sh` builds and installs them. That service lacks our fixes; see "Windows by hand" and the upstream gaps in
[DIRECT-REFERENCE.md](DIRECT-REFERENCE.md).

**Needs:** Ubuntu or Debian x64 with systemd (proven on Ubuntu 24.04), an Apple silicon Mac, or Windows x64 with an administrator
PowerShell. The Linux installer adds missing packages with `apt`: WireGuard, OpenVPN, and for AmneziaWG a kernel module, which
also brings build tools. To leave a protocol out, install with `SKIP_PROTOCOLS="amneziawg"` (put it before `sh`, like `KEYFILE`).

> **Remote box? Read this first.** The service turns its kill switch on by default, which locks out SSH.
> `install.sh` turns it off, and `connect.sh` keeps a route to your SSH client, but only when you start it from
> that SSH session. Started from cron, a service or an MCP server, it cannot know your address and you can be locked out. See "Remote box" below.

## Which commands pay, and which are safe to repeat

| Script | Signs or pays? | Safe to run again? |
|---|---|---|
| `install` | no | **Yes.** It keeps the owner key and the device key. |
| `fund-request` | no | **Yes.** It only reads balances. `--wait` polls every 30 s for up to 30 min. |
| `fund-device --yes` | one SOL transfer | **No, each `--yes` sends again.** If it was stopped after sending, run `fund-request` first to see the device's balance. |
| `connect --yes` | grant (first run), deposit | **Yes.** An open deposit of this device on the same node is reused. With a session already active it signs nothing and answers `alreadyConnected`. |
| `status`, `disconnect` | no | **Yes.** |
| `refund --yes` | close, withdraw | **Yes.** Each run does what is due now and prints when to run it again. |
| `close-all --to <address> --yes` | close, withdraw, revoke, send | **Yes.** While a close is in its 2 h wait it stops (`close-wait`) and sends nothing. |
| `selftest` | **yes, without asking:** one deposit per run | **Yes, but each run may open a new deposit.** |
| `faults` | two 5000-lamport fees | **Yes, but not during a session:** it restarts the service, which ends it. It blocks every deposit. |

## Read the answer

The last stdout line is always one JSON object. The raw commands go to stderr, each as `+ <command>`.

```json
{"ok":true,"step":"connect","next":"sh direct/disconnect.sh","exitIp":"185.241.226.196", ...}
{"ok":false,"needsConfirm":true,"step":"connect","what":"…deposit 5000000 base units (5 tDVPN = 100 MB) into a new channel to node …","next":"sh direct/connect.sh --yes"}
{"ok":false,"step":"connect","code":"device-sol","money":"none","moneyNote":"Nothing was paid.","error":"…InvalidAccountForFee","next":"sh direct/fund-device.sh --sol 0.02 --yes && sh direct/connect.sh --yes"}
```

Read `ok` first, then do what `next` says. Anything that signs or sends only previews unless you pass `--yes` (the one exception is `selftest`). On failure,
`code` names the case, `money` says whether money moved and `moneyNote` says it in one sentence. No script asks a
question. On Linux and macOS, though, `connect`, `disconnect` and the first start of the service use `sudo`: an agent
without a terminal needs `sudo` to work without a password. The schemas are in [`direct/schema/`](../direct/schema/); the full contract is in
[DIRECT-REFERENCE.md](DIRECT-REFERENCE.md#output-contract).

## Two keys, and who pays what

| Key | Where | Created by | Pays |
|---|---|---|---|
| owner (your wallet) | `~/.sentinel-dvpn/keys/owner.json` | `sentinel-dvpn key new owner --unencrypted` (install.sh does it) | the tDVPN escrow, plus the rent for the grant (about 0.0009 SOL) and fees for the owner-signed steps |
| device ("operator") | `/var/lib/sentinel-dvpn/c1/keys/` (root only) | `sentinel-dvpnd init` | every fee the daemon pays, plus the rent for each deposit (about 0.0011 SOL) and for your user account (about 0.0006 SOL). Rent comes back when the account closes |

The paths are for Linux. The device folder is `/Library/Application Support/sentinel-dvpn/c1/` on macOS and
`C:\ProgramData\sentinel-dvpn\c1\` on Windows; the owner key is in `.sentinel-dvpn/keys/` in your home folder on all three.

The owner key never enters the daemon. The daemon spends for you only through an on-chain grant,
and only up to the grant's allowance.

| Key | Where it lives | What it can sign |
|---|---|---|
| **Owner key** (your wallet) | `~/.sentinel-dvpn/keys/owner.json`, a plain file only your user can read (mode 600) | Everything the wallet can do: open, change and close the grant (`grant open-grant`, `grant update-grant`, `grant close-grant`), approve and revoke the token delegate, start closing and close channels, withdraw your user balance, and send SOL and tDVPN (`fund-device.sh`, `close-all.sh`). Anyone with this file holds your funds. |
| **Device key** ("operator") | `/var/lib/sentinel-dvpn/c1/keys/`, root only; used by `sentinel-dvpnd` | Only what the grant allows (permissions `788529152`, the client set): open and fund channels to nodes and sign vouchers for the node to redeem. It moves your tDVPN only up to the grant's allowance, and it pays its own fees and rent from its SOL. It cannot withdraw, send your tDVPN elsewhere or change the grant. |
| **The grant** (an on-chain account, not a key) | the program account `grant search --granter <owner> --grantee <device>` shows | It signs nothing. It is the cap: the allowance is a running total of escrow the device may lock (closes do not give it back). The owner removes it with `sh direct/refund.sh --revoke --yes` (`grant close-grant` + `wallet revoke-delegate`). |

**The same key file works on both paths (a 64-number JSON array).** It is the standard Solana keypair
file. Path A reads it with `DVPN_KEYFILE=~/.sentinel-dvpn/keys/owner.json devnet-dvpn wallet show --json`,
and that showed the same address and balances as `sentinel-dvpn wallet balance`. To move between
the paths you copy the file; no conversion is needed. `sudo KEYFILE=<path> sh direct/install.sh` does that copy for you.

**The key files are plain (unencrypted) files: never print them, never commit them.** Back up the owner key:

```sh
cp ~/.sentinel-dvpn/keys/owner.json /some/safe/place/owner.json && chmod 600 /some/safe/place/owner.json
```

Lose the owner key and you lose what it holds. Lose the device key and you lose its SOL and the rent it paid, but no tDVPN:
the owner key can still close that device's deposits (`refund --yes`) and withdraw what comes back.

## Remote box (SSH): kill switch and lock-out

The commands here are for Linux. On every system the installer turns the kill switch off, and on every system a connection that
routes the whole machine can cut off a remote session (SSH, remote desktop) that comes from another address.

`sentinel-dvpnd init` writes `kill_switch = 'on'`. That installs an nftables output chain with
`policy drop`, which allows only loopback, the tunnel, the node, the RPC and DHCP. It has no rule for
established connections, so on a box you reach over SSH the SSH replies are dropped and you are locked out.

`install.sh` therefore writes `kill_switch = 'off'` and says so. `sudo KILL_SWITCH=on sh direct/install.sh` (after `sudo`: sudo drops variables set before it)
turns it on; only do that on a machine you sit at. A later rerun without `KILL_SWITCH` keeps the value you have;
`KILL_SWITCH=off` turns it off again. `allow_lan = false` and
`dns_servers = ['1.1.1.1','1.0.0.1']` (via `resolvectl`) are the other `[network]` settings in
`/var/lib/sentinel-dvpn/c1/config.toml`. After you edit that file, restart the daemon:
`sudo sentinel-dvpnd service restart --instance c1`.

With the kill switch off, the tunnel takes the default route for **new outgoing** traffic. On Linux the daemon keeps replies to
incoming connections outside it, so SSH keeps working. Measured on a Google Cloud VM with WireGuard on 2026-12-13: 15 of 15 new SSH
sessions got in while connected, also from addresses that changed. As a precaution, `connect.sh` also adds a `/32` route for your
SSH client's IP (from `$SSH_CONNECTION`) via the normal gateway.

**Not measured:** SSH with the other protocols while your address changes, with the kill switch on, or on Windows and macOS. There,
do connect, test and disconnect in one session, or keep the whole range you connect from outside the tunnel first. On Linux, for
Google Cloud's IAP:

```sh
sudo ip route add 35.235.240.0/20 $(ip route show default | head -1 | cut -d' ' -f2-5)   # before connect
sudo ip route del 35.235.240.0/20                                                        # after disconnect
```

**Locked out anyway?** Use the cloud's serial console, or reboot the VM. The tunnel and routes are not
persistent, and the service starts with no session. Then run `sudo sentinel-dvpnd doctor --instance c1`.
It reports a leftover persisted kill switch if there is one.

## Uninstall

**First empty the keys.** Go on only when this answers `"ok":true`; on `close-wait`, run it again after the 2 hours. The
device key is deleted below, and any SOL still on it would be lost.

```sh
sh direct/close-all.sh --to <address> --yes
```

Your owner key stays in `~/.sentinel-dvpn/keys/owner.json`.

**Linux**:

```sh
sudo sentinel-dvpnd service uninstall --instance c1
sudo rm -rf /var/lib/sentinel-dvpn/c1 /run/sentinel-dvpn/c1 /etc/sentinel-dvpn/c1.env
if sudo rmdir /var/lib/sentinel-dvpn; then
  sudo rm -rf /etc/sentinel-dvpn /run/sentinel-dvpn /usr/local/lib/sentinel-direct /usr/local/bin/sentinel-dvpnd /usr/local/bin/sentinel-dvpn
  for d in /etc/wireguard /etc/amnezia/amneziawg /etc/openvpn/client /etc/openvpn/server /etc/hysteria /usr/local/etc/v2ray /usr/local/etc/xray; do sudo rm -rf "$d/sentinel-dvpn"; done
fi
rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct"
```

The packages installed with apt (WireGuard, OpenVPN and others) stay.

**macOS**, from the user that installed it:

```sh
while sudo launchctl print system/co.sentinel.direct.sentinel-dvpnd.c1 >/dev/null 2>&1; do sudo launchctl bootout system/co.sentinel.direct.sentinel-dvpnd.c1; sleep 2; done
sudo rm -f /Library/LaunchDaemons/co.sentinel.direct.sentinel-dvpnd.c1.plist
for f in sentinel-dvpn sentinel-dvpnd jq; do case "$(readlink /usr/local/bin/$f)" in /Library/SentinelDirect/*) sudo rm -f /usr/local/bin/$f ;; esac; done
sudo rm -rf "/Library/Application Support/sentinel-dvpn/c1"
sudo rm -rf /Library/SentinelDirect /Library/Logs/SentinelDirect
rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct"
sudo rmdir "/Library/Application Support/sentinel-dvpn" && sudo dseditgroup -o delete sentinel-dvpn
```

`Directory not empty` on the last line is normal when the app is installed: the folder and the group are then still in use.

**Windows**, in an administrator PowerShell:

```powershell
& "$env:ProgramFiles\Agentic Privacy\bin\sentinel-dvpnd.exe" service uninstall --instance c1
Remove-Item -LiteralPath "$env:ProgramData\sentinel-dvpn\c1" -Recurse -Force        # settings, log, device key
Remove-Item -LiteralPath "$env:ProgramFiles\Agentic Privacy" -Recurse -Force
if (Test-Path -LiteralPath "$env:LOCALAPPDATA\sentinel-direct") { Remove-Item -LiteralPath "$env:LOCALAPPDATA\sentinel-direct" -Recurse -Force }
# the kit's entry in the machine PATH, every other entry unchanged
$k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
$k.SetValue('Path', ((("" + $k.GetValue('Path', '', 'DoNotExpandEnvironmentNames')) -split ';' | Where-Object { $_ -and $_ -ne "$env:ProgramFiles\Agentic Privacy\bin" }) -join ';'), 'ExpandString')
$k.Close()
# the desktop app uses an adapter of the same name: delete it only when no other instance is installed
if (-not (Get-Service -Name 'sentinel-dvpnd$*')) { & "$env:ProgramFiles\OpenVPN\bin\tapctl.exe" delete "OpenVPN Wintun" }
```

WireGuard, AmneziaWG and OpenVPN stay installed as normal Windows programs; remove them in Settings > Apps if nothing else
uses them.

## Reference

[DIRECT-REFERENCE.md](DIRECT-REFERENCE.md): the output contract, every raw command step by step, the
money rules, every error message with its code and fix, and the upstream gaps.
