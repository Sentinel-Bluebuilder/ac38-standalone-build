#!/bin/sh
# ─── direct/macos/ci/rescue-device.sh: a walk that died before close-all finished: device SOL → owner key ───
#
#   sh direct/macos/ci/rescue-device.sh      # from the repo root, on the runner, as the runner user (sudo)
#
# The runner (and the daemon's device key with it) is gone when the job ends. If close-all did not sweep the
# device, its SOL would be lost. This sends all of it, less one 5000-lamport fee, to the OWNER key, which the
# owner can recover later (close-all / refund from any box with the owner key). Signs only that one System
# transfer, with direct/lib.sh's sol_send (decode-and-compare before signing), from a temporary copy of the
# device key that is shredded after. tDVPN in open channels is not touched: refund.sh with the owner key gets it.
# Last stdout line: one JSON object, as every direct/ script. Exit 0 also when there was nothing to send.
set -eu
HERE=$(cd "$(dirname "$0")/../.." && pwd)    # direct/: lib.sh and soltx.py live there
. "$HERE/lib.sh"
STEP=rescue-device
MONEY_STATE=none
need sentinel-dvpn; need jq; need curl; need python3; need openssl
FEE=5000

OWNER=$(owner_address)
DEVICE=$(device_address)
DEVICE_KEY="$IHOME/keys/$DEVICE_KEY_NAME.json"
DL=$(sentinel-dvpn wallet balance --owner "$DEVICE" 2>/dev/null | jq -r '.lamports // empty') || DL=""
[ -n "$DL" ] || fail "$E_NETWORK" rpc-unavailable "cannot read the device balance ($DEVICE)" "sleep 30 && sh direct/macos/ci/rescue-device.sh" none
if [ "$DL" -le "$FEE" ]; then
  summary true rescue-device "sh direct/fund-request.sh" "\"note\":\"device holds $DL lamports: nothing to send\",\"device\":\"$DEVICE\",\"owner\":\"$OWNER\",\"sentLamports\":0"
  exit 0
fi
DK=$(umask 077; mktemp "${TMPDIR:-/tmp}/rescue-dk.XXXXXX")
EXIT_EXTRA='[ ! -f "$DK" ] || plat_shred "$DK"'
step "$E_OTHER" no-device "sudo ls '$DEVICE_KEY'" none sh -c "sudo cat '$DEVICE_KEY' > '$DK'"
sol_send "$DK" "$DEVICE" none "System transfer $((DL - FEE)) lamports $DEVICE -> $OWNER (rescue)" sol "$OWNER" $((DL - FEE))
plat_shred "$DK"; EXIT_EXTRA=""
summary true rescue-device "sh direct/fund-request.sh" "\"note\":\"device SOL sent back to the owner key; tDVPN in open channels comes back with refund.sh from the owner key\",\"device\":\"$DEVICE\",\"owner\":\"$OWNER\",\"sentLamports\":$((DL - FEE)),\"sig\":\"$TX_SIG\""
