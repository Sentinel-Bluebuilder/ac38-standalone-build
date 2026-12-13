#!/bin/bash
# ─── direct/macos/ci/walk.sh: the macOS standalone live proof on a GitHub Actions runner (desk-written) ───
#
# Runs ON the runner (macos-15, arm64), from the repo root, as the runner user (passwordless sudo).
# Spends devnet money from the WALK_KEY_MAC wallet: one step at a time, >= 7 s between signing steps.
#
#   KEYFILE=<0600 owner key file>  TO=<close-all address>  EV=<evidence dir>
#   BUNDLE_DIR=<unpacked standalone-darwin-arm64>  or  BUNDLE_URL=<release dir with SHA256SUMS>
#   PROTOCOLS="wireguard amneziawg openvpn v2ray xray hysteria2"   (the first one gets the full walk)
#   MODE=checks | walk | close (default walk). close: install with the owner key, then close-all through the grace
#     (recovers a walk that stopped with deposits open; refund.sh signs with the owner key, so a new device is fine)
#   NODE=<node address>   pin every connect to one node (a single-cell re-run), else the cheapest under the cap
#   RPC_URL=<devnet RPC>  optional (a secret): the daemon config [rpc] url/ws_url and, through lib.sh, the CLI.
#     Unset: the public devnet RPC, with the retries below. Its value is never written to $EV.
#   CLOSE_WAIT_MAX=9000 s for the 2 h close grace
#
# Two jobs, so the long (billed) runner does only the money walk:
#   MODE=checks (short, signs nothing): install → install state. faults.sh is NOT here: it needs a running daemon,
#     and on macOS the daemon starts only once the grant exists (connect.sh), which needs the funded wallet.
#   MODE=walk   (long): install → fund-request → fund-device
#     → full walk on the first protocol (connect, status, disconnect)
#     → connect + disconnect on each other protocol
#     → faults.sh (no money: the daemon runs and the grant still exists)
#     → close-all (it starts the channel closes, then stops with close-wait) → wait out the grace
#     → close-all again until ok ($EV/.closed) → read back 0.
#   No $EV/.closed at the end: the workflow's always() step runs rescue-device.sh (device SOL → owner key).
# Every step: $EV/<NN>-<name>.{cmd,out,err,rc}. .out is the stdout (its last line is the step's JSON).
#   $EV/steps.jsonl has one line per step: {n,name,rc,ok,code,money,json}. $EV/RESULT.md is the table.
# The key never enters $EV: the scan at the end deletes the evidence and fails if any file holds key bytes.
# bash 3.2 safe.
set -u

: "${KEYFILE:?KEYFILE must name the 0600 owner key file}"
MODE=${MODE:-walk}
case $MODE in checks) ;; walk|close) : "${TO:?TO must be the close-all address}" ;; *) echo "MODE must be checks, walk or close" >&2; exit 3 ;; esac
EV=${EV:-evidence}
PROTOCOLS=${PROTOCOLS:-wireguard amneziawg openvpn v2ray xray hysteria2}
CLOSE_WAIT_MAX=${CLOSE_WAIT_MAX:-9000}
TX_GAP=${TX_GAP:-7}
# money per session, fixed so the wallet ask does not depend on live prices (as the Windows lane): one 10 tDVPN
# deposit (a 100 MB block up to 100 tDVPN/GB, connect.sh's MIN_ESCROW rule), nodes capped at 100 tDVPN/GB
# (connect.sh still takes the cheapest under it), grant cap 100 tDVPN for all 6 sessions. Base units (6 decimals).
WALK_ESCROW=${WALK_ESCROW:-10000000}
WALK_ALLOWANCE=${WALK_ALLOWANCE:-100000000}
WALK_MAX_PRICE=${WALK_MAX_PRICE:-100}
# seconds for the daemon's socket: the scripts' own default, so a longer wait here cannot hide a late socket
WALK_DAEMON_WAIT=${WALK_DAEMON_WAIT:-30}
[ -n "${BUNDLE_DIR:-}${BUNDLE_URL:-}" ] || { echo "set BUNDLE_DIR or BUNDLE_URL" >&2; exit 3; }
[ "$(stat -f %Lp "$KEYFILE")" = 600 ] || { echo "KEYFILE must be mode 600" >&2; exit 3; }
mkdir -p "$EV"; : > "$EV/steps.jsonl"; rm -f "$EV/.closed"
{ echo "mode=$MODE"; echo "repo_sha=$(git rev-parse HEAD 2>/dev/null || echo unknown)"; echo "macos=$(sw_vers -productVersion) $(uname -m)"; } > "$EV/run.txt"
N=0
FAILS=0

# step <name> <signs:0|1> <command...>: run one script, keep everything, never stop the proof run on a failure
step() {
  local name=$1 signs=$2 f rc last ok code money
  shift 2
  N=$((N + 1)); f=$(printf '%s/%02d-%s' "$EV" "$N" "$name")
  printf '%s\n' "$*" > "$f.cmd"
  echo "=== $N $name: $*" >&2
  "$@" > "$f.out" 2> "$f.err" < /dev/null; rc=$?
  echo "$rc" > "$f.rc"
  last=$(tail -1 "$f.out")
  ok=$(printf '%s' "$last" | jq -r '.ok // false' 2>/dev/null) || ok=false
  code=$(printf '%s' "$last" | jq -r '.code // ""' 2>/dev/null) || code=""
  money=$(printf '%s' "$last" | jq -r '.money // ""' 2>/dev/null) || money=""
  printf '%s\n' "$last" | jq -c --arg n "$N" --arg name "$name" --arg rc "$rc" \
    '{n: ($n | tonumber), name: $name, rc: ($rc | tonumber), ok: .ok, code: .code, money: .money, json: .}' >> "$EV/steps.jsonl" 2>/dev/null \
    || printf '{"n":%s,"name":"%s","rc":%s,"ok":false,"code":"no-json","json":null}\n' "$N" "$name" "$rc" >> "$EV/steps.jsonl"
  echo "    rc=$rc ok=$ok code=$code money=$money" >&2
  [ "$rc" = 0 ] || FAILS=$((FAILS + 1))
  [ "$signs" = 0 ] || sleep "$TX_GAP"   # devnet rule: >= 7 s between transactions
  LAST=$last; RC=$rc
}

# ─── 1. install (sudo keeps only the variables named after it) ───
if [ -n "${BUNDLE_DIR:-}" ]; then
  step install 0 sudo KEYFILE="$KEYFILE" BUNDLE_DIR="$BUNDLE_DIR" sh direct/install.sh
else
  step install 0 sudo KEYFILE="$KEYFILE" BUNDLE_URL="$BUNDLE_URL" sh direct/install.sh
fi
[ "$RC" = 0 ] || { echo "install failed: nothing else can run (see $EV)" >&2; }
# what the install left on disk, for the PROOF row (no key material: paths, modes, owners, hashes)
{
  echo '## /Library/SentinelDirect'; ls -lR /Library/SentinelDirect 2>&1 | head -80
  echo '## plist'; sudo plutil -p /Library/LaunchDaemons/co.sentinel.direct.sentinel-dvpnd.c1.plist 2>&1
  echo '## launchd'; sudo launchctl print system/co.sentinel.direct.sentinel-dvpnd.c1 2>&1 | head -20
  echo '## config kill_switch'; sudo grep '^kill_switch' "/Library/Application Support/sentinel-dvpn/c1/config.toml" 2>&1
} > "$EV/install-state.txt" 2>&1

# ─── 1a. the installed daemon and CLI must stay the bundle's: checked before every cell and after faults.sh ───
# WANT_SUMS: the two lines of the bundle's own SHA256SUMS. With BUNDLE_URL the install used the release; the same
# archive is fetched once more here, checked against the release's SHA256SUMS and unpacked into REF_DIR, for these
# hashes and for the faults.sh cases that reinstall (they need an unpacked bundle). No REF_DIR = the run fails.
WANT_SUMS=${RUNNER_TEMP:-/tmp}/daemon-want.txt
REF_DIR=${BUNDLE_DIR:-}; SUMS_FROM="the bundle's SHA256SUMS"
fetch_ref() {
  local d=${RUNNER_TEMP:-/tmp}/bundle-ref a=standalone-darwin-arm64.tar.gz
  rm -rf "$d"; mkdir -p "$d/b" && curl -fsSL --retry 3 -o "$d/SHA256SUMS" "$BUNDLE_URL/SHA256SUMS" && curl -fsSL --retry 3 -o "$d/$a" "$BUNDLE_URL/$a" \
    && grep -E "^[0-9a-f]{64} [ *]?$a\$" "$d/SHA256SUMS" > "$d/a.sum" && ( cd "$d" && shasum -a 256 -c a.sum ) >&2 \
    && tar -xzf "$d/$a" -C "$d/b" && rm -f "$d/$a" && ( cd "$d/b" && shasum -a 256 -c SHA256SUMS ) >&2 || return 1
  cp "$d/a.sum" "$EV/bundle-archive.sha256"; REF_DIR=$d/b
}
if [ -z "$REF_DIR" ]; then
  SUMS_FROM="the release archive's SHA256SUMS ($BUNDLE_URL)"
  fetch_ref || echo "could not fetch and check $BUNDLE_URL again: no hashes to compare with, so no cell will run" | tee "$EV/.probe-missing" "$EV/unexpected.txt" >&2
fi
grep -E '^[0-9a-f]{64} [ *]?bin/sentinel-dvpnd?$' "${REF_DIR:-/nonexistent}/SHA256SUMS" | sed 's# [ *]*bin/#  #' > "$WANT_SUMS"
{ echo "## want, from $SUMS_FROM"; cat "$WANT_SUMS"; } > "$EV/daemon-sha256.txt"
# same_daemon <when>: exit 1 when either file differs from the bundle's, or when there is nothing to compare with
same_daemon() {
  local rc=0
  echo "## $1 $(date -u +%H:%M:%SZ)" >> "$EV/daemon-sha256.txt"
  [ "$(grep -c . "$WANT_SUMS")" = 2 ] && ( cd /Library/SentinelDirect/bin && shasum -a 256 sentinel-dvpnd sentinel-dvpn && shasum -a 256 -c "$WANT_SUMS" ) >> "$EV/daemon-sha256.txt" 2>&1 || rc=1
  if [ $rc = 0 ]; then echo '{"ok":true,"step":"same-daemon"}'; else echo '{"ok":false,"step":"same-daemon","code":"daemon-replaced","money":"none"}'; fi
  return $rc
}

# ─── 1b. RPC: a private RPC_URL goes into the daemon's config (the daemon reads [rpc] url/ws_url, not the env) ───
HOME_C1="/Library/Application Support/sentinel-dvpn/c1"
CFG="$HOME_C1/config.toml"
# set_rpc <http url> <ws url>: rewrites the two lines in place (owner and mode of the file stay)
set_rpc() {
  local t rc=0
  t=$(mktemp "${RUNNER_TEMP:-/tmp}/cfg.XXXXXX")
  sudo cat "$CFG" | U="$1" W="$2" awk '
    /^\[/ { s = ($0 == "[rpc]") }
    s && /^url[ \t]*=/    { print "url = \x27" ENVIRON["U"] "\x27"; nu++; next }
    s && /^ws_url[ \t]*=/ { print "ws_url = \x27" ENVIRON["W"] "\x27"; nw++; next }
    { print }
    END { if (nu != 1 || nw != 1) exit 1 }' > "$t" && sudo cp "$t" "$CFG" || rc=1
  rm -P "$t" 2>/dev/null || rm -f "$t"
  return $rc
}
if [ "$RC" = 0 ] && [ -n "${RPC_URL:-}" ]; then
  if set_rpc "$RPC_URL" "ws${RPC_URL#http}"; then
    echo "rpc: the daemon config uses the RPC_URL secret (value not recorded)" | tee -a "$EV/rpc.txt" >&2
  else
    echo "rpc: could not set [rpc] url/ws_url in the daemon config; the daemon stays on the public RPC" | tee -a "$EV/rpc.txt" >&2
  fi
else
  echo "rpc: public devnet RPC (no RPC_URL secret)" >> "$EV/rpc.txt"
fi

SVC=system/co.sentinel.direct.sentinel-dvpnd.c1
SVC_LOG=/Library/Logs/SentinelDirect/dvpnd-c1.log
# daemon_state <name>: what launchd and the daemon's own log say now (the runner, and the log, are gone after the job)
daemon_state() {
  {
    echo "## launchd"; sudo launchctl print "$SVC" 2>&1 | grep -E 'state =|last exit|runs =|pid =|Could not find'
    echo "## socket"; sudo ls -l "/Library/Application Support/sentinel-dvpn/c1/daemon.sock" 2>&1
    echo "## config"; sudo ls -l "/Library/Application Support/sentinel-dvpn/c1/config.toml" 2>&1
    echo "## log (last 120 lines)"; sudo tail -n 120 "$SVC_LOG" 2>&1
  } > "$EV/daemon-$1.txt"
}

# a failed try that a later try of the same step replaced does not count: its number goes here
SUPERSEDED=" "

# ─── checks: a full daemon start without money ───
# The daemon passes its grant check when the configured owner is its own key, so here (throwaway runner, after the
# install proof) client.toml's owner becomes the device address. Then it must get past the websocket check and open
# its socket, as it must after a real grant. Signs nothing. Runs on the run's RPC, then on the public one.
# probe_start <name>: (re)start, wait up to 60 s for the socket, record. A step, so a failure fails the job.
probe_start() {
  local i=0
  sudo launchctl bootout "$SVC" >/dev/null 2>&1 && sleep 3
  sudo rm -f "$SVC_LOG"
  sudo launchctl bootstrap system /Library/LaunchDaemons/co.sentinel.direct.sentinel-dvpnd.c1.plist >&2 || echo "bootstrap failed" >&2
  while [ $i -lt 60 ] && ! sudo test -S "$HOME_C1/daemon.sock"; do sleep 1; i=$((i + 1)); done
  daemon_state "$1"
  if sudo test -S "$HOME_C1/daemon.sock"; then echo "{\"ok\":true,\"step\":\"$1\",\"seconds\":$i}"; return 0; fi
  echo "{\"ok\":false,\"step\":\"$1\",\"code\":\"daemon-unavailable\",\"money\":\"none\"}"; return 1
}
if [ "$RC" = 0 ] && [ "$MODE" = checks ]; then
  # a paid run's order: user-level looks into the instance folder start right after the install added the user to the
  # group. macOS caches a "not a member" answer, so an early look may keep failing long after the install.
  INST=$LAST
  ( i=0; was=""
    while [ $i -le 400 ]; do
      now=no; [ ! -r "$HOME_C1" ] || now=yes
      [ "$now" = "$was" ] || echo "t=$i s after install: user can read the instance folder: $now"
      was=$now; sleep 5; i=$((i + 5))
    done ) > "$EV/folder-view.txt" 2>&1 &
  VIEW=$!
  # expect <name> <rc> <code or -> <command...>: a step whose exit code (and code) is known beforehand; else the run fails
  expect() {
    local n=$1 wr=$2 wc=$3 c; shift 3
    step "$n" 0 "$@"
    c=$(printf '%s' "$LAST" | jq -r '.code // "-"' 2>/dev/null) || c="?"
    if [ "$RC" = "$wr" ] && [ "$c" = "$wc" ]; then SUPERSEDED="$SUPERSEDED$N "
    else echo "$n: exit $RC code $c, expected exit $wr code $wc" | tee -a "$EV/.probe-missing" "$EV/unexpected.txt" >&2; fi
  }
  # kill switch: set on, a rerun without KILL_SWITCH keeps it, then off again (the daemon is not running: nothing is blocked)
  reinstall() { sudo KEYFILE="$KEYFILE" ${BUNDLE_DIR:+BUNDLE_DIR="$BUNDLE_DIR"} ${BUNDLE_URL:+BUNDLE_URL="$BUNDLE_URL"} "$@" sh direct/install.sh; }
  ks_is() { sudo grep "^kill_switch = '$1'" "$CFG" >> "$EV/kill-switch.txt" 2>&1 || { echo "kill_switch is not $1 after $2" | tee -a "$EV/.probe-missing" "$EV/unexpected.txt" >&2; }; }
  expect reinstall-ks-on 0 - reinstall KILL_SWITCH=on; ks_is on "KILL_SWITCH=on"
  expect reinstall-ks-kept 0 - reinstall; ks_is on "a rerun without KILL_SWITCH"
  expect reinstall-ks-off 0 - reinstall KILL_SWITCH=off; ks_is off "KILL_SWITCH=off"
  # the normal preview (no --yes, signs nothing): it must get past the owner check and print its plan, exit 2
  LAST=$INST
  expect connect-preview 2 - env ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh
  step fund-request-preview 0 sh direct/fund-request.sh   # read-only, as the second step of a paid run (exit 4 = not funded, fine)
  SUPERSEDED="$SUPERSEDED$N "; LAST=$INST
  DEV_ADDR=$(printf '%s' "$LAST" | jq -r '.device // empty')
  OWN_ADDR=$(printf '%s' "$LAST" | jq -r '.owner // empty')
  OWN_FILE=$(sudo grep -rlE --include='*.toml' "^owner[ ]*=[ ]*['\"]$OWN_ADDR" "$HOME_C1" 2>/dev/null | head -1)   # root reads the folder, not a glob of ours
  if [ -n "$DEV_ADDR" ] && [ -n "$OWN_ADDR" ] && [ -n "$OWN_FILE" ]; then
    echo "probe: owner -> device key in $OWN_FILE" | tee -a "$EV/rpc.txt" >&2
    sudo sed -i '' "s/^\(owner[ ]*=[ ]*['\"]\)$OWN_ADDR/\1$DEV_ADDR/" "$OWN_FILE"
    # the control: the config now names another owner than the key here, so both must refuse
    expect connect-other-owner 1 wrong-account sh direct/connect.sh
    expect install-other-owner 1 wrong-account reinstall
    [ -z "${RPC_URL:-}" ] || step daemon-start-private-rpc 0 probe_start daemon-start-private-rpc
    # what the scripts' own test sees: [ -S socket ] as this user, against root's view, until they agree (max 240 s).
    # The folder is root:sentinel-dvpn, so the user's view depends on when macOS applies the new group membership
    {
      sudo ls -lde "/Library/Application Support/sentinel-dvpn" "$HOME_C1" "$HOME_C1/daemon.sock"; id
      i=0; while [ $i -le 240 ]; do
        u=no; [ ! -S "$HOME_C1/daemon.sock" ] || u=yes; w=no; [ ! -w "$HOME_C1/daemon.sock" ] || w=yes
        r=no; ! sudo test -S "$HOME_C1/daemon.sock" || r=yes
        echo "t=$i s since the first look: root sees the socket: $r; user sees it: $u; user can write it: $w; member: $(dseditgroup -o checkmember -m "$(id -un)" sentinel-dvpn 2>&1 | head -1)"
        [ "$u$w" != yesyes ] || break
        sleep 10; i=$((i + 10))
      done
      id
    } > "$EV/socket-view.txt" 2>&1
    set_rpc https://api.devnet.solana.com wss://api.devnet.solana.com || echo "probe: could not set the public RPC" | tee -a "$EV/rpc.txt" >&2
    step daemon-start-public-rpc 0 probe_start daemon-start-public-rpc
    wait "$VIEW"
    # faults' key-mode-644 on an empty owner: MIN_DVPN=1 must say not-funded, MIN_DVPN=0 must pass; both must warn
    chmod 644 "$HOME/.sentinel-dvpn/keys/owner.json"
    for m in 1 0; do
      step "key-mode-644-min$m" 0 env MIN_DVPN=$m MIN_OWNER_SOL=0 MIN_DEVICE_SOL=0 sh direct/fund-request.sh
      grep -q 'readable by other users' "$EV/$(printf '%02d' "$N")-key-mode-644-min$m.err" || { echo "key-mode-644-min$m: no warning" | tee "$EV/.probe-missing" >&2; }
      if [ $m = 1 ]; then [ "$RC" != 4 ] || SUPERSEDED="$SUPERSEDED$N "; fi
    done
    chmod 600 "$HOME/.sentinel-dvpn/keys/owner.json"
    # back to this key's owner (the running daemon keeps what it read), then connect.sh killed around a 429
    sudo sed -i '' "s/^\(owner[ ]*=[ ]*['\"]\)$DEV_ADDR/\1$OWN_ADDR/" "$OWN_FILE"
    step kill-test 0 env EV="$EV" DEVICE="$DEV_ADDR" bash direct/macos/ci/kill-test.sh
    step tunnel-test 0 env EV="$EV" DEVICE="$DEV_ADDR" bash direct/macos/ci/tunnel-test.sh
    step same-daemon 0 same_daemon "checks"
    # negative control: one changed byte in a wanted hash must be refused
    cp "$WANT_SUMS" "$WANT_SUMS.ok"; sed '1s/^.\{8\}/00000000/' "$WANT_SUMS.ok" > "$WANT_SUMS"
    if same_daemon "negative control (must say FAILED)" > /dev/null; then echo "same_daemon passed a wrong hash" | tee "$EV/.probe-missing" >&2; fi
    cp "$WANT_SUMS.ok" "$WANT_SUMS"
    step uninstall 0 bash direct/macos/ci/uninstall-test.sh   # last: the documented uninstall commands, checked
  else
    echo "probe: no owner line found for $OWN_ADDR; the daemon start was NOT checked" | tee -a "$EV/rpc.txt" >&2
    FAILS=$((FAILS + 1)); : > "$EV/.probe-missing"
  fi
fi

transient() { case $1 in rpc-busy|rpc-unavailable) return 0 ;; esac; return 1; }

# connect_cell <protocol>: up to 3 tries, only on an RPC refusal or a daemon that did not start, with money none (nothing open)
connect_cell() {
  local p=$1 t=1 c m
  while :; do
    step "connect-$p$([ $t = 1 ] || echo "-try$t")" 1 env DAEMON_WAIT="$WALK_DAEMON_WAIT" PROTOCOL="$p" NODE="${NODE:-}" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh --yes
    [ "$RC" != 0 ] || return 0
    daemon_state "connect-$p-$t"
    c=$(printf '%s' "$LAST" | jq -r '.code // ""' 2>/dev/null) || c=""
    m=$(printf '%s' "$LAST" | jq -r '.money // ""' 2>/dev/null) || m=""
    { transient "$c" || [ "$c" = daemon-unavailable ]; } && [ "$m" = none ] && [ $t -lt 3 ] || return 0
    SUPERSEDED="$SUPERSEDED$N "
    echo "connect-$p: $c with money none; try $((t + 1)) in $((t * 60)) s" >&2
    sleep $((t * 60)); t=$((t + 1))
  done
}

# close_out: close-all until ok. close-wait = a close is in its 2 h grace (wait 10 min); an RPC refusal = wait 1 min
# (at most 15 in a row). Every earlier try is superseded by the last one.
close_out() {
  local i=1 busy=0 c w t0
  t0=$(date +%s)
  while :; do
    step "close-all-$i" 1 sh direct/close-all.sh --to "$TO" --yes
    [ "$RC" != 0 ] || break
    c=$(printf '%s' "$LAST" | jq -r '.code // ""' 2>/dev/null) || c=""
    case $c in
      close-wait) w=600; busy=0 ;;
      rpc-busy|rpc-unavailable) busy=$((busy + 1)); w=60; [ $busy -le 15 ] || { echo "close-all: $busy RPC refusals in a row; stopping" >&2; break; } ;;
      *) echo "close-all: $c is not a wait; stopping (see the step's next)" >&2; break ;;
    esac
    [ $(( $(date +%s) - t0 )) -lt "$CLOSE_WAIT_MAX" ] || { echo "close-all: not done after $CLOSE_WAIT_MAX s" >&2; break; }
    SUPERSEDED="$SUPERSEDED$N "
    sleep "$w"; i=$((i + 1))
  done
  # close-all ok = both keys swept: the always() rescue step has nothing to do
  [ "$RC" = 0 ] && : > "$EV/.closed"
}

if [ "$RC" = 0 ] && [ "$MODE" = walk ]; then
  # ─── 2. money ───
  step fund-request 0 sh direct/fund-request.sh
  step fund-device 1 sh direct/fund-device.sh --sol 0.03 --yes

  # ─── 3. the proof run: the first protocol in full, then connect + disconnect for the rest ───
  FIRST=1
  KEEP=0
  for p in $PROTOCOLS; do
    step "same-daemon-$p" 0 same_daemon "before $p"
    [ "$RC" = 0 ] || { echo "the installed daemon is not the bundle's: no more cells, straight to close-all" | tee "$EV/stopped-early.txt" >&2; break; }
    connect_cell "$p"
    if [ "$FIRST" = 1 ] && [ "$RC" != 0 ] && [ "$(printf '%s' "$LAST" | jq -r '.money // ""' 2>/dev/null)" = none ]; then
      # a sweep now would only empty the wallet a retry needs. The rescue step returns the device SOL to the owner
      echo "the first cell failed before any deposit: stopping; no close-all, the owner wallet keeps its funds" | tee "$EV/stopped-early.txt" >&2
      KEEP=1; break
    fi
    if [ "$RC" = 0 ]; then
      printf '%s\n' "$LAST" | jq -c --arg p "$p" '{protocol: $p, beforeIp, exitIp, proxy, nodeIp, node, session, channel}' >> "$EV/ips.jsonl" 2>/dev/null \
        || echo "{\"protocol\":\"$p\",\"note\":\"no JSON\"}" >> "$EV/ips.jsonl"
      { echo "## $p"; netstat -rn -f inet 2>&1 | head -30; } >> "$EV/routes-connected.txt"
      [ "$FIRST" = 1 ] && step "status-$p" 0 sh direct/status.sh
    fi
    step "disconnect-$p" 0 sh direct/disconnect.sh
    { echo "## after $p"; netstat -rn -f inet 2>&1 | head -30; } >> "$EV/routes-after.txt"
    FIRST=0
  done

  # ─── 3b. faults.sh (no money; it stops, restarts and reinstalls the daemon): only now is a daemon running ───
  [ "$KEEP" = 1 ] || step faults 0 env ESCROW=5000000 LOG="$EV/faults.log" BUNDLE_DIR="$REF_DIR" sh direct/faults.sh
  [ "$KEEP" = 1 ] || step same-daemon-after-faults 0 same_daemon "after faults"
  # faults.sh restarts the daemon itself; if it stopped part-way, start it again so close-all still has one
  if [ "$KEEP" = 0 ] && ! sudo launchctl print system/co.sentinel.direct.sentinel-dvpnd.c1 2>/dev/null | grep -q "state = running"; then
    echo "after faults: the daemon is not running; kickstart" | tee -a "$EV/faults-after.txt" >&2
    sudo launchctl kickstart system/co.sentinel.direct.sentinel-dvpnd.c1 >> "$EV/faults-after.txt" 2>&1 \
      || echo "after faults: kickstart failed (exit $?); close-all will report daemon-unavailable if it needs it" | tee -a "$EV/faults-after.txt" >&2
    sleep 10
  fi
fi

INSTALL_RC=$(sed -n 1p "$EV/01-install.rc" 2>/dev/null); INSTALL_RC=${INSTALL_RC:-1}
if [ "$INSTALL_RC" = 0 ] && [ "$MODE" != checks ] && [ "${KEEP:-0}" = 0 ]; then
  # ─── 4. close-all through the 2 h grace (walk: after the cells; close: straight after install) ───
  close_out
  # ─── 5. read back: both keys at 0 (fund-request reports not-funded, exit 4: expected) ───
  step balances-after 0 sh direct/fund-request.sh
  [ "$RC" != 4 ] || SUPERSEDED="$SUPERSEDED$N "
fi
# failures = non-zero steps that no later try replaced (and not the expected exit 4 of the read-back)
if F2=$(jq -s --arg sup "$SUPERSEDED" '[.[] | select(.rc != 0) | select((" " + (.n | tostring) + " ") as $k | $sup | contains($k) | not)] | length' "$EV/steps.jsonl"); then
  FAILS=$F2
  [ ! -f "$EV/.probe-missing" ] || FAILS=$((FAILS + 1))
else
  echo "could not recount failures from steps.jsonl; keeping the raw count $FAILS" >&2
fi

# ─── 6. key scan: no file in $EV may hold key bytes (the JSON array's first numbers, or the file itself) ───
PROBE=$(head -c 40 "$KEYFILE" | tr -d ' \n')
if grep -rqF -- "$PROBE" "$EV" 2>/dev/null || grep -rqF -- "$(tr -d ' \n' < "$KEYFILE")" "$EV" 2>/dev/null; then
  echo "KEY MATERIAL FOUND IN EVIDENCE: deleting the evidence, failing the run" >&2
  rm -rf "$EV"; exit 5
fi

# ─── 7. summary ───
{
  echo '| # | step | rc | ok | code | money |'
  echo '|---|---|---|---|---|---|'
  jq -r '"| \(.n) | \(.name) | \(.rc) | \(.ok) | \(.code // "") | \(.money // "") |"' "$EV/steps.jsonl"
} > "$EV/RESULT.md"
cat "$EV/RESULT.md" >&2
echo "failed steps: $FAILS" >&2
[ "$FAILS" = 0 ]
