#!/bin/sh
# ─── direct/connect.sh: connect through a Sentinel node with the upstream CLI only ───
#
#   sh direct/connect.sh                  # PREVIEW: prints what it would sign and spend, exit 2
#   sh direct/connect.sh --yes            # does it (or YES=1)
#   NODE=<node address> sh direct/connect.sh --yes
#   PROTOCOL=v2ray sh direct/connect.sh --yes   # wireguard (default) | amneziawg | openvpn | v2ray | xray | hysteria2
#
# Before anything is signed: the daemon must find PROTOCOL's programs here (protocol-missing, exit 3, next =
# install.sh again), and the market must have a live node of PROTOCOL (no-nodes; next names a protocol that has one).
#
# Steps (each raw command is printed before it runs):
#   1. grant: the daemon's device key may spend for your owner key only through an on-chain grant.
#      If none exists, opens one capped at ALLOWANCE (default 10 deposits at the picked node's price) and approves the
#      same amount as the token delegate. The cap is the most the device can ever lock in channels
#   2. node: NODE, or the cheapest live PROTOCOL node at or below the price cap: MAX_PRICE (tDVPN/GB),
#      else p75 of the live PROTOCOL nodes (50 tDVPN/GB when fewer than 3). Above the cap: price-cap (exit 4)
#   3. route exceptions: the node's own IP (and your SSH client's IP, if any) go via the normal
#      gateway. Without the node route, the daemon's calls to the node's API go into the tunnel,
#      fail, and the session drops after ~50 s ("connection lost") and reconnects in a loop
#   4. client start: reuses your open channel to that node, else opens a new one with
#      ESCROW (default the node price x UNITS, UNITS=1 GB). Always passed: the config default is 1000 tDVPN
#   5. checks the exit IP and prints {"ok","protocol","exitIp","next",...}
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
STEP=connect
parse_args "$@"
# settings are checked before anything is read or signed (usage, exit 3)
check_settings
need sentinel-dvpn; need jq; need curl; need python3

PERMISSIONS=788529152            # 0x2f000000: the client permissions the daemon's doctor asks for
ANY_TARGET=11111111111111111111111111111111
ROUTES=${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct/routes-$INSTANCE
SELF="${CMD_PRE}sh direct/connect.sh"   # the preview's next: this run's settings, then --yes

OWNER=$(owner_address)
DEVICE=$(device_address)
# The daemon deposits from the tokens of the owner in ITS config, whatever key signs here. With another key this run
# would sign a grant the daemon never uses, and could spend the first owner's tokens: refused before anything is signed.
# Only here: refund, disconnect, status and close-all must keep working in that state.
IOWNER=$(sudo cat "$CFG" 2>/dev/null | sed -nE "s/^owner *= *['\"]([1-9A-HJ-NP-Za-km-z]+)['\"].*/\1/p" | head -n 1) || IOWNER=""
[ -n "$IOWNER" ] || fail "$E_OTHER" install-failed "cannot read the owner of instance $INSTANCE from $CFG; nothing was signed" "sudo grep -n owner '$CFG'" none
# the Sentinel CLI signs with its own key file and does not read OWNER_KEYFILE: another key there is refused, not ignored
SIGNER=$OWNER
if [ -n "${OWNER_KEYFILE:-}" ]; then
  SIGNER=$(python3 -I "$HERE/soltx.py" pubkey "$OWNER_KEYFILE" 2>/dev/null) \
    || fail "$E_USAGE" usage "OWNER_KEYFILE=$OWNER_KEYFILE is not a 64-number Solana keypair array; nothing was signed" "wc -c '$OWNER_KEYFILE'" none
fi
for k in "$SIGNER" "$OWNER"; do
  [ "$IOWNER" = "$k" ] || fail "$E_OTHER" wrong-account "instance $INSTANCE ($CFG) belongs to owner $IOWNER, but your key is $k; nothing was signed. Put the key file of $IOWNER back at ~/.sentinel-dvpn/keys/owner.json" \
    "sentinel-dvpn key show owner" none
done

# ─── plan (read-only) ───
ACTIVE=""; SJ=""
if daemon_running; then
  SJ=$(try none dclient sessions --instance "$INSTANCE" | jq -c '[.sessions[] | select(.status == "active")][0] // empty')
  ACTIVE=$(printf '%s' "$SJ" | jq -r '.id // empty')
fi
if [ -n "$ACTIVE" ]; then   # already connected: nothing to do, nothing signed (ok, not a failure)
  PROXY=$(session_proxy "$SJ")
  EXIT_IP=$(public_ip 10 "$PROXY")
  PJ=""; [ -z "$PROXY" ] || PJ="\"proxy\":\"$PROXY\","
  plat_default_route   # the daemon's "active" is not yet a working tunnel (S35)
  tunnel_ok "$EXIT_IP" "$(routes_node_ip)" "$PROXY" \
    || fail "$E_OTHER" tunnel-failed "session $ACTIVE is active (public IP $EXIT_IP), but $TUN_WHY" \
      "sh direct/disconnect.sh  # only if this run started the session" open "A deposit is open for session $ACTIVE. If this run started it: sh direct/disconnect.sh, then sh direct/refund.sh --yes closes it. One it did not start belongs to someone else: leave it."
  summary true connect "sh direct/disconnect.sh" "$PJ\"systemWide\":$(system_wide),\"alreadyConnected\":true,\"protocol\":\"$(printf '%s' "$SJ" | jq -r --arg p "$PROTOCOL" '.service // $p')\",\"note\":\"session $ACTIVE was already active; nothing was signed\",\"exitIp\":\"$EXIT_IP\",\"beforeIp\":\"\",\"nodeIp\":\"\",\"node\":\"$(printf '%s' "$SJ" | jq -r '.node // empty')\",\"session\":\"$ACTIVE\",\"channel\":\"$(printf '%s' "$SJ" | jq -r '.channel // empty')\""
  exit 0
fi

# the daemon must find PROTOCOL's programs before anything is signed (protocol-missing, exit 3)
protocol_check

# market: price cap = MAX_PRICE, else p75 of the live PROTOCOL nodes (50 tDVPN/GB when < 3 match),
# never below ALLOWANCE / 10 per unit; escrow = node price x UNITS; grant cap = 10 escrows
NODES=$(try none sentinel-dvpn node search --service "$PROTOCOL" --live)
market "$NODES"
price_cap
# ALLOWANCE (the grant cap) is set after the node pick: 10 deposits at that node's price
echo "market: $PROTOCOL, $NMATCH nodes, p50 $(tdvpn "$P50") / p75 $(tdvpn "$P75") tDVPN/GB; cap $(tdvpn "$PRICE_CAP") tDVPN/GB x $UNITS GB" >&2

GRANT=$(try none sentinel-dvpn grant search --granter "$OWNER" --grantee "$DEVICE" | jq -r '.[0].address // empty')
if [ -n "$GRANT" ]; then
  LEFT=$(try none sentinel-dvpn grant show "$GRANT" | jq -r '.value.allowance')
else
  LEFT=""   # no grant yet: the new cap, set after the node pick
fi

if [ -z "${NODE:-}" ]; then
  if [ "$(printf '%s' "$NODES" | jq 'length')" = 0 ]; then
    ALT=$(other_protocol)
    if [ -n "$ALT" ]; then
      fail "$E_OTHER" no-nodes "no live $PROTOCOL node found; $ALT has live nodes. Nothing was signed" "PROTOCOL=$ALT sh direct/connect.sh" none
    fi
    fail "$E_OTHER" no-nodes "no live node found for $PROTOCOL or any other protocol ($PROTOCOLS). Nothing was signed" "sleep 60 && $CMD" none
  fi
  # A node's on-chain protocols mask can list several protocols; client start has no protocol flag, so on such a
  # node the NODE decides which one the session runs. Nodes that list exactly one protocol (one bit set: the one
  # searched for) come first; a multi-protocol node only when none of those is at or under the cap.
  pick_node "$NODES"
  [ "$PICK_MULTI" = 0 ] || echo "warning: no single-protocol $PROTOCOL node at or under the cap; ${PICK%% *} lists several protocols and picks one itself (checked after start: protocol-mismatch)" >&2
  if [ -z "$PICK" ]; then
    LOW=$(printf '%s' "$NODES" | jq '[.[].value.channel_price_per_gb] | min')
    fail "$E_OPERATOR" price-cap "cheapest matching node above the cap: $(tdvpn "$LOW") tDVPN/GB (cap $(tdvpn "$PRICE_CAP")); set MAX_PRICE=$(tdvpn "$LOW")" \
      "MAX_PRICE=$(tdvpn "$LOW") sh direct/connect.sh" none
  fi
  NODE=${PICK%% *}
fi
# a NODE you named that is not in the live PROTOCOL list: said on stderr; the node's own answer decides below
printf '%s' "$NODES" | jq -e --arg n "$NODE" 'any(.[]; .address == $n)' >/dev/null 2>&1 \
  || echo "warning: node $NODE is not in the live $PROTOCOL list; it may serve another protocol or be offline" >&2
NODEJ=$(try none sentinel-dvpn node show "$NODE")
echo "$NODEJ" | jq -e '(.value.protocols // 0) as $m | $m > 0 and (pow(2; ($m | log2 | round)) == $m)' >/dev/null 2>&1 \
  || echo "warning: node $NODE lists several protocols (mask $(echo "$NODEJ" | jq -r '.value.protocols // "unknown"')); it picks one itself (checked after start: protocol-mismatch)" >&2
URI=$(echo "$NODEJ" | jq -r .value.uri)
PRICE=$(node_price "$NODEJ" "$NODE")
if [ "$PRICE" -gt "$PRICE_CAP" ]; then
  fail "$E_OPERATOR" price-cap "node $NODE costs $(tdvpn "$PRICE") tDVPN/GB, above the cap $(tdvpn "$PRICE_CAP"); set MAX_PRICE=$(tdvpn "$PRICE")" \
    "MAX_PRICE=$(tdvpn "$PRICE") NODE=$NODE sh direct/connect.sh" none
fi
# escrow-too-small: the node takes its first block (100 MB = a tenth of the GB price) at connect, and the daemon
# refuses an escrow under half of it ("channel escrow below node minimum"). Checked here, before anything is signed.
MIN_ESCROW=$(( (PRICE + 9) / 10 ))
if [ -n "${ESCROW:-}" ] && [ "$ESCROW" -lt "$MIN_ESCROW" ]; then
  fail "$E_USAGE" escrow-too-small "ESCROW=$ESCROW base units is below this node's first 100 MB block, $MIN_ESCROW base units ($(tdvpn "$MIN_ESCROW") tDVPN at $(tdvpn "$PRICE") tDVPN/GB); nothing was signed" \
    "ESCROW=$MIN_ESCROW NODE=$NODE sh direct/connect.sh" none
fi
ESCROW=${ESCROW:-$((PRICE * UNITS))}
if [ -z "${ALLOWANCE:-}" ]; then CAP_ROOM="10 deposits at this price"
else CAP_N=$((ALLOWANCE / ESCROW)); [ "$CAP_N" = 1 ] && CAP_W=deposit || CAP_W=deposits; CAP_ROOM="room for $CAP_N $CAP_W of $(tdvpn "$ESCROW") tDVPN"; fi
ALLOWANCE=${ALLOWANCE:-$((10 * ESCROW))}   # default grant cap: 10 deposits at this price (a running total)
[ -n "$LEFT" ] || LEFT=$ALLOWANCE
echo "grant cap $(tdvpn "$ALLOWANCE") tDVPN ($([ -n "$GRANT" ] && echo "grant $GRANT has $(tdvpn "$LEFT") left" || echo "new grant: $CAP_ROOM; ALLOWANCE=<base units> sets another"))" >&2
HOST=$(echo "$URI" | sed -e 's#^https://##' -e 's#:[0-9]*$##' -e 's#/.*##')
NODE_IP=$(plat_resolve_ipv4 "$HOST") || NODE_IP=""
[ -n "$NODE_IP" ] || fail "$E_OTHER" node-offline "cannot resolve node host $HOST" "env -u NODE sh direct/connect.sh" none

# only a channel whose vouchers THIS device signs can carry a session: one that another (lost, replaced) device key
# opened is still the owner's deposit, but the daemon refuses it. It gets a note; refund.sh returns it.
CHANS=$(try none sentinel-dvpn channel search --owner "$OWNER" --node "$NODE")
CHANNEL=$(printf '%s' "$CHANS" | own_open_channel)
OTHER_CH=$(printf '%s' "$CHANS" | jq -r --arg d "$DEVICE" '[.[]? | select(.value.status == 0 and .value.voucher_signer != $d)][0].address // empty')
if [ -z "$CHANNEL" ] && [ "$LEFT" -lt "$ESCROW" ]; then
  fail "$E_OPERATOR" spending-limit "grant allowance $LEFT < escrow $ESCROW" "$(raise_cap_cmd)" none
fi

# the grant and the program's approval on the token account are two transactions: if the second one failed (or the
# approval was revoked or used up) the grant is there but no deposit can open, so the missing one is signed again
APPROVE=""
if [ -n "$GRANT" ] && [ -z "$CHANNEL" ]; then
  DELEG=$(delegate_left "$OWNER")
  if [ -z "$DELEG" ]; then echo "warning: going on without knowing the approval; if it is missing, the deposit is refused" >&2
  elif [ "$DELEG" -lt "$ESCROW" ]; then APPROVE=$LEFT; fi
fi

# The tunnel takes the default route. The SSH client this run was started from keeps its own route (step 3); warn when
# there is none to keep although somebody is logged in over SSH, or when it cannot be kept (the route is IPv4 only)
SSH_IP=$(printf '%s' "${SSH_CONNECTION:-${SSH_CLIENT:-}}" | awk '{ print $1 }'); SSH_IP=${SSH_IP#::ffff:}
SSH_WARN=""
case $SSH_IP in
  *:*) SSH_WARN="your SSH client $SSH_IP uses IPv6 and gets no route of its own: this SSH session may hang once connected"; SSH_IP="" ;;
  '') ! ssh_login_open || SSH_WARN="somebody is logged in over SSH, but this run was not started from that session (no SSH_CONNECTION), so it gets no route of its own: it may hang once connected" ;;
esac
case $(uname -s):$PROTOCOL in Linux:v2ray|Linux:xray) SSH_WARN="" ;; esac   # a local proxy: the default route stays (macOS adds tunnel routes too)
[ -z "$SSH_WARN" ] || echo "warning: $SSH_WARN" >&2

rent_now   # the rent: what the network asks now (the preview, and the notes if something fails after a signature)
WHAT=""
if [ -n "$APPROVE" ]; then
  WHAT="approve delegate $APPROVE base units ($(tdvpn "$APPROVE") tDVPN = what grant $GRANT has left; the wallet's approval now covers $(tdvpn "$DELEG"), too little for this deposit); "
  fee_tx 1   # wallet approve-delegate, signed by the owner
fi
if [ -z "$GRANT" ]; then
  WHAT="open grant cap $ALLOWANCE + delegate $ALLOWANCE base units ($(tdvpn "$ALLOWANCE") tDVPN = $CAP_ROOM, a running total that closes do not give back; ALLOWANCE=<base units> sets another) (owner pays $(sol "$RENT_GRANT") SOL rent, back on close-grant); "
  payee rent "new grant account (program $PROGRAM_ID)" 0 "$RENT_GRANT" yes owner
  fee_tx 2   # grant open-grant + wallet approve-delegate, both signed by the owner
fi
if [ -n "$CHANNEL" ]; then
  WHAT="${WHAT}$PROTOCOL: spend from open channel $CHANNEL to node $NODE ($PRICE base units/GB; no new deposit)"
  FEE_NOTE="reusing channel $CHANNEL sends no new transaction; the node redeems your signed vouchers itself"
else
  # what the deposit buys: UNITS GB by default, less when ESCROW was set below that (e.g. one 100 MB block)
  if [ "$PRICE" -gt 0 ] && [ "$ESCROW" != "$((UNITS * PRICE))" ]; then BUYS="$((ESCROW * 1000 / PRICE)) MB"; else BUYS="$UNITS GB"; fi
  WHAT="${WHAT}$PROTOCOL: deposit $ESCROW base units ($(tdvpn "$ESCROW") tDVPN = $BUYS) into a new channel to node $NODE ($(tdvpn "$PRICE") tDVPN/GB; device pays $(sol "$RENT_CHANNEL") SOL rent, back on close)"
  payee deposit "$NODE" "$ESCROW" 0 unspent-part owner
  payee rent "new channel account (program $PROGRAM_ID)" 0 "$RENT_CHANNEL" yes device
  if [ "$(try none sentinel-dvpn user search --owner "$OWNER" | jq 'length')" = 0 ]; then
    payee rent "new user account (program $PROGRAM_ID)" 0 "$RENT_USER" yes device   # back to the device: the last withdraw with no channel left closes the account
  fi
  [ -z "$OTHER_CH" ] || WHAT="$WHAT; another device's deposit is open on this node (channel $OTHER_CH), this device cannot use it: refund.sh --yes returns it"
  fee_tx 1   # the daemon's channel open, signed and paid by the device
  FEE_NOTE="the node is paid only what it redeems from the escrow; the rest comes back through refund.sh"
fi
[ -z "$SSH_WARN" ] || WHAT="$WHAT. WARNING: $SSH_WARN"
confirm "$WHAT" "$SELF"

# ─── 1. grant + delegate ───
if [ -z "$GRANT" ]; then
  try none sentinel-dvpn grant open-grant --grantee "$DEVICE" --target "$ANY_TARGET" \
    --permissions "$PERMISSIONS" --never-expires --allowance "$ALLOWANCE" >/dev/null
  PAID_NOTE="No tDVPN was paid and no deposit is open. This run opened the grant ($(sol "$RENT_GRANT") SOL rent plus a fee); it stays, and the next connect signs the approval that is missing. close-all.sh returns the rent."
  try none \
    sentinel-dvpn wallet approve-delegate --amount-base-units "$ALLOWANCE" >/dev/null
  # a daemon failure after this point: no tDVPN moved, but these two transactions cost SOL (not "nothing paid")
  PAID_NOTE="No tDVPN was paid and no deposit is open. This run signed the grant and the delegate ($(sol "$RENT_GRANT") SOL rent plus two fees); they stay for the next connect, and close-all.sh returns the rent."
elif [ -n "$APPROVE" ]; then
  try none sentinel-dvpn wallet approve-delegate --amount-base-units "$APPROVE" >/dev/null
  PAID_NOTE="No tDVPN was paid and no deposit is open. This run signed the approval (one fee, 0.000005 SOL); it stays for the next connect."
fi

# ─── 2. daemon: starts only once the grant exists ───
daemon_up

# ─── 3. route exceptions ───
plat_default_route
[ -n "$GW" ] && [ -n "$DEV" ] || fail "$E_OTHER" route-failed "no default route (gateway '$GW', device '$DEV'): the node route cannot be added" "$(plat_route_show_cmd)" none
step "$E_OTHER" route-failed "mkdir -p $(dirname "$ROUTES")" none mkdir -p "$(dirname "$ROUTES")"
: > "$ROUTES"
for ip in "$NODE_IP" $SSH_IP; do
  RT_ERR=$(mktemp)
  if ! plat_route_add "$ip" 2>"$RT_ERR"; then
    cat "$RT_ERR" >&2; RT_MSG=$(squash "$(tail -3 "$RT_ERR")"); rm -f "$RT_ERR"
    fail "$E_OTHER" route-failed "route $ip/32 via $GW ($DEV) failed: $RT_MSG" "$(plat_route_add_cmd "$ip") && $CMD" none
  fi
  cat "$RT_ERR" >&2; rm -f "$RT_ERR"
  echo "$ip" >> "$ROUTES"
done
BEFORE_IP=$(public_ip 10)
IF_BEFORE=$(plat_route_iface 1.1.1.1) || IF_BEFORE=""   # another VPN already up must not count as this session's tunnel
# from here a deposit may open: a stop without a JSON line reports money as unclear
if [ -n "$CHANNEL" ]; then MONEY_STATE=refund; else MONEY_STATE=unclear; fi

# ─── 4. start ───
# W77: if client start fails, no tunnel is up: remove the node routes added above so nothing is left behind
# (cleared once start succeeds; from then on disconnect.sh removes them)
drop_routes() {
  [ -f "$ROUTES" ] || return 0
  while read -r ip; do plat_route_del "$ip" >/dev/null 2>&1 || echo "route $ip/32 was already gone" >&2; done < "$ROUTES"
  rm -f "$ROUTES"
}
EXIT_EXTRA='[ "$rc" = 0 ] || drop_routes'
if [ -n "$CHANNEL" ]; then
  OUT=$(try refund dclient start --instance "$INSTANCE" --node "$NODE" --channel "$CHANNEL")
else
  # One retry on a public-RPC 429, and only after checking whether the first try opened a channel:
  # if it did, the retry reuses it (no second deposit).
  TRY_ERR_FILE=$(mktemp)
  if ! OUT=$(TRY_ERR_FILE=$TRY_ERR_FILE try_raw dclient start --instance "$INSTANCE" --node "$NODE" --new-channel --mode voucher --escrow-base-units "$ESCROW"); then
    ERR1=$(cat "$TRY_ERR_FILE"); rm -f "$TRY_ERR_FILE"
    if ! is_rpc_busy "$ERR1"; then
      # node-unreachable: the deposit went through but the node's own session endpoint never answered. Only when
      # an open channel to this node is confirmed on chain; a failed or empty lookup stays rpc-unavailable/unclear.
      case $ERR1 in *"/v1/sessions"*)
        case $ERR1 in *"deadline exceeded"*|*"Timeout exceeded"*|*"timed out"*|*"connection refused"*|*"no route to host"*)
          SILENT=$(try unclear sentinel-dvpn channel search --owner "$OWNER" --node "$NODE" | own_open_channel)
          [ -z "$SILENT" ] || fail "$E_OTHER" node-unreachable \
            "node $NODE never answered the session start; the deposit is open in channel $SILENT ($(squash "$ERR1"))" \
            "sh direct/refund.sh" open \
            "A deposit is open in channel $SILENT: sh direct/refund.sh --yes starts its close, and the unused part comes back after the 2 h close wait. Pick another node with NODE=." ;;
        esac ;;
      esac
      classify "$(squash "$ERR1")" unclear
    fi
    echo "RPC busy (429) on client start: checking for a channel, then retrying once in 30 s" >&2
    sleep 30
    # the first try may have opened a deposit: a failure of this read is money unclear, not none
    OPENED=$(try unclear sentinel-dvpn channel search --owner "$OWNER" --node "$NODE" | own_open_channel)
    if [ -n "$OPENED" ]; then
      echo "the first try opened channel $OPENED; reusing it" >&2
      OUT=$(try refund dclient start --instance "$INSTANCE" --node "$NODE" --channel "$OPENED")
    else
      OUT=$(try unclear dclient start --instance "$INSTANCE" --node "$NODE" --new-channel --mode voucher --escrow-base-units "$ESCROW")
    fi
  fi
  rm -f "$TRY_ERR_FILE"
fi
echo "$OUT" >&2
EXIT_EXTRA=""             # the session is up: the routes are now disconnect.sh's to remove
SESSION=$(echo "$OUT" | jq -r .session.id)
CHANNEL=$(echo "$OUT" | jq -r .session.channel)
MONEY_STATE=open          # the session runs on a funded channel

# the protocol the session really runs (the node's handshake decides it): the start answer, else the session list
PROTO_RUN=$(echo "$OUT" | jq -r '.session.service // empty')
[ -n "$PROTO_RUN" ] || PROTO_RUN=$(try open dclient sessions --instance "$INSTANCE" | jq -r --arg s "$SESSION" '.sessions[]? | select(.id == $s) | .service // empty')
if [ -n "$PROTO_RUN" ] && [ "$PROTO_RUN" != "$PROTOCOL" ]; then
  fail "$E_OTHER" protocol-mismatch "node $NODE started a $PROTO_RUN session, not $PROTOCOL (it lists several protocols and picks one itself)" \
    "sh direct/disconnect.sh && sh direct/refund.sh" open "A deposit is open in channel $CHANNEL: sh direct/disconnect.sh, then sh direct/refund.sh --yes closes it. To get $PROTOCOL, connect without NODE= (single-protocol nodes come first)."
fi
[ -n "$PROTO_RUN" ] || { echo "warning: the daemon did not name the session's protocol; reporting the one asked for, $PROTOCOL" >&2; PROTO_RUN=$PROTOCOL; }

# ─── 5. exit IP ───
sleep 3
# V2Ray / Xray: the session is a local SOCKS proxy (proxy_endpoint), and only traffic sent through it is proven to
# leave from the node. The exit IP is then read through that proxy.
PROXY=$(session_proxy "$(echo "$OUT" | jq -c '.session // {}')")
case $PROXY:$PROTO_RUN in :v2ray|:xray) PROXY=$(session_proxy "$(try open dclient sessions --instance "$INSTANCE" | jq -c --arg s "$SESSION" '[.sessions[]? | select(.id == $s)][0] // {}')") ;; esac   # only the proxy protocols ask the session list
[ -z "$PROXY" ] || echo "the session is a SOCKS proxy at $PROXY: reading the exit IP through it" >&2
EXIT_IP=$(exit_ip "$BEFORE_IP" "$PROXY" "$NODE_IP")   # up to 3 reads, 5 s apart
PJ=""; [ -z "$PROXY" ] || PJ="\"proxy\":\"$PROXY\","
if [ "$EXIT_IP" = "$BEFORE_IP" ] || [ "$EXIT_IP" = unknown ]; then
  fail "$E_OTHER" tunnel-failed "exit IP is $EXIT_IP (before: $BEFORE_IP); traffic is not going through the node${PROXY:+ (through the proxy $PROXY)} after 3 reads" \
    "sh direct/disconnect.sh && sh direct/refund.sh" open "A deposit is open in channel $CHANNEL: sh direct/disconnect.sh, then sh direct/refund.sh --yes closes it."
fi
tunnel_ok "$EXIT_IP" "$NODE_IP" "$PROXY" \
  || fail "$E_OTHER" tunnel-failed "exit IP changed from $BEFORE_IP to $EXIT_IP, but $TUN_WHY ($PROTO_RUN)" \
    "sh direct/disconnect.sh && sh direct/refund.sh" open "A deposit is open in channel $CHANNEL: sh direct/disconnect.sh, then sh direct/refund.sh --yes closes it."
[ -z "$TUN_IF" ] || PJ="$PJ\"note\":\"exit IP $EXIT_IP is not the node's listed address $NODE_IP; traffic leaves by interface $TUN_IF\","
summary true connect "sh direct/disconnect.sh" "\"protocol\":\"$PROTO_RUN\",\"systemWide\":$(system_wide),$PJ\"exitIp\":\"$EXIT_IP\",\"beforeIp\":\"$BEFORE_IP\",\"nodeIp\":\"$NODE_IP\",\"node\":\"$NODE\",\"session\":\"$SESSION\",\"channel\":\"$CHANNEL\""
