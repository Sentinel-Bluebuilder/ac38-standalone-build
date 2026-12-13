#!/bin/sh
# ─── direct/close-all.sh: end a box in one command: refund, revoke, sweep both keys, read back to 0 ───
#
#   sh direct/close-all.sh --to <address>          # DRY: what it would do, every amount (exit 2)
#   sh direct/close-all.sh --to <address> --yes    # does it
#
# Steps (each prints its raw commands):
#   1. sh direct/disconnect.sh                  stop any session
#   2. sh direct/refund.sh --revoke --yes       close what is due, withdraw, then close the grant and
#                                               revoke the delegate. If a close is still in its 2 h wait,
#                                               it stops with close-wait and the time to run it again
#   3. sweep the owner key: all tDVPN (one Token-2022 transferChecked) and close its token account (its
#      ~0.002 SOL rent goes to --to) in one transaction; then all SOL but the 5000-lamport fee, to --to
#   4. sweep the device key: all SOL but one fee, to --to (signed from a temporary copy, shredded after)
#   5. reads both balances back and checks 0 SOL and 0 tDVPN
# The sends are built and signed here, like fund-device.sh: direct/soltx.py (python3 -I, standard library)
# makes the message, openssl signs it (ed25519), curl sends it to the RPC. No app, no Solana CLI, nothing
# downloaded. --to must already hold a tDVPN token account (no-token-account otherwise, before any send).
# The user account's rent is swept too: step 2's last withdraw closes that account and pays its rent to the device.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
STEP=close-all
ARGS_VAL="--to"; parse_args "$@"
TO=${ARG_to:-}
need sentinel-dvpn; need jq; need curl; need python3; need openssl
case $TO in
  '') fail "$E_USAGE" usage "--to <address> is required: where the funds go" "sh direct/close-all.sh --help" none ;;
esac
printf '%s' "$TO" | grep -Eq '^[1-9A-HJ-NP-Za-km-z]{32,44}$' \
  || fail "$E_USAGE" usage "--to is not a base58 Solana address: $TO" "sh direct/close-all.sh --help" none
# --to must be a wallet someone can sign for: not a sysvar, not a program, not an off-curve (PDA) address
case $TO in Sysvar*) fail "$E_USAGE" usage "--to $TO is a sysvar, not a wallet" "sh direct/close-all.sh --help" none ;; esac
python3 -I "$HERE/soltx.py" oncurve "$TO" \
  || fail "$E_USAGE" usage "--to $TO is not a wallet key (off the ed25519 curve: a program-derived account nobody can sign for)" "sh direct/close-all.sh --help" none
TO_EXEC=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getAccountInfo\",\"params\":[\"$TO\",{\"encoding\":\"base64\"}]}" | jq -r '.result.value.executable // false')
[ "$TO_EXEC" != true ] || fail "$E_USAGE" usage "--to $TO is a program, not a wallet" "sh direct/close-all.sh --help" none

OWNER_KEY=${OWNER_KEYFILE:-$HOME/.sentinel-dvpn/keys/owner.json}
DEVICE_KEY="$IHOME/keys/$DEVICE_KEY_NAME.json"   # IHOME from plat_paths (a space on macOS)
FEE=5000
MINT=${MINT:-Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa}   # the devnet tDVPN mint (sentinel-dvpn version)

OWNER=$(owner_address)
DEVICE=$(device_address)
[ "$TO" != "$OWNER" ] && [ "$TO" != "$DEVICE" ] || fail "$E_USAGE" usage "--to must be another address, not this box's own key" "sh direct/close-all.sh --help" none

bal() { try none sentinel-dvpn wallet balance --owner "$1" 2>/dev/null; }

# tacct <owner>: sets TACCTS = one line "<token account> <program> <amount> <decimals> <lamports>" per tDVPN token
# account it has (a wallet can have several), and TACCT = the first; both empty when it has none. Runs in this shell (not $(…)) so an RPC that does not answer ends the script as
# rpc-unavailable instead of reading as "no token account".
tacct() {
  ta_res=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getTokenAccountsByOwner\",\"params\":[\"$1\",{\"mint\":\"$MINT\"},{\"encoding\":\"jsonParsed\",\"commitment\":\"confirmed\"}]}")
  printf '%s' "$ta_res" | jq -e '.result.value | type == "array"' >/dev/null 2>&1 \
    || fail "$E_NETWORK" rpc-unavailable "cannot read the token accounts of $1 from $NODE_RPC: $(printf '%s' "$ta_res" | tr '\n' ' ' | cut -c1-200)" "sleep 60 && $CMD" none
  TACCTS=$(printf '%s' "$ta_res" | jq -r '.result.value[] | "\(.pubkey) \(.account.owner) \(.account.data.parsed.info.tokenAmount.amount) \(.account.data.parsed.info.tokenAmount.decimals) \(.account.lamports)"')
  TACCT=$(printf '%s\n' "$TACCTS" | head -n 1)
}

# The tDVPN needs a token account at --to. Checked before anything is signed (refund.sh withdraws into the
# owner's token account, so any owner token account means tDVPN will be sent).
tacct "$OWNER"; TA_OWNER=$TACCTS
tacct "$TO"; TA_TO=$TACCT
if [ -n "$TA_OWNER" ] && [ -z "$TA_TO" ]; then
  fail "$E_OPERATOR" no-token-account "$TO has no tDVPN token account to receive the owner's tDVPN" "sh direct/close-all.sh --help" none \
    "Nothing was paid. Pass a --to that already holds tDVPN (your funder's wallet does)."
fi

# ─── dry run: everything it would do ───
if [ "$YES" != 1 ]; then
  RP=$(sh "$HERE/refund.sh" --revoke 2>/dev/null | tail -1) || true
  rent_now   # the rent line of this preview; the refund payees above carry what the accounts really hold
  RENT_SRC_MORE="; refunds: the lamports each closing account holds now, else the amount above"
  OB=$(bal "$OWNER"); DB=$(bal "$DEVICE")
  OD=$(echo "$OB" | jq -r .dvpn_base_units); OL=$(echo "$OB" | jq -r .lamports); DL=$(echo "$DB" | jq -r .lamports)
  RW=$(printf '%s' "$RP" | jq -r '.what // .next // "nothing"')
  # payees: refund.sh's own (money coming back), then the sends to --to
  PAYEES=$(printf '%s' "$RP" | jq -c '.payees // []' 2>/dev/null | sed 's/^\[//; s/\]$//') || PAYEES=""
  fee_tx $(( $(printf '%s' "$RP" | jq -r '.feeLamports // 0' 2>/dev/null || echo 0) / 5000 ))
  if [ -n "$TA_OWNER" ]; then   # every token account: transferChecked + closeAccount, its tDVPN and its rent
    OD=$(printf '%s\n' "$TA_OWNER" | awk '{ s += $3 } END { printf "%.0f", s }')
    TR=$(printf '%s\n' "$TA_OWNER" | awk '{ s += $5; n++ } END { printf "%.0f", s }')
    payee transfer "$TO" "$OD" "$TR" no owner && fee_tx "$(printf '%s\n' "$TA_OWNER" | wc -l | tr -d ' ')"
  fi
  [ "$OL" -gt $((2 * FEE)) ] && payee transfer "$TO" 0 $((OL - 2 * FEE)) no owner && fee_tx 1
  [ "$DL" -gt "$FEE" ] && payee transfer "$TO" 0 $((DL - FEE)) no device && fee_tx 1
  FEE_NOTE="the SOL sends are the balances read now minus their own fee; step 2's rent refunds add to them"
  confirm "1. disconnect any session; 2. refund + revoke: $RW; 3. send owner $(tdvpn "$OD") tDVPN + its token account rent + about $(sol $((OL - 2 * FEE))) SOL (the SOL after step 2 refunds rent, minus fees) to $TO (signed here: python3 + openssl); 4. send device about $(sol $((DL - FEE))) SOL to $TO; 5. read back to 0. If a close is still in its 2 h wait, --yes stops at step 2 (close-wait) before sending anything. Now: owner $OD tDVPN base units + $OL lamports, device $DL lamports" \
    "sh direct/close-all.sh --to $TO"
fi

# ─── 1 + 2: session, refund, revoke ───
D1=$(sh "$HERE/disconnect.sh" | tail -1) || true
case $D1 in *'"ok":true'*) ;; *) echo "$D1"; fail "$E_OTHER" "$(printf '%s' "$D1" | jq -r '.code // "step-failed"')" "disconnect did not finish" "$(printf '%s' "$D1" | jq -r '.next // "sh direct/disconnect.sh"')" refund ;; esac
R1=$(sh "$HERE/refund.sh" --revoke --yes | tail -1) || true
echo "$R1" >&2
case $R1 in *'"ok":true'*) ;; *) fail "$E_OTHER" "$(printf '%s' "$R1" | jq -r '.code // "step-failed"')" "refund did not finish" "$(printf '%s' "$R1" | jq -r '.next // "sh direct/refund.sh"')" refund ;; esac
AFTER=$(printf '%s' "$R1" | jq -r '.closeAfter // empty')
if [ -n "$AFTER" ]; then
  AFTER_S=$(plat_iso_epoch "$AFTER") || AFTER_S=$(( $(date -u +%s) + 7200 ))   # unparsed: the full 2 h grace
  WAIT=$(( AFTER_S - $(date -u +%s) + 30 )); [ "$WAIT" -gt 0 ] || WAIT=30
  fail "$E_OTHER" close-wait "a channel close is still in its wait until $AFTER; nothing was swept yet" "sleep $WAIT && sh direct/close-all.sh --to $TO --yes" refund
fi
MONEY_STATE=none

# ─── 3. owner: all tDVPN (transferChecked) + close its token account (rent to --to), then all SOL ───
SIGS=""
tacct "$OWNER"; TA_OWNER=$TACCTS
while read -r SRC TPROG AMT DEC _ <&4; do   # fd 4: nothing inside the loop can eat the list
  [ -n "$SRC" ] || continue
  DST=""
  if [ "$AMT" -gt 0 ]; then
    tacct "$TO"; DST=$(echo "$TACCT" | awk '{print $1}')
    [ -n "$DST" ] || fail "$E_OPERATOR" no-token-account "$TO has no tDVPN token account to receive $(tdvpn "$AMT") tDVPN" \
      "sh direct/close-all.sh --help" none \
      "Nothing ${SIGS:+more }was sent. The refund and revoke are done; the $(tdvpn "$AMT") tDVPN in token account $SRC is still on the owner key."
  fi
  sol_send "$OWNER_KEY" "$OWNER" none "transferChecked $AMT base units $SRC -> $DST + closeAccount $SRC (rent to $TO)" \
    token "$SRC" "$MINT" "${DST:-$SRC}" "$AMT" "$DEC" "$TPROG" "$TO"
  echo "swept token account $SRC: $TX_SIG" >&2
  SIGS="\"owner-tdvpn\":\"$TX_SIG\","; sleep 5   # the JSON line carries the last one; stderr has them all
done 4<<EOF
$TA_OWNER
EOF
# before the SOL goes (it pays the fees): no tDVPN token account may be left
tacct "$OWNER"
[ -z "$TACCTS" ] || fail "$E_OTHER" sweep-incomplete "the owner still has a tDVPN token account: $(echo "$TACCT" | awk '{print $1 " with " $3 " base units"}'); its SOL was not sent yet" \
  "sleep 30 && sh direct/close-all.sh --to $TO --yes" none "No deposit is open; what is left is still on this box's keys and a rerun sends it."
OL=$(bal "$OWNER" | jq -r .lamports)
if [ "$OL" -gt "$FEE" ]; then
  sol_send "$OWNER_KEY" "$OWNER" none "System transfer $((OL - FEE)) lamports $OWNER -> $TO" sol "$TO" $((OL - FEE))
  SIGS="$SIGS\"owner-sol\":\"$TX_SIG\","; sleep 5
fi

# ─── 4. device: all SOL, from a temporary owner-only copy of its key ───
DL=$(bal "$DEVICE" | jq -r .lamports)
if [ "$DL" -gt "$FEE" ]; then
  DK=$(umask 077; mktemp)
  EXIT_EXTRA='[ ! -f "$DK" ] || plat_shred "$DK"'
  step "$E_OTHER" no-device "sudo ls '$DEVICE_KEY'" none sh -c "sudo cat '$DEVICE_KEY' > '$DK'"
  sol_send "$DK" "$DEVICE" none "System transfer $((DL - FEE)) lamports $DEVICE -> $TO" sol "$TO" $((DL - FEE))
  SIGS="$SIGS\"device-sol\":\"$TX_SIG\","
  plat_shred "$DK"; EXIT_EXTRA=""
  sleep 5
fi

# ─── 5. read back ───
OB=$(bal "$OWNER"); DB=$(bal "$DEVICE")
OD=$(echo "$OB" | jq -r .dvpn_base_units); OL=$(echo "$OB" | jq -r .lamports); DL=$(echo "$DB" | jq -r .lamports)
if [ "$OD" != 0 ] || [ "$OL" != 0 ] || [ "$DL" != 0 ]; then
  fail "$E_OTHER" sweep-incomplete "after the sweep: owner $OD tDVPN base units + $OL lamports, device $DL lamports" "sh direct/close-all.sh --to $TO --yes" none \
    "No deposit is open; what is left is still on this box's keys and a rerun sends it."
fi
summary true close-all "sh direct/fund-request.sh" "\"note\":\"done: both keys are empty; the box can be deleted (fund-request.sh reads the balances back)\",${SIGS}\"to\":\"$TO\",\"owner\":\"$OWNER\",\"device\":\"$DEVICE\",\"ownerLamports\":0,\"ownerTdvpn\":0,\"deviceLamports\":0"
