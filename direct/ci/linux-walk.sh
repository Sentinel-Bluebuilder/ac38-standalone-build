#!/bin/sh
# ─── direct/ci/linux-walk.sh: the Linux standalone live proof, as one command (spends devnet money) ───
#
# Runs on an installed, funded Linux test box, from the repository root, as the normal user that ran
# `sudo sh direct/install.sh` (its owner key: ~/.sentinel-dvpn/keys/owner.json). One step at a time; every
# signing step is followed by TX_GAP (7) seconds. A failing step is recorded and the run goes on: the
# proof is the evidence, not the exit code alone.
#
#   sh direct/ci/linux-walk.sh                       # MODE=walk: the paid sitting
#   MODE=final TO=<funder address> sh direct/ci/linux-walk.sh   # after the 2 h close wait: everything back, read back 0
#   MODE=dry sh direct/ci/linux-walk.sh              # every step that signs nothing, for real; no --yes anywhere
#
# MODE=walk, in order:
#   0. (BUNDLE_URL or BUNDLE_DIR set: install.sh again from it) · fund-request.sh (must say funded, or nothing runs)
#   1. full walk on the first protocol (default wireguard): connect preview, connect --yes, status,
#      disconnect, refund preview
#   2. faults.sh: it needs the running daemon, and on a fresh wallet the daemon starts only once the first
#      connect has opened the grant, so it runs here, after step 1 (no deposit; two update-grant fees)
#   3. connect --yes + disconnect for each other protocol
#   4. MCP: vpn_agent_status, vpn_up {protocol, max_price, yes}, vpn_status, vpn_down {yes} through
#      mcp/server.js with the direct backend (direct/ci/mcp-call.mjs). vpn_down's refund --yes starts the
#      close of every deposit of this run
# MODE=dry: fund-request (not-funded is expected on an unfunded wallet), the connect preview of every protocol,
#   status (daemon-unavailable is expected before the first grant), refund preview, MCP vpn_agent_status and
#   vpn_up WITHOUT yes (its preview), then the same evidence, key scan and RESULT.md. Nothing is signed.
# MODE=final: refund.sh preview, then close-all.sh --to TO --yes (close-wait = the grace is not over: run again
#   later), then fund-request.sh as the read-back (exit 4 not-funded with both keys at 0 is the expected answer).
#
# Money per connect is fixed, so the wallet ask does not depend on live prices: ESCROW=5000000 (5 tDVPN, the
# first 100 MB block at 50 tDVPN/GB), MAX_PRICE=50 tDVPN/GB, and the grant cap the first connect opens is
# ALLOWANCE=50000000 (50 tDVPN: room for 10 such deposits).
#
# Env: MODE=walk|final, TO (final), EV (default ev/linux-walk-<UTC date>), PROTOCOLS (default the 6, the
#      first gets the full walk), WALK_ESCROW, WALK_ALLOWANCE, WALK_MAX_PRICE, MCP_PROTOCOL (wireguard),
#      MCP_MAX_PRICE (WALK_MAX_PRICE; vpn_up is pinned to step 1's node, so it reuses that open channel), NODE_BIN (node),
#      TX_GAP (7), BUNDLE_URL / BUNDLE_DIR (optional reinstall), REPO_SHA (the commit, when this is an export)
#
# Evidence: $EV/<group>/NN-<name>.{cmd,out,err,rc} with group = setup, <protocol>, faults, mcp or final
#   (the stdout's last line is the step's JSON), $EV/steps.jsonl (one line per step), $EV/ips.jsonl (per
#   connect: before / exit IP, proxy, node), $EV/routes-*.txt, $EV/run.txt and $EV/RESULT.md. No key enters
#   $EV: a scan at the end deletes the evidence and exits 5 if any file holds key bytes.
set -u

MODE=${MODE:-walk}
case $MODE in
  walk|dry) ;;
  final) : "${TO:?MODE=final needs TO=<the funder address close-all sends everything to>}" ;;
  *) echo "MODE must be walk or final (got $MODE)" >&2; exit 3 ;;
esac
[ -f docs/DIRECT-REFERENCE.md ] && [ -f direct/connect.sh ] || { echo "run from the repository root" >&2; exit 3; }
for t in jq curl sudo; do command -v "$t" >/dev/null 2>&1 || { echo "$t not found" >&2; exit 3; }; done
DATE=$(date -u +%Y-%m-%d)
EV=${EV:-ev/linux-walk-$DATE}
PROTOCOLS=${PROTOCOLS:-wireguard amneziawg openvpn v2ray xray hysteria2}
WALK_ESCROW=${WALK_ESCROW:-5000000}
WALK_ALLOWANCE=${WALK_ALLOWANCE:-50000000}
WALK_MAX_PRICE=${WALK_MAX_PRICE:-50}
MCP_PROTOCOL=${MCP_PROTOCOL:-wireguard}
MCP_MAX_PRICE=${MCP_MAX_PRICE:-$WALK_MAX_PRICE}
# the wallet need: one ESCROW deposit per protocol (fund-request's own minimum is a whole GB at today's pick)
set -- $PROTOCOLS; WALK_MIN_DVPN=$((WALK_ESCROW * $#)); set --
NODE_BIN=${NODE_BIN:-node}
TX_GAP=${TX_GAP:-7}
OWNER_KEY=$HOME/.sentinel-dvpn/keys/owner.json
[ -r "$OWNER_KEY" ] || { echo "no owner key at $OWNER_KEY: run sudo sh direct/install.sh first" >&2; exit 3; }

mkdir -p "$EV"
[ "$MODE" = final ] || : > "$EV/steps.jsonl"
touch "$EV/steps.jsonl"
{
  echo "mode=$MODE"
  echo "started=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "repo_sha=${REPO_SHA:-$(git rev-parse HEAD 2>/dev/null || echo 'not a git checkout: pass REPO_SHA')}"
  echo "os=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}") kernel=$(uname -r) arch=$(uname -m)"
  echo "sentinel-dvpnd sha256=$(sha256sum "$(command -v sentinel-dvpnd)" 2>/dev/null | cut -c1-64)"
  echo "sentinel-dvpn sha256=$(sha256sum "$(command -v sentinel-dvpn)" 2>/dev/null | cut -c1-64)"
  echo "escrow=$WALK_ESCROW allowance=$WALK_ALLOWANCE max_price=$WALK_MAX_PRICE protocols=$PROTOCOLS"
} >> "$EV/run.txt"
N=$(wc -l < "$EV/steps.jsonl" | tr -d ' ')
LAST=""; RC=0

# step <group> <name> <signs:0|1> <command...>: run one step, keep everything, never stop the run on a failure
step() {
  st_g=$1; st_name=$2; st_signs=$3; shift 3
  N=$((N + 1))
  mkdir -p "$EV/$st_g"
  st_f=$(printf '%s/%s/%02d-%s' "$EV" "$st_g" "$N" "$st_name")
  printf '%s\n' "$*" > "$st_f.cmd"
  echo "=== $N $st_g/$st_name: $*" >&2
  "$@" > "$st_f.out" 2> "$st_f.err" < /dev/null; RC=$?
  echo "$RC" > "$st_f.rc"
  LAST=$(tail -1 "$st_f.out")
  if ! printf '%s\n' "$LAST" | jq -c --argjson n "$N" --arg g "$st_g" --arg name "$st_name" --argjson rc "$RC" \
      '{n: $n, group: $g, name: $name, rc: $rc, ok: (if type == "object" and has("ok") then .ok elif type == "object" and has("isError") then (.isError | not) else false end), code: .code, money: .money, json: .}' \
      >> "$EV/steps.jsonl" 2>/dev/null; then
    printf '{"n":%s,"group":"%s","name":"%s","rc":%s,"ok":false,"code":"no-json","json":null}\n' "$N" "$st_g" "$st_name" "$RC" >> "$EV/steps.jsonl"
  fi
  echo "    rc=$RC $(printf '%s' "$LAST" | jq -r '"ok=\(.ok) code=\(.code // "") money=\(.money // "")"' 2>/dev/null || echo 'no JSON line')" >&2
  if [ "$st_signs" = 1 ]; then sleep "$TX_GAP"; fi   # devnet rule: >= 7 s between transactions
}
routes() { { echo "## $1"; ip -4 route show 2>&1; ip -4 -brief addr 2>&1; } >> "$EV/routes-$2.txt"; }
# the SHA-256 of the daemon that is running now (not of the file on disk): a step in between can replace it
running_daemon() { for rd_p in $(pgrep -x sentinel-dvpnd); do sudo sha256sum "/proc/$rd_p/exe" | cut -c1-64; done | sort -u | tr '\n' ' ' | sed 's/ $//'; }
connected() {   # <protocol>: the connect line's IPs for the PROOF row
  printf '%s\n' "$LAST" | jq -c --arg p "$1" --arg d "$(running_daemon)" '{protocol: $p, ran: .protocol, beforeIp, exitIp, proxy, nodeIp, node, session, channel, daemon: $d}' \
    >> "$EV/ips.jsonl" 2>/dev/null || echo "{\"protocol\":\"$1\",\"note\":\"no JSON line\"}" >> "$EV/ips.jsonl"
}

if [ "$MODE" = dry ]; then
  # ─── dry: every non-signing step, for real ───
  step setup fund-request 0 env MIN_DVPN="$WALK_MIN_DVPN" sh direct/fund-request.sh
  for p in $PROTOCOLS; do
    step "$p" connect-preview 0 env PROTOCOL="$p" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh
  done
  step setup status 0 sh direct/status.sh
  step setup refund-preview 0 sh direct/refund.sh
  if command -v "$NODE_BIN" >/dev/null 2>&1; then
    step mcp vpn_agent_status 0 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_agent_status '{}'
    step mcp vpn_up-preview 0 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_up \
      "{\"protocol\":\"$MCP_PROTOCOL\",\"max_price\":\"$MCP_MAX_PRICE\"}"
  else
    echo "$NODE_BIN not found: the MCP steps did not run" >&2
    printf '{"n":%s,"group":"mcp","name":"skipped","rc":127,"ok":false,"code":"node-missing","json":null}\n' "$((N + 1))" >> "$EV/steps.jsonl"
    N=$((N + 1))
  fi
elif [ "$MODE" = walk ]; then
  # ─── 0. setup ───
  if [ -n "${BUNDLE_URL:-}" ]; then
    step setup install 0 sudo BUNDLE_URL="$BUNDLE_URL" sh direct/install.sh
  elif [ -n "${BUNDLE_DIR:-}" ]; then
    step setup install 0 sudo BUNDLE_DIR="$BUNDLE_DIR" sh direct/install.sh
  fi
  step setup fund-request 0 env MIN_DVPN="$WALK_MIN_DVPN" sh direct/fund-request.sh
  if [ "$RC" != 0 ]; then
    echo "not funded (or the balances could not be read): no connect runs; see $EV/setup" >&2
  else
    # ─── 1. full walk on the first protocol ───
    FIRST=${PROTOCOLS%% *}
    step "$FIRST" connect-preview 0 env PROTOCOL="$FIRST" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh
    step "$FIRST" connect 1 env PROTOCOL="$FIRST" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh --yes
    if [ "$RC" = 0 ]; then connected "$FIRST"; routes "$FIRST" connected; fi
    # vpn_up later reuses this node's open channel (the MCP server clears ESCROW: a new deposit there is a whole GB)
    FIRST_NODE=$(printf '%s' "$LAST" | jq -r '.node // empty' 2>/dev/null)
    step "$FIRST" status 0 sh direct/status.sh
    step "$FIRST" disconnect 0 sh direct/disconnect.sh
    routes "$FIRST" after
    step "$FIRST" refund-preview 0 sh direct/refund.sh

    # ─── 2. faults (the daemon is up now; no deposit, two update-grant fees) ───
    step faults faults 1 env LOG="$EV/faults/faults.log" sh direct/faults.sh

    # ─── 3. the other protocols: connect + disconnect ───
    for p in ${PROTOCOLS#"$FIRST"}; do
      step "$p" connect 1 env PROTOCOL="$p" ESCROW="$WALK_ESCROW" ALLOWANCE="$WALK_ALLOWANCE" MAX_PRICE="$WALK_MAX_PRICE" sh direct/connect.sh --yes
      if [ "$RC" = 0 ]; then connected "$p"; routes "$p" connected; fi
      step "$p" disconnect 0 sh direct/disconnect.sh
      routes "$p" after
    done

    # ─── 4. MCP through the scripts (direct backend) ───
    if [ -z "${FIRST_NODE:-}" ]; then
      # no node from step 1: an unpinned vpn_up would pay a whole-GB deposit (the server clears ESCROW), so none runs
      echo "step 1 recorded no node: the MCP cell did not run (nothing paid)" >&2
      printf '{"n":%s,"group":"mcp","name":"skipped","rc":1,"ok":false,"code":"no-first-node","json":null}\n' "$((N + 1))" >> "$EV/steps.jsonl"
      N=$((N + 1))
    elif command -v "$NODE_BIN" >/dev/null 2>&1; then
      step mcp vpn_agent_status 0 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_agent_status '{}'
      step mcp vpn_up 1 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_up \
        "{\"protocol\":\"$MCP_PROTOCOL\",\"node\":\"$FIRST_NODE\",\"max_price\":\"$MCP_MAX_PRICE\",\"yes\":true}"
      step mcp vpn_status 0 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_status '{}'
      step mcp vpn_down 1 env AGENTIC_PRIVACY_BACKEND=direct "$NODE_BIN" direct/ci/mcp-call.mjs vpn_down '{"yes":true}'
    else
      echo "$NODE_BIN not found: the MCP cell did not run" >&2
      printf '{"n":%s,"group":"mcp","name":"skipped","rc":127,"ok":false,"code":"node-missing","json":null}\n' "$((N + 1))" >> "$EV/steps.jsonl"
      N=$((N + 1))
    fi
  fi
else
  # ─── final: the closes are over (or close-all says close-wait); everything back to TO, read back 0 ───
  step final refund-preview 0 sh direct/refund.sh
  step final close-all 1 sh direct/close-all.sh --to "$TO" --yes
  [ "$RC" = 0 ] || echo "close-all did not finish (close-wait = the grace is not over yet: run MODE=final again later)" >&2
  step final read-back 0 sh direct/fund-request.sh   # exit 4 not-funded with both keys at 0 is the expected answer
fi

# ─── key scan: no evidence file may hold key bytes (the owner key, and the daemon's device key read with sudo) ───
scan_key() {   # <key file text>: found = 0
  sk=$(printf '%s' "$1" | tr -d ' \n')
  [ -n "$sk" ] || return 1
  grep -rqF -- "$(printf '%s' "$sk" | cut -c1-40)" "$EV" 2>/dev/null
}
FOUND=0
scan_key "$(cat "$OWNER_KEY")" && FOUND=1
for dk in $(sudo sh -c 'ls /var/lib/sentinel-dvpn/*/keys/*.json 2>/dev/null'); do
  scan_key "$(sudo cat "$dk")" && FOUND=1
done
if [ "$FOUND" = 1 ]; then
  echo "KEY MATERIAL FOUND IN THE EVIDENCE: deleting $EV" >&2
  rm -rf "$EV"
  exit 5
fi

# ─── summary ───
# a non-zero answer that is the expected one: a preview (2), close-wait in final, not-funded at the read-back
EXPECTED='(.rc == 2 and (.json.needsConfirm == true)) or (.name == "read-back" and .rc == 4) or (.group == "final" and .code == "close-wait")'
# dry on an unfunded wallet: not-funded, and no daemon before the first grant, are the expected answers
[ "$MODE" != dry ] || EXPECTED="$EXPECTED"' or ((.name == "fund-request" or .name == "vpn_agent_status") and .code == "not-funded") or (.name == "status" and .code == "daemon-unavailable")'
FAILS=$(jq -s "[.[] | select(.rc != 0) | select(($EXPECTED) | not)] | length" "$EV/steps.jsonl") || {
  echo "could not count the failed steps from $EV/steps.jsonl" >&2; FAILS=unknown; }
{
  echo "# Linux standalone live proof ($MODE), $DATE"
  echo
  sed 's/^/    /' "$EV/run.txt"
  echo
  echo '| # | group | step | rc | ok | code | money |'
  echo '|---|---|---|---|---|---|---|'
  jq -r '"| \(.n) | \(.group) | \(.name) | \(.rc) | \(.ok) | \(.code // "") | \(.money // "") |"' "$EV/steps.jsonl"
  echo
  [ -f "$EV/ips.jsonl" ] && { echo '## Exit IPs'; echo; echo '| protocol | ran | before | exit | proxy | node |'; echo '|---|---|---|---|---|---|'
    jq -r '"| \(.protocol) | \(.ran // "") | \(.beforeIp // "") | \(.exitIp // "") | \(.proxy // "") | \(.node // "") |"' "$EV/ips.jsonl"; echo; }
  [ -f "$EV/faults/faults.log" ] && { echo "faults.sh: $(grep -c '| PASS' "$EV/faults/faults.log") PASS lines, $(grep -c '| FAIL' "$EV/faults/faults.log") FAIL lines"; echo; }
  echo "failed steps (expected non-zero answers excluded): $FAILS"
} > "$EV/RESULT.md"
cat "$EV/RESULT.md" >&2
[ "$FAILS" = 0 ]
