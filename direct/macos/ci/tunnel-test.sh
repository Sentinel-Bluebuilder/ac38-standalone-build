#!/bin/bash
# ─── direct/macos/ci/tunnel-test.sh: does connect.sh / status.sh tell a tunnel from no tunnel on a real Mac? ───
# CI runner only. No money: the CLI is a shim (reads go to the real one, anything that could sign is refused), the
# public IP comes from a list. The tunnel is REAL: a utun made by the bundled wireguard-go, with the 0/1 + 128.0/1
# routes a full tunnel adds. While it is up the runner has no internet, so it stays up for seconds only.
# Needs: an install with a running daemon whose config names this owner, EV, DEVICE (the device address).
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "CI runner only: this cuts the network for seconds" >&2; exit 3; }
: "${EV:?}" "${DEVICE:?}"
SOCK="/Library/Application Support/sentinel-dvpn/c1/daemon.sock"; TUN=utun77
[ -w "$SOCK" ] || { echo "the socket is not writable: connect would use sudo and skip the shim" >&2; exit 1; }
REAL=$(command -v sentinel-dvpn); REAL_CURL=$(command -v curl); REAL_ROUTE=$(command -v route)
D=$(mktemp -d); BAD=0; GOOD=0; ROUTES=${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct/routes-c1
mkdir "$D/bin"; : > "$D/refused"
cat > "$D/up" <<SH
#!/bin/sh
sudo /Library/SentinelDirect/tools/wireguard-go $TUN >> "$EV/tunnel-up.txt" 2>&1
sudo ifconfig $TUN inet 203.0.113.77 203.0.113.77 up >> "$EV/tunnel-up.txt" 2>&1
sudo route -n add -net 0/1 -interface $TUN >> "$EV/tunnel-up.txt" 2>&1
sudo route -n add -net 128.0/1 -interface $TUN >> "$EV/tunnel-up.txt" 2>&1
SH
# wireguard-go ends when its socket file goes; the utun and its routes go with it
cat > "$D/down" <<SH
#!/bin/sh
sudo rm -f /var/run/wireguard/$TUN.sock
i=0; while ifconfig $TUN >/dev/null 2>&1 && [ \$i -lt 20 ]; do sleep 1; i=\$((i + 1)); done
! ifconfig $TUN >/dev/null 2>&1
SH
cat > "$D/bin/sentinel-dvpn" <<SH
#!/bin/sh
case "\$*" in
  *"client start"*) [ -z "\${TT_TUN:-}" ] || "$D/up"; printf '%s\n' "\$TT_START" ;;
  *"client"*"sessions"*) [ -n "\${TT_SESSIONS:-}" ] || TT_SESSIONS='{"sessions":[]}'; printf '%s\n' "\$TT_SESSIONS" ;;
  "grant search"*) echo '[{"address":"TunnelTestGrant"}]' ;;
  "grant show"*) echo '{"value":{"allowance":100000000}}' ;;
  "channel search"*|"user search"*) echo '[]' ;;
  "key show"*|"node search"*|"node show"*|"wallet balance"*|version*) exec "$REAL" "\$@" ;;
  *) echo "\$*" >> "$D/refused"; echo "error: tunnel-test shim: refused: \$*" >&2; exit 97 ;;
esac
SH
cat > "$D/bin/curl" <<SH
#!/bin/sh
case "\$*" in *api.ipify.org*|*ifconfig.me*)
  n=\$(cat "$D/n" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$D/n"; set -- \$TT_IPS
  [ "\$n" -le "\$#" ] || n=\$#
  shift \$((n - 1)); echo "\$1"; exit 0 ;;
esac
exec "$REAL_CURL" "\$@"
SH
chmod +x "$D/up" "$D/down" "$D/bin/"*
trap '"$D/down"; rm -rf "$D"' EXIT
say() { if [ "$2" = 1 ]; then GOOD=$((GOOD + 1)); echo "$1 | PASS | $3"; else BAD=$((BAD + 1)); echo "$1 | FAIL | $3"; fi; }
# t <case> <exit> <jq test on the last line> [VAR=value …] <command …>
t() {
  local c=$1 wr=$2 q=$3 rc l ok=0; shift 3; rm -f "$D/n"
  env PATH="$D/bin:$PATH" ESCROW=10000000 MAX_PRICE=100 "$@" > "$EV/tun-$c.out" 2> "$EV/tun-$c.err" < /dev/null; rc=$?
  l=$(tail -1 "$EV/tun-$c.out")
  [ "$rc" = "$wr" ] && printf '%s' "$l" | jq -e "$q" > /dev/null 2>&1 && ok=1
  say "$c" $ok "exit=$rc $(printf '%s' "$l" | jq -c '{ok,code,money,systemWide,exitIp,nodeIp,proxy,note,connected,alreadyConnected,error} | with_entries(select(.value != null))' 2>/dev/null | cut -c1-420)"
}
clean() {   # what disconnect.sh would do: the tunnel and the node route connect.sh added
  "$D/down" || say tunnel-down 0 "$TUN is still there"
  [ ! -f "$ROUTES" ] || { while read -r ip; do sudo route -n delete -host "$ip" > /dev/null 2>&1; done < "$ROUTES"; rm -f "$ROUTES"; }
}
fn() { PATH="$1:$PATH" sh -c '. direct/lib.sh; plat_default_route; w=ok; tunnel_ok 203.0.113.8 203.0.113.9 "" || w=$TUN_WHY; echo "DEV=$DEV route=$(plat_route_iface 1.1.1.1) wide=$(system_wide) tunnel_ok=$w"' direct/status.sh 2>/dev/null; }

# ─── the functions, without and with a real utun ───
mkdir "$D/none"; r=$(fn "$D/none")
case $r in "DEV=en"*" route=en"*" wide=false tunnel_ok=traffic still leaves by the normal interface en"*) say fn-no-tunnel 1 "$r" ;; *) say fn-no-tunnel 0 "$r" ;; esac
UPLINK=$(printf '%s' "$r" | sed 's/^DEV=\([^ ]*\).*/\1/')
"$D/up"; r=$(fn "$D/none"); "$D/down" || say tunnel-down 0 "$TUN is still there"
[ "$r" = "DEV=$UPLINK route=$TUN wide=true tunnel_ok=ok" ] && say fn-real-utun 1 "$r" || say fn-real-utun 0 "$r"
r=$(fn "$D/none"); case $r in "DEV=$UPLINK route=$UPLINK wide=false"*) say fn-after-down 1 "$r" ;; *) say fn-after-down 0 "$r" ;; esac
# faults.sh's way of faking the interface: a `route` first on PATH that answers only `-n get 1.1.1.1`
mkdir "$D/fx"; printf '#!/bin/sh\ncase "$*" in "-n get 1.1.1.1") echo "  interface: fx-tun9"; exit 0 ;; esac\nexec %s "$@"\n' "$REAL_ROUTE" > "$D/fx/route"; chmod +x "$D/fx/route"
r=$(fn "$D/fx"); [ "$r" = "DEV=$UPLINK route=fx-tun9 wide=true tunnel_ok=ok" ] && say fn-route-shim 1 "$r" || say fn-route-shim 0 "$r"

# ─── connect.sh: the session starts, the public IP changes ───
WG='{"session":{"id":"tt-1","channel":"TunnelTestChannel","service":"wireguard"}}'
V2='{"session":{"id":"tt-1","channel":"TunnelTestChannel","service":"v2ray","proxy_endpoint":"127.0.0.1:1080"}}'
t ip-changed-no-tunnel 1 '.code == "tunnel-failed" and .money == "open" and (.error | contains("normal interface"))' TT_START="$WG" TT_IPS='203.0.113.7 203.0.113.8' sh direct/connect.sh --yes; clean
t real-tunnel 0 '.ok and .systemWide and (.note | endswith("interface utun77"))' TT_TUN=1 TT_START="$WG" TT_IPS='203.0.113.7 203.0.113.8' sh direct/connect.sh --yes; clean
NIP=$(tail -1 "$EV/tun-real-tunnel.out" | jq -r '.nodeIp // "none"')
t real-tunnel-node-ip 0 '.ok and .systemWide and .exitIp == .nodeIp and (has("note") | not)' TT_TUN=1 TT_START="$WG" TT_IPS="203.0.113.7 $NIP" sh direct/connect.sh --yes; clean
t v2ray-system-wide 0 '.ok and .systemWide and .proxy == "127.0.0.1:1080"' PROTOCOL=v2ray TT_TUN=1 TT_START="$V2" TT_IPS='203.0.113.7 203.0.113.8' sh direct/connect.sh --yes; clean
t v2ray-ssh-warning 2 '.needsConfirm and (.what | contains("SSH"))' PROTOCOL=v2ray SSH_CONNECTION='2001:db8::9 5000 2001:db8::1 22' TT_IPS=203.0.113.7 sh direct/connect.sh

# ─── a session the daemon calls active ───
S='{"sessions":[{"id":"tt-1","status":"active","node":"N1","service":"wireguard","channel":"C1"}]}'
t status-no-tunnel 1 '.code == "tunnel-failed"' TT_SESSIONS="$S" TT_IPS=203.0.113.8 sh direct/status.sh
t already-no-tunnel 1 '.code == "tunnel-failed"' TT_SESSIONS="$S" TT_IPS=203.0.113.8 sh direct/connect.sh
"$D/up"
t status-real-tunnel 0 '.ok and .connected' TT_SESSIONS="$S" TT_IPS=203.0.113.8 sh direct/status.sh
t already-real-tunnel 0 '.ok and .alreadyConnected and .systemWide' TT_SESSIONS="$S" TT_IPS=203.0.113.8 sh direct/connect.sh
clean
[ ! -s "$D/refused" ] && say nothing-signed 1 "the shim refused nothing" || say nothing-signed 0 "refused: $(sort -u "$D/refused" | tr '\n' ';')"
echo "pass=$GOOD fail=$BAD"
if [ $BAD = 0 ]; then echo '{"ok":true,"step":"tunnel-test"}'; else echo '{"ok":false,"step":"tunnel-test","code":"unexpected","money":"none"}'; exit 1; fi
