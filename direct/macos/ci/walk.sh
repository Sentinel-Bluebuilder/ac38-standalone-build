#!/bin/bash
# ─── direct/macos/ci/walk.sh: the macOS standalone live proof on a GitHub Actions runner (desk-written) ───
#
# Runs ON the runner (macos-15, arm64), from the repo root, as the runner user (passwordless sudo).
# Spends devnet money from the WALK_KEY_MAC wallet: one step at a time, >= 7 s between signing steps.
#
#   KEYFILE=<0600 owner key file>  TO=<close-all address>  EV=<evidence dir>
#   BUNDLE_DIR=<unpacked standalone-darwin-arm64>  or  BUNDLE_URL=<release dir with SHA256SUMS>
#   PROTOCOLS="wireguard amneziawg openvpn v2ray xray hysteria2"   (the first one gets the full walk)
#   MODE=checks | walk (default walk)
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
case $MODE in checks) ;; walk) : "${TO:?TO must be the close-all address}" ;; *) echo "MODE must be checks or walk" >&2; exit 3 ;; esac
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

if [ "$RC" = 0 ] && [ "$MODE" = walk ]; then
  # ─── 2. money ───
  step fund-request 0 sh direct/fund-request.sh
  step fund-device 1 sh direct/fund-device.sh --sol 0.03 --yes

  # ─── 3. the proof run: the first protocol in full, then connect + disconnect for the rest ───
  FIRST=1
  for p in $PROTOCOLS; do
    step "connect-$p" 1 env PROTOCOL="$p" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh --yes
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
  step faults 0 env LOG="$EV/faults.log" sh direct/faults.sh
  # faults.sh restarts the daemon itself; if it stopped part-way, start it again so close-all still has one
  if ! sudo launchctl print system/co.sentinel.direct.sentinel-dvpnd.c1 2>/dev/null | grep -q "state = running"; then
    echo "after faults: the daemon is not running; kickstart" | tee -a "$EV/faults-after.txt" >&2
    sudo launchctl kickstart system/co.sentinel.direct.sentinel-dvpnd.c1 >> "$EV/faults-after.txt" 2>&1 \
      || echo "after faults: kickstart failed (exit $?); close-all will report daemon-unavailable if it needs it" | tee -a "$EV/faults-after.txt" >&2
    sleep 10
  fi

  # ─── 4. close-all: the first run starts the closes and stops with close-wait; wait out the grace ───
  step close-all-1 1 sh direct/close-all.sh --to "$TO" --yes
  t0=$(date +%s); i=2
  while [ "$RC" != 0 ] && [ "$(printf '%s' "$LAST" | jq -r .code 2>/dev/null)" = close-wait ]; do
    [ $(( $(date +%s) - t0 )) -lt "$CLOSE_WAIT_MAX" ] || { echo "close grace not over after $CLOSE_WAIT_MAX s" >&2; break; }
    sleep 600
    step "close-all-$i" 1 sh direct/close-all.sh --to "$TO" --yes; i=$((i + 1))
  done
  # close-all ok = both keys swept: the always() rescue step has nothing to do
  [ "$RC" = 0 ] && : > "$EV/.closed"
  # the close-wait retries are expected non-zero answers, not failures
  if F2=$(jq -s '[.[] | select(.rc != 0) | select(((.name | startswith("close-all-")) and .code == "close-wait") | not)] | length' "$EV/steps.jsonl"); then
    FAILS=$F2
  else
    echo "could not recount failures from steps.jsonl; keeping the raw count $FAILS" >&2
  fi
  step balances-after 0 sh direct/fund-request.sh   # read back: both keys at 0 (it reports not-funded, exit 4: expected)
  [ "$RC" != 4 ] || FAILS=$((FAILS - 1))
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
