#!/bin/sh
# ─── direct/fund-request.sh: print the one funding message to send, then read both balances back ───
#
#   sh direct/fund-request.sh            # prints the message + current balances
#   sh direct/fund-request.sh --wait     # also waits (up to 30 min) until both are funded
#
# Two addresses need money, and you ask for both in ONE message:
#   owner  (your wallet key):  tDVPN to spend + about 0.01 SOL for the grant / user / delegate rent
#   device (the daemon's key): about 0.03 SOL; it pays every transaction fee and the channel rent.
#                              That rent comes back to the device when the channel closes.
# No Solana CLI is needed: the readback uses sentinel-dvpn, and a plain curl line is printed too.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
STEP=fund-request
ARGS_BOOL="--wait"; parse_args "$@"
check_settings
need sentinel-dvpn; need jq; need curl

# Market numbers (Rule 4), from the live node list; 50 tDVPN/GB when fewer than 3 nodes or no list:
#   minimum  MIN_DVPN  = the deposit connect.sh would preview with the same NODE, MAX_PRICE, ESCROW, ALLOWANCE, UNITS
#                        and PROTOCOL: ESCROW, else the price of NODE (or of the node it would pick) x UNITS
#   ask      WANT_DVPN = room for 2 deposits: 2 x ESCROW, else 2 x the higher of p75 and that price x UNITS
# Where connect.sh would stop and ask for another setting, the deposit after that change counts (said on stderr).
NODES=$(try none sentinel-dvpn node search --service "$PROTOCOL" --live)   # a failed read is rpc-busy / rpc-unavailable (exit 6), never not-funded
market "$NODES"
price_cap
if [ -n "${NODE:-}" ]; then
  NODEJ=$(try none sentinel-dvpn node show "$NODE")
  PICK_PRICE=$(node_price "$NODEJ" "$NODE")
  [ "$PICK_PRICE" -le "$PRICE_CAP" ] || echo "fund-request: node $NODE costs $(tdvpn "$PICK_PRICE") tDVPN/GB, above the cap $(tdvpn "$PRICE_CAP"): connect.sh will ask for MAX_PRICE=$(tdvpn "$PICK_PRICE")" >&2
else
  # the minimum is only a hint: a node list jq cannot read falls back to p75 (logged), never ends the script
  pick_node "$NODES" || { echo "fund-request: could not pick from the node list; minimum uses p75" >&2; PICK=""; }
  if [ -n "$PICK" ]; then PICK_PRICE=${PICK#* }
  else
    PICK_PRICE=$(printf '%s' "$NODES" | jq -r '[.[].value.channel_price_per_gb | numbers] | min // empty' 2>/dev/null) || PICK_PRICE=""
    if [ -n "$PICK_PRICE" ]; then echo "fund-request: no $PROTOCOL node at or under the cap $(tdvpn "$PRICE_CAP") tDVPN/GB; counting the cheapest one, $(tdvpn "$PICK_PRICE"): connect.sh will ask for MAX_PRICE=$(tdvpn "$PICK_PRICE")" >&2
    else PICK_PRICE=$P75; echo "fund-request: no $PROTOCOL node with a price; minimum uses $(tdvpn "$P75") tDVPN/GB" >&2; fi
  fi
fi
if [ -n "${ESCROW:-}" ]; then
  DEPOSIT=$ESCROW; BLOCK=$(( (PICK_PRICE + 9) / 10 ))
  if [ "$DEPOSIT" -lt "$BLOCK" ]; then
    echo "fund-request: ESCROW=$ESCROW is below the node's first 100 MB block, $BLOCK base units: counting that" >&2; DEPOSIT=$BLOCK
  fi
  ASK=$((2 * DEPOSIT))
else
  DEPOSIT=$((PICK_PRICE * UNITS))
  if [ "$PICK_PRICE" -gt "$P75" ]; then ASK=$((2 * DEPOSIT)); else ASK=$((2 * P75 * UNITS)); fi
fi
MIN_SET=${MIN_DVPN:+1}; ESCROW_SET=${ESCROW:+1}
MIN_DVPN=${MIN_DVPN:-$DEPOSIT}
FIRST_BLOCK=$(( (PICK_PRICE + 9) / 10 ))   # the smallest deposit the picked node takes: its first 100 MB
WANT_DVPN=${WANT_DVPN:-$ASK}
echo "fund-request: minimum $MIN_DVPN base units ($(tdvpn "$MIN_DVPN") tDVPN), ask $(tdvpn "$WANT_DVPN") tDVPN" >&2
CONNECT="${CMD_PRE}sh direct/connect.sh"   # with this run's settings: they decide the deposit that was just checked
MIN_OWNER_SOL=${MIN_OWNER_SOL:-5000000}
MIN_DEVICE_SOL=${MIN_DEVICE_SOL:-10000000}

OWNER=$(owner_address)
DEVICE=$(device_address)

cat <<EOF
──── send this to whoever funds you ────
Please fund my Sentinel devnet client (Solana devnet):
  owner  $OWNER : $(tdvpn "$WANT_DVPN") tDVPN (mint Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa) + 0.01 SOL
  device $DEVICE : 0.03 SOL
────────────────────────────────────────
Read back with plain JSON-RPC (lamports):
  curl -s $NODE_RPC -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"getBalance","params":["$OWNER"]}'
  curl -s $NODE_RPC -H 'content-type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"getBalance","params":["$DEVICE"]}'
EOF

check() {
  O=$(try none sentinel-dvpn wallet balance --owner "$OWNER" 2>/dev/null)
  D=$(try none sentinel-dvpn wallet balance --owner "$DEVICE" 2>/dev/null)
  OD=$(echo "$O" | jq -r .dvpn_base_units); OL=$(echo "$O" | jq -r .lamports); DL=$(echo "$D" | jq -r .lamports)
  for n in "$OD" "$OL" "$DL"; do case $n in ""|*[!0-9]*) fail "$E_NETWORK" rpc-unavailable "could not read the balances (got owner '$O', device '$D')" "sleep 60 && $CMD" none ;; esac; done
  echo "+ sentinel-dvpn wallet balance --owner $OWNER  -> dvpn_base_units=$OD lamports=$OL" >&2
  echo "+ sentinel-dvpn wallet balance --owner $DEVICE -> lamports=$DL" >&2
  [ "$OD" -ge "$MIN_DVPN" ] && [ "$OL" -ge "$MIN_OWNER_SOL" ] && [ "$DL" -ge "$MIN_DEVICE_SOL" ]
}

if check; then
  summary true fund-request "$CONNECT" "\"then\":\"$(jstr "$(carry "$CONNECT --yes")")\",\"owner\":\"$OWNER\",\"device\":\"$DEVICE\",\"funded\":true"
  exit 0
fi
if [ "${ARG_wait:-0}" = 1 ]; then
  i=0
  while [ $i -lt 60 ]; do sleep 30; i=$((i + 1)); if check; then
    summary true fund-request "$CONNECT" "\"then\":\"$(jstr "$(carry "$CONNECT --yes")")\",\"owner\":\"$OWNER\",\"device\":\"$DEVICE\",\"funded\":true"; exit 0; fi
  done
fi
# The owner alone holds enough tDVPN and SOL for both keys: move the device's share yourself
NEXT="${CMD_PRE}sh direct/fund-request.sh --wait"
SMALLER=""
# Less than a whole deposit, but enough for the picked node's first 100 MB block: that smaller deposit works now.
# Only when you set no deposit yourself (ESCROW, MIN_DVPN), did not ask to wait, and the SOL is there: both minimums
# met, or the device is short (a new install: 0) and the owner can cover its share (S36: that run's next is fund-device.sh).
if [ "${ARG_wait:-0}" != 1 ] && [ -z "$MIN_SET$ESCROW_SET" ] && [ "$OD" -lt "$MIN_DVPN" ] && [ "$OD" -ge "$FIRST_BLOCK" ] \
  && [ "$OL" -ge "$MIN_OWNER_SOL" ] && { [ "$DL" -ge "$MIN_DEVICE_SOL" ] || [ "$OL" -ge $((MIN_OWNER_SOL + 20000000 + 5000)) ]; }; then
  SMALLER="; that is enough for a small first deposit: ESCROW=$FIRST_BLOCK base units ($(tdvpn "$FIRST_BLOCK") tDVPN, the node's first 100 MB block)"
  NEXT="ESCROW=$FIRST_BLOCK ${CMD_PRE}sh direct/fund-request.sh"
fi
if [ "$OD" -ge "$MIN_DVPN" ] && [ "$DL" -lt "$MIN_DEVICE_SOL" ] && [ "$OL" -ge $((MIN_OWNER_SOL + 20000000 + 5000)) ]; then
  NEXT="${CMD_PRE}sh direct/fund-device.sh --sol 0.02 --yes"
  [ -z "$CMD_PRE" ] || NEXT="$NEXT && ${CMD_PRE}sh direct/fund-request.sh"
fi
printf '{"ok":false,"step":"fund-request","code":"not-funded","money":"none","moneyNote":"Nothing was paid.","error":"owner %s tDVPN base units + %s lamports (minimum %s + %s), device %s lamports (wants %s)%s","owner":"%s","device":"%s","funded":false,"next":"%s"}\n' \
  "$OD" "$OL" "$MIN_DVPN" "$MIN_OWNER_SOL" "$DL" "$MIN_DEVICE_SOL" "$(jstr "$SMALLER")" "$OWNER" "$DEVICE" "$(jstr "$(carry "$NEXT")")"
echo "$E_OPERATOR" > "$FAIL_CODE_FILE"   # the JSON line above is the failure line
exit "$E_OPERATOR"
