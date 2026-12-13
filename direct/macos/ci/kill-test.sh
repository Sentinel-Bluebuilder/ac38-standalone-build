#!/bin/bash
# ─── direct/macos/ci/kill-test.sh: connect.sh killed around a 429 on client start. No money: the CLI is a shim ───
#   no-channel-term   no open channel: the 429 starts the 30 s wait; TERM in it must end interrupted, with NO second start
#   no-channel-wait   the control: the same without TERM: two starts, then rpc-busy
#   open-channel      an open channel: no wait and no second start, rpc-busy at once (nothing left to send TERM to)
# The shim lets only reads through to the real CLI; a command that could sign is logged and refused.
# Needs: an install with a running daemon whose config names this owner. EV = where the output goes.
set -uo pipefail
: "${EV:?}" "${DEVICE:?the device address, from the install JSON}"
SOCK="/Library/Application Support/sentinel-dvpn/c1/daemon.sock"
[ -w "$SOCK" ] || { echo "the socket is not writable: connect would use sudo and skip the shim" >&2; exit 1; }
REAL=$(command -v sentinel-dvpn); D=$(mktemp -d); BAD=0
mkdir "$D/bin"
cat > "$D/bin/sentinel-dvpn" <<SH
#!/bin/sh
case "\$*" in
  *"client start"*) echo "\$(date +%s) \$*" >> "\$KT_STARTS"
    printf 'error: searching accounts: (*jsonrpc.RPCError)(0x30)({\n Code: (int) 429,\n Message: (string) "Connection rate limits exceeded"\n})\n' >&2; exit 1 ;;
  "grant search"*) echo '[{"address":"KillTestGrant"}]' ;;
  "grant show"*) echo '{"value":{"allowance":100000000}}' ;;
  "channel search"*) echo "\$KT_CHANNELS" ;;
  "user search"*) echo '[]' ;;
  "key show"*|"node search"*|"node show"*|"wallet balance"*|"client sessions"*|*"client"*"sessions"*|version*) exec "$REAL" "\$@" ;;
  *) echo "\$*" >> "$D/refused"; echo "error: kill-test shim: refused: \$*" >&2; exit 97 ;;
esac
SH
chmod +x "$D/bin/sentinel-dvpn"; : > "$D/refused"
OPEN="[{\"address\":\"KillTestChannel\",\"value\":{\"status\":0,\"voucher_signer\":\"$DEVICE\"}}]"

# run <case> <channels json> <term?> <want code> <want money> <want starts> <want wait lines>
run() {
  local c=$1 f=$EV/kill-$1 rc t0 t1="" i=0 code money st wl why=""
  : > "$f.starts"; : > "$f.err"; t0=$(date +%s)
  env PATH="$D/bin:$PATH" KT_STARTS="$f.starts" KT_CHANNELS="$2" ESCROW=5000000 MAX_PRICE=500 sh direct/connect.sh --yes > "$f.out" 2> "$f.err" < /dev/null &
  local kp=$!
  if [ "$3" = term ]; then
    while [ $i -lt 120 ] && kill -0 "$kp" 2>/dev/null && ! grep -q 'RPC busy (429) on client start' "$f.err"; do sleep 1; i=$((i + 1)); done
    sleep 2; kill -TERM "$kp" && t1=$(date +%s)
  fi
  wait "$kp"; rc=$?
  code=$(tail -1 "$f.out" | jq -r '.code // ""'); money=$(tail -1 "$f.out" | jq -r '.money // ""')
  st=$(wc -l < "$f.starts" | tr -d ' '); wl=$(awk '/RPC busy \(429\) on client start/ { n++ } END { print n + 0 }' "$f.err")
  [ "$code" = "$4" ] && [ "$money" = "$5" ] && [ "$st" = "$6" ] && [ "$wl" = "$7" ] || { why=" WANT $4 $5 starts=$6 waits=$7"; BAD=$((BAD + 1)); }
  echo "$c: exit=$rc code=$code money=$money starts=$st waits=$wl total=$(( $(date +%s) - t0 ))s$([ -z "$t1" ] || echo " ended $(( $(date +%s) - t1 ))s after TERM") |${why:- ok}"
}
run no-channel-term '[]'    term interrupted unclear 1 1
run no-channel-wait '[]'    no   rpc-busy    unclear 2 1
run open-channel    "$OPEN" no   rpc-busy    refund  1 0
[ ! -s "$D/refused" ] || { echo "the shim refused: $(sort -u "$D/refused")"; BAD=$((BAD + 1)); }
rm -rf "$D"
if [ $BAD = 0 ]; then echo '{"ok":true,"step":"kill-test"}'; else echo '{"ok":false,"step":"kill-test","code":"unexpected","money":"none"}'; exit 1; fi
