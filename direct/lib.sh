#!/bin/sh
# ─── direct/lib.sh: shared helpers for the direct/ scripts (sourced, not run) ───
#
# Every script prints each raw command on stderr as "+ <command>" before it runs it, so you can
# copy any step and run it by hand. The LAST stdout line is always one JSON object:
#   success: {"ok":true,"step":"...","next":"...", ...}
#   failure: {"ok":false,"step":"...","code":"...","money":"...","moneyNote":"...","error":"...","next":"..."}
#   preview: {"ok":false,"needsConfirm":true,"step":"...","what":"...","next":"<same command> --yes"}
#
# Exit codes (the same as Path A's devnet-dvpn):
#   0 ok · 1 failed (default) · 2 needs --yes · 3 usage · 4 needs you or your funder: not-funded,
#   spending-limit, no-wallet · 5 refused for safety · 6 rpc-unavailable AND no deposit can be open
# "code" uses Path A's kebab-case names where one exists (docs/DIRECT-REFERENCE.md has the table).
# "money" is exactly one of (Path A's classes):
#   none    nothing was paid (a sent, failed transaction costs only its 5000-lamport fee)
#   open    a deposit (channel escrow) may be open: sentinel-dvpn channel search --owner <owner>
#   unclear not known whether a deposit opened: sentinel-dvpn channel search --owner <owner>
#   refund  no new money spent; unspent escrow is still held: sh direct/refund.sh --yes returns it
# "moneyNote" is one free-text sentence about the same.

INSTANCE_SET=${INSTANCE:+1}   # you set INSTANCE: every "next" keeps it (see carry)
INSTANCE=${INSTANCE:-c1}
NODE_RPC=${RPC_URL:-https://api.devnet.solana.com}
# RPC_URL also steers the upstream CLI (sentinel-dvpn reads SENTINEL_DVPN_RPC_URL), so every read uses the same RPC
[ -z "${RPC_URL:-}" ] || export SENTINEL_DVPN_RPC_URL="$RPC_URL"
DEVICE_KEY_NAME=operator
# PROTOCOL: the service connect.sh asks the market for (node search --service). Checked below, after --help
PROTOCOL_SET=${PROTOCOL:+1}
PROTOCOL=${PROTOCOL:-wireguard}
PROTOCOLS="wireguard amneziawg openvpn v2ray xray hysteria2"   # the order no-nodes tries other protocols in

E_OTHER=1; E_CONFIRM=2; E_USAGE=3; E_OPERATOR=4; E_SAFETY=5; E_NETWORK=6

run() { printf '+ %s\n' "$*" >&2; printf '%s' "$*" > "${LAST_RUN_FILE:-/dev/null}"; "$@"; }

# step <exit> <code> <next> <money> <command...>: a guarded run. On failure the JSON line names
# the code, the failed command, its last stderr lines, and the next command to run.
step() {
  sx=$1; sc=$2; sn=$3; sm=$4; shift 4
  printf '+ %s\n' "$*" >&2
  printf '%s' "$*" > "${LAST_RUN_FILE:-/dev/null}"
  se=$(mktemp)
  "$@" 2>"$se" && { cat "$se" >&2; rm -f "$se"; return 0; }
  st=$?
  cat "$se" >&2
  msg="$* failed (exit $st): $(squash "$(tail -3 "$se")")"
  rm -f "$se"
  fail "$sx" "$sc" "$msg" "$sn" "$sm"
}

# jstr <text>: text for inside a JSON string. Other programs' replies pass through here (the public RPC ends its
# 429 page with \r\n), so every control character goes and a backslash is doubled; a raw one breaks the last line.
jstr() { printf '%s' "$1" | tr '"\n\t\r' "'   " | LC_ALL=C tr -d '\000-\037\177' | sed 's/\\/\\\\/g'; }

# carry <command>: when you set INSTANCE, a "next" keeps it: "sh direct/x.sh" -> "INSTANCE=<i> sh direct/x.sh"
# (also after sudo, env -u and VAR= prefixes). Unchanged when INSTANCE was not set or the command names it already.
carry() {
  case ${INSTANCE_SET:-}:$1 in
    :*|1:*INSTANCE=*) printf '%s' "$1" ;;
    *) printf '%s' "$1" | sed -E "s#(^|[ &;|(])sh direct/#\1INSTANCE=$INSTANCE sh direct/#g" ;;   # -E: GNU and BSD sed
  esac
}

# public_ip [seconds] [socks host:port]: the IPv4 traffic leaves from, or "unknown". api.ipify.org first; when it
# gives no address (down, rate-limited, an error page), ifconfig.me once. Only a dotted IPv4 is taken: a page is
# never an address (connect.sh compares it, and it goes into JSON raw). With a SOCKS endpoint (a V2Ray / Xray
# session: a local proxy; on Linux no system tunnel at all) both are read through that proxy.
public_ip() {
  for pi_url in https://api.ipify.org https://ifconfig.me/ip; do
    if [ -n "${2:-}" ]; then
      pi=$(curl -s -4 -m "${1:-10}" --socks5-hostname "$2" "$pi_url" 2>/dev/null) || pi=""
    else
      pi=$(curl -s -4 -m "${1:-10}" "$pi_url" 2>/dev/null) || pi=""
    fi
    if printf '%s' "$pi" | grep -Eqx '([0-9]{1,3}[.]){3}[0-9]{1,3}'; then echo "$pi"; return 0; fi
    echo "public IP: no address from $pi_url" >&2
  done
  echo unknown
}
# tunnel_ok <exit ip> <node ip> [socks host:port]: 0 = this box's traffic goes through the session (S35). A changed
# public IP alone proves nothing: behind a NAT pool it changes without a tunnel. Proof is one of: the read went
# through the session's SOCKS proxy; the exit IP is the node's own address; the system sends public traffic by another
# interface than the normal one. Normal = DEV (plat_default_route) or IF_BEFORE, the interface before client start (a
# VPN that was already up). Sets TUN_IF (the interface read) and, on 1, TUN_WHY.
tunnel_ok() {
  TUN_IF=""; TUN_WHY=""
  [ -z "${3:-}" ] || return 0
  if [ -n "$2" ] && [ "$1" = "$2" ]; then return 0; fi
  TUN_IF=$(plat_route_iface 1.1.1.1) || TUN_IF=""
  if [ -z "$TUN_IF" ] || [ -z "${DEV:-}" ]; then
    TUN_WHY="the route to 1.1.1.1 cannot be read; it is not proven that traffic goes through the node"; return 1
  fi
  if [ "$TUN_IF" = "$DEV" ] || [ "$TUN_IF" = "${IF_BEFORE:-}" ]; then
    TUN_WHY="traffic still leaves by the normal interface $TUN_IF; it is not going through the node"; return 1
  fi
}
# system_wide: true = all public traffic of this box leaves by another interface than the normal one, not only what is
# sent through a session's SOCKS proxy (S38: V2Ray / Xray are proxy-only on Linux, system-wide on macOS); else false
system_wide() {
  sw_if=$(plat_route_iface 1.1.1.1) || sw_if=""
  if [ -n "$sw_if" ] && [ -n "${DEV:-}" ] && [ "$sw_if" != "$DEV" ] && [ "$sw_if" != "${IF_BEFORE:-}" ]; then echo true; else echo false; fi
}
# routes_node_ip: the node IP of this instance's last connect (the first route connect.sh saved), empty when none
routes_node_ip() {
  rn_f=${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct/routes-$INSTANCE
  if [ -f "$rn_f" ]; then head -n 1 "$rn_f"; fi
}

# exit_ip <before> [socks host:port] [node ip]: the exit IP after a session starts. Up to 3 reads, 5 s apart, until
# one gives an address other than <before> that tunnel_ok accepts: a tunnel or proxy that needs a few more seconds, or
# one throttled read, must not end as tunnel-failed with a deposit open. Prints the last read; the caller checks it.
exit_ip() {
  ei_n=1
  while :; do
    ei_ip=$(public_ip 10 "${2:-}"); ei_why=""
    if [ "$ei_ip" != unknown ] && [ "$ei_ip" != "$1" ]; then
      if tunnel_ok "$ei_ip" "${3:-}" "${2:-}"; then break; fi
      ei_why=", but $TUN_WHY"
    fi
    [ "$ei_n" -lt 3 ] || break
    echo "exit IP read $ei_n of 3: $ei_ip (before: $1)$ei_why; reading again in 5 s" >&2
    sleep 5; ei_n=$((ei_n + 1))
  done
  printf '%s\n' "$ei_ip"
}

# summary <ok> <step> <next> [extra json fields without braces]
summary() {
  extra=${4:-}
  [ -n "$extra" ] && extra=",$extra"
  printf '{"ok":%s,"step":"%s","next":"%s"%s}\n' "$1" "$2" "$(jstr "$(carry "$3")")" "$extra"
}

# fd 3 = the real stdout, so a failure inside $(...) still reaches you; a failure in a subshell
# signals the main script, which then exits with the same code. FAIL_CODE_FILE non-empty = the
# last JSON line was already printed (fail, confirm or an explicit failure line).
exec 3>&1
MAIN_PID=$$
FAIL_CODE_FILE=$(mktemp)
LAST_RUN_FILE=$(mktemp)
MONEY_STATE=none          # what is at risk if the script dies here; connect.sh raises it before client start
PAID_NOTE=""   # what this run already signed and paid in SOL: replaces "Nothing was paid" when money is none
SENT_NEXT=""; SENT_NOTE=""   # sol_send sets both while a sent transaction is not confirmed yet
EXIT_EXTRA=""             # cleanup a script adds (it must not replace the EXIT trap)
trap 'c=$(cat "$FAIL_CODE_FILE" 2>/dev/null); exit "${c:-1}"' USR1
trap 'exit 143' TERM HUP
trap 'exit 130' INT
trap 'on_exit $?' EXIT

# on_exit: the backstop. Any non-zero exit that printed no JSON line (a set -e stop, a kill) still
# ends with one, coded: interrupted (killed: run the same command again) or unknown (a raw stop)
on_exit() {
  rc=$1
  last=$(cat "$LAST_RUN_FILE" 2>/dev/null) || last=""   # before the cleanup, which runs commands of its own
  eval "$EXIT_EXTRA"
  if [ "$rc" != 0 ] && [ ! -s "$FAIL_CODE_FILE" ]; then
    case $MONEY_STATE in none) nx="grep -n -A14 'If something fails' docs/DIRECT-REFERENCE.md" ;; *) nx="sh direct/refund.sh" ;; esac
    case $rc in
      130|143) code=interrupted; msg="stopped by a signal (exit $rc) during: ${last:-start}"; nx="$CMD" ;;
      *) code=unknown; msg="stopped (exit $rc) at: ${last:-start}" ;;
    esac
    if [ -z "$SENT_NOTE" ] && [ "$MONEY_STATE" = none ]; then SENT_NOTE=$PAID_NOTE; fi
    [ -z "$SENT_NEXT" ] || nx=$SENT_NEXT   # stopped while a sent transaction was unconfirmed: look before a rerun
    printf '{"ok":false,"step":"%s","code":"%s","money":"%s","moneyNote":"%s","error":"%s","next":"%s"}\n' \
      "${STEP:-direct}" "$code" "$MONEY_STATE" "$(jstr "${SENT_NOTE:-$(money_note "$MONEY_STATE")}")" "$(jstr "$msg")" "$(jstr "$(carry "$nx")")" >&3
    rc=1
  fi
  rm -f "$FAIL_CODE_FILE" "$LAST_RUN_FILE"
  exit "$rc"
}

money_note() { # money_note <class>
  case $1 in
    none) echo "Nothing was paid." ;;
    open) echo "A deposit may be open: sentinel-dvpn channel search --owner <owner> lists it; sh direct/refund.sh --yes closes it." ;;
    unclear) echo "It is not known whether a deposit was opened: sentinel-dvpn channel search --owner <owner> lists it." ;;
    refund) echo "No new money was spent; the unused part of a deposit is still held: sh direct/refund.sh --yes returns it." ;;
  esac
}

# fail <exit> <code> <message> <next> [money class: none|open|unclear|refund] [moneyNote]
fail() {
  cls=${5:-none}
  note=${6:-}
  if [ -z "$note" ] && [ "$cls" = none ]; then note=$PAID_NOTE; fi
  [ -n "$note" ] || note=$(money_note "$cls")
  echo "error: $3" >&2
  printf '{"ok":false,"step":"%s","code":"%s","money":"%s","moneyNote":"%s","error":"%s","next":"%s"}\n' \
    "${STEP:-direct}" "$2" "$cls" "$(jstr "$note")" "$(jstr "$3")" "$(jstr "$(carry "$4")")" >&3
  echo "$1" > "$FAIL_CODE_FILE"
  kill -USR1 "$MAIN_PID" 2>/dev/null || true
  exit "$1"
}

# need <tool>: tool-missing (exit 3) whose next installs exactly that tool (plat_pkg_hint: an apt line on Linux;
# the Sentinel binaries: install.sh again)
need() {
  # on PATH AND usable (plat_tool_ok: macOS refuses /usr/bin/python3 when it is only the Command Line Tools stub)
  command -v "$1" >/dev/null 2>&1 && plat_tool_ok "$1" && return 0
  case $1 in
    sentinel-dvpn|sentinel-dvpnd) nd_next="sudo sh direct/install.sh" ;;
    *) nd_next=$(plat_pkg_hint "$1") ;;
  esac
  if command -v "$1" >/dev/null 2>&1; then nd_why="$1 at $(command -v "$1") is not usable here"; else nd_why="$1 not found on PATH"; fi
  fail "$E_USAGE" tool-missing "$nd_why" "$nd_next"
}

# ─── platform layer: every OS-specific command lives in a plat_* function ───
# These are the Linux bodies. On macOS, direct/macos/platform.sh is sourced after them and
# redefines what differs. Rules for every plat_* function: a command that changes the box runs through run()
# (so its raw form is printed as "+ <command>"), nothing else goes to stdout unless the function's job is to
# print a value, and it returns the command's exit code: the caller turns a failure into the JSON line.
plat_paths() {      # sets IHOME (instance dir), SOCK, CFG, SVC_LOG (empty: the log is the journal)
  IHOME=/var/lib/sentinel-dvpn/$INSTANCE
  SOCK=$IHOME/daemon.sock
  CFG=$IHOME/config.toml
  SVC_LOG=""
}
plat_svc_active() { systemctl is-active --quiet "sentinel-dvpnd@$INSTANCE.service"; }
plat_svc_start() { run sudo sentinel-dvpnd service start --instance "$INSTANCE"; }
plat_svc_reset() { run sudo systemctl reset-failed "sentinel-dvpnd@$INSTANCE.service"; }
plat_svc_log() { sudo journalctl -u "sentinel-dvpnd@$INSTANCE" -n "${1:-20}" --no-pager 2>/dev/null; }
plat_svc_log_cmd() { printf 'sudo journalctl -u sentinel-dvpnd@%s -n %s' "$INSTANCE" "${1:-20}"; }
# command strings for a "next" (macOS: launchctl, its own trusted daemon copy)
plat_dvpnd_bin() { command -v sentinel-dvpnd; }
plat_svc_start_cmd() { printf 'sudo sentinel-dvpnd service start --instance %s' "$INSTANCE"; }
plat_svc_restart_cmd() { printf 'sudo sentinel-dvpnd service restart --instance %s' "$INSTANCE"; }
plat_doctor_cmd() { printf 'sudo sentinel-dvpnd doctor --instance %s' "$INSTANCE"; }
# plat_svc_path: the PATH the daemon service runs with (its LookPath finds the protocol programs there): our
# root-owned V2Ray / Xray / Hysteria2 folders FIRST (each its own folder: V2Ray and Xray ship different geoip/geosite
# under the same names; first, so a same-named program elsewhere never runs as root in their place), then the system.
# install.sh writes exactly this into the service (plat_svc_install); the doctor check runs with it.
PROTO_ROOT=/usr/local/lib/sentinel-direct
plat_svc_path() {
  sp=""
  for sp_d in v2ray xray hysteria2; do [ ! -d "$PROTO_ROOT/$sp_d" ] || sp="$sp$PROTO_ROOT/$sp_d:"; done
  printf '%s/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' "$sp"
}
# plat_svc_install: register sentinel-dvpnd@<instance> (the daemon's own systemd template + socket), then give it
# plat_svc_path: in the unit's EnvironmentFile when it has one (that file overrides Environment=), else in a drop-in.
# Root. Not started here (the daemon refuses to start until the grant exists)
plat_svc_install() {
  run sentinel-dvpnd service install --instance "$INSTANCE" >&2 || return 1
  si_p=$(plat_svc_path)
  si_ef=$(systemctl cat "sentinel-dvpnd@$INSTANCE.service" 2>/dev/null | sed -n 's/^EnvironmentFile=-\{0,1\}//p' | sed "s/%i/$INSTANCE/g" | tail -1)
  if [ -n "$si_ef" ]; then
    printf '+ write PATH=%s to %s\n' "$si_p" "$si_ef" >&2
    install -d -m 755 "$(dirname "$si_ef")" && printf '# Written by direct/install.sh\nPATH=%s\n' "$si_p" > "$si_ef.new" \
      && chmod 644 "$si_ef.new" && mv -f "$si_ef.new" "$si_ef" || return 1
  else
    si_d=/etc/systemd/system/sentinel-dvpnd@$INSTANCE.service.d
    printf '+ write Environment=PATH=%s to %s/50-sentinel-direct.conf\n' "$si_p" "$si_d" >&2
    install -d -m 755 "$si_d" && printf '# Written by direct/install.sh\n[Service]\nEnvironment="PATH=%s"\n' "$si_p" > "$si_d/50-sentinel-direct.conf.new" \
      && mv -f "$si_d/50-sentinel-direct.conf.new" "$si_d/50-sentinel-direct.conf" || return 1
  fi
  run systemctl daemon-reload >&2
}
# plat_sha256_check SUMS DIR: every file SUMS lists must be in DIR with that hash (a listed file that is missing
# fails too: nothing listed is skipped). Prints one line per file on stderr
plat_sha256_check() {
  sc_n=0
  while read -r sc_h sc_f; do
    [ -n "$sc_h" ] || continue
    sc_f=${sc_f#\*}
    [ -f "$2/$sc_f" ] || { echo "$sc_f: MISSING from $2" >&2; return 1; }
    printf '+ sha256sum %s\n' "$2/$sc_f" >&2
    sc_got=$(sha256sum "$2/$sc_f" | awk '{print $1}')
    [ "$sc_got" = "$sc_h" ] || { echo "$sc_f: FAILED (want $sc_h, got $sc_got)" >&2; return 1; }
    echo "$sc_f: OK" >&2; sc_n=$((sc_n + 1))
  done < "$1"
  [ $sc_n -gt 0 ]
}
# ─── plat_pkgs <bundle dir>: the protocol programs (Debian / Ubuntu, apt; root) ───
# As the Linux app (resources/scripts/install-deps.sh, its deps.lock.json): WireGuard, OpenVPN and nftables (the
# kill switch) from the distribution; AmneziaWG from ppa:amnezia/ppa on Ubuntu, else the same pinned upstream
# commits built with DKMS; V2Ray / Xray / Hysteria2 from the bundle into PROTO_ROOT/<name>/. SKIP_PROTOCOLS
# (space-separated) leaves protocols out. Prints progress on stderr; returns non-zero on the first failure
plat_awg_ok() {   # awg + awg-quick of amneziawg-tools 1.5+, and the module loaded or built for this kernel
  command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1 || return 1
  awg --version 2>/dev/null | grep -q '^amneziawg-tools' || return 1
  lsmod 2>/dev/null | grep -q '^amneziawg' && return 0
  [ "$(modinfo -F vermagic amneziawg 2>/dev/null | awk '{print $1}')" = "$(uname -r)" ]
}
AWG_TOOLS_SHA=ee0f0a9aa34ff0a0da4b3433b9512781cfe02843   # = the Linux app's install-deps.sh (what ppa:amnezia builds)
AWG_TOOLS_SUM=22438f231d39ea27e4bdc69707ec3103357f3cecc9ad3eecba18a61e5b39c9b9
AWG_KMOD_SHA=4569c4c67f3a57414969260cafbbd04694fbaae0
AWG_KMOD_SUM=6d7608935adbcdd4c6e9fed705951e2ee85311ac212a8e8f1274abcf9b06f83e
plat_awg_source() {
  as_t=$(mktemp -d) || return 1
  run apt-get install -y -qq build-essential dkms curl ca-certificates "linux-headers-$(uname -r)" >&2 || { rm -rf "$as_t"; return 1; }
  for as_x in "amneziawg-tools $AWG_TOOLS_SHA $AWG_TOOLS_SUM tools" "amneziawg-linux-kernel-module $AWG_KMOD_SHA $AWG_KMOD_SUM kmod"; do
    set -- $as_x
    run curl -fsSL --retry 3 -m 120 -o "$as_t/$4.tgz" "https://github.com/amnezia-vpn/$1/archive/$2.tar.gz" >&2 \
      && echo "$3  $as_t/$4.tgz" | sha256sum -c - >&2 && tar -xzf "$as_t/$4.tgz" -C "$as_t" || { rm -rf "$as_t"; return 1; }
  done
  as_tools=$as_t/amneziawg-tools-$AWG_TOOLS_SHA/src; as_k=$as_t/amneziawg-linux-kernel-module-$AWG_KMOD_SHA/src
  # the Linux app's fix for distro 7.0 kernels and the EL9 timer rename: the same two compat.h edits as install-deps.sh
  sed -i 's|^#define setup_udp_tunnel_sock(net, sk, sock_cfg) setup_udp_tunnel_sock(net, sk->sk_socket, sock_cfg)$|#ifndef AWG_UDP_TUNNEL_TAKES_SOCK\n&\n#endif|' "$as_k/compat/compat.h"
  printf '%s\n' "ccflags-y += \$(shell grep -qs 'setup_udp_tunnel_sock.struct net .net, struct sock .sk' \$(srctree)/include/net/udp_tunnel.h && echo -DAWG_UDP_TUNNEL_TAKES_SOCK)" >> "$as_k/Kbuild"
  sed -i 's|^#define timer_container_of from_timer$|#ifndef timer_container_of\n&\n#endif|' "$as_k/compat/compat.h"
  as_rc=0
  run make -C "$as_tools" >&2 && run make -C "$as_tools" install PREFIX=/usr WITH_WGQUICK=yes WITH_SYSTEMDUNITS=yes WITH_BASHCOMPLETION=no >&2 || as_rc=1
  if [ $as_rc = 0 ]; then
    if dkms status -m amneziawg -v 1.0.0 2>/dev/null | grep -q .; then run dkms remove -m amneziawg -v 1.0.0 --all >&2 || as_rc=1; fi
    [ $as_rc != 0 ] || { run make -C "$as_k" dkms-install >&2 && run dkms add -m amneziawg -v 1.0.0 >&2 \
      && run dkms build -m amneziawg -v 1.0.0 >&2 && run dkms install -m amneziawg -v 1.0.0 >&2; } || as_rc=1
  fi
  rm -rf "$as_t"
  return $as_rc
}
plat_pkgs() {
  pk_b=$1; pk_skip=" ${SKIP_PROTOCOLS:-} "
  command -v apt-get >/dev/null 2>&1 || { echo "only apt (Debian / Ubuntu) is supported by direct/install.sh today" >&2; return 1; }
  export DEBIAN_FRONTEND=noninteractive
  pk_list=""
  command -v jq >/dev/null 2>&1 || pk_list="$pk_list jq"
  command -v curl >/dev/null 2>&1 || pk_list="$pk_list curl"
  command -v python3 >/dev/null 2>&1 || pk_list="$pk_list python3"
  PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin" command -v nft >/dev/null 2>&1 || pk_list="$pk_list nftables"
  case $pk_skip in *" wireguard "*) ;; *) { command -v wg && command -v wg-quick; } >/dev/null 2>&1 || pk_list="$pk_list wireguard-tools" ;; esac
  case $pk_skip in *" openvpn "*) ;; *) PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin" command -v openvpn >/dev/null 2>&1 || pk_list="$pk_list openvpn" ;; esac
  if [ -n "$pk_list" ]; then
    run apt-get update -qq >&2 || return 1
    # shellcheck disable=SC2086
    run apt-get install -y -qq $pk_list >&2 || return 1
  else
    echo "packages: jq curl python3 nftables wireguard-tools openvpn already installed" >&2
  fi
  case $pk_skip in *" amneziawg "*) ;; *)
    if plat_awg_ok; then echo "amneziawg: tools and kernel module ready" >&2
    else
      if [ "$(. /etc/os-release 2>/dev/null; echo "${ID:-}")" = ubuntu ] && ! grep -rqs 'amnezia/ppa' /etc/apt/sources.list.d/; then
        run apt-get install -y -qq software-properties-common >&2 && run add-apt-repository -y ppa:amnezia/ppa >&2 \
          || echo "ppa:amnezia/ppa could not be added; building AmneziaWG from the pinned source" >&2
      fi
      run apt-get update -qq >&2 || return 1
      if apt-cache policy amneziawg-tools 2>/dev/null | grep -q 'Candidate: [0-9]'; then
        run apt-get install -y -qq "linux-headers-$(uname -r)" amneziawg amneziawg-tools >&2 \
          || { echo "the PPA's amneziawg did not install; building from the pinned source" >&2; plat_awg_source || return 1; }
      else
        plat_awg_source || return 1
      fi
      run modprobe amneziawg >&2 || echo "modprobe amneziawg failed: the daemon's doctor check below decides" >&2
    fi ;;
  esac
  [ -n "$pk_b" ] || return 0
  install -d -m 755 "$PROTO_ROOT" || return 1
  for pk_d in v2ray xray hysteria2; do
    case $pk_skip in *" $pk_d "*) continue ;; esac
    [ -d "$pk_b/$pk_d" ] || { echo "bundle $pk_b has no $pk_d/" >&2; return 1; }
    rm -rf "$PROTO_ROOT/$pk_d.new" && run cp -R "$pk_b/$pk_d" "$PROTO_ROOT/$pk_d.new" >&2 && chown -R root:root "$PROTO_ROOT/$pk_d.new" \
      && chmod -R go-w "$PROTO_ROOT/$pk_d.new" && rm -rf "$PROTO_ROOT/$pk_d" && mv "$PROTO_ROOT/$pk_d.new" "$PROTO_ROOT/$pk_d" || return 1
  done
}
plat_default_route() {   # sets GW and DEV (empty when there is no default route)
  GW=$(ip route show default 2>/dev/null | awk '{print $3; exit}') || GW=""
  DEV=$(ip route show default 2>/dev/null | awk '{print $5; exit}') || DEV=""
}
plat_route_show_cmd() { printf 'ip route show default'; }
# plat_route_iface <ip>: the interface traffic to that address uses now (policy rules included); empty when unreadable
plat_route_iface() { ip route get "$1" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'; }
plat_route_add() { run sudo ip route replace "$1/32" via "$GW" dev "$DEV"; }   # after plat_default_route
plat_route_add_cmd() { printf 'sudo ip route replace %s/32 via %s dev %s' "$1" "$GW" "$DEV"; }
plat_route_del() { run sudo ip route del "$1/32"; }
plat_tunnel_up() { ip -br link 2>/dev/null | awk -v t="dvpn-$INSTANCE" '$1==t{f=1} END{exit !f}'; }
plat_tunnel_name() { printf 'interface dvpn-%s' "$INSTANCE"; }
plat_svc_installed() { [ -f /etc/systemd/system/sentinel-dvpnd@.service ] || systemctl cat "sentinel-dvpnd@$INSTANCE" >/dev/null 2>&1; }
plat_svc_stop() { run sudo systemctl stop "sentinel-dvpnd@$INSTANCE.socket" "sentinel-dvpnd@$INSTANCE.service"; }   # the socket too: it would start the daemon again
# stop + start, not "service restart": that leaves the socket unit alone, and direct-v1's socket has another path. After
# an upgrade the new daemon would get no socket from systemd and fail on "mkdir /run/sentinel-dvpn: read-only file system".
plat_svc_restart() { plat_svc_stop && run sudo sentinel-dvpnd service start --instance "$INSTANCE"; }
plat_bin_dir() { printf '/usr/local/bin'; }
plat_install_bin() { run install -m 0755 "$1" "/usr/local/bin/$2"; }   # plat_install_bin <src> <name>; root
plat_link_cli() { return 0; }    # Linux: the binaries are in /usr/local/bin already
plat_pf_clean() { return 0; }    # macOS pf anchor only
plat_sed_i() { sed -i "$@"; }    # plat_sed_i <expr> <file>
plat_user_home() { getent passwd "$1" | cut -d: -f6; }
plat_user_group() { id -gn "$1"; }
plat_group_add() { run usermod -aG sentinel-dvpn "$1"; }
plat_group_add_cmd() { printf 'sudo usermod -aG sentinel-dvpn %s' "$1"; }
plat_resolve_ipv4() { getent ahostsv4 "$1" | awk 'NR==1{print $1}'; }
plat_mode() { stat -c %a "$1"; }
plat_b64() { base64 -w0; }
plat_shred() { shred -u "$1"; }   # a temporary copy of a secret key: overwrite, then delete
plat_tool_ok() { return 0; }   # Linux: on PATH is usable
# time conversions in UTC: GNU date (-d) first, then BSD/macOS date (-r / -j -f); neither = say so, return 1
plat_epoch_iso() {   # <unix seconds> -> 2026-12-11T15:08:00Z
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || { echo "date: cannot format epoch $1" >&2; return 1; }
}
plat_iso_epoch() {   # 2026-12-11T15:08:00Z -> <unix seconds>
  date -u -d "$1" +%s 2>/dev/null || date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null \
    || { echo "date: cannot parse $1" >&2; return 1; }
}
plat_pkg_hint() {
  case $1 in
    wg) printf 'sudo apt-get install -y wireguard-tools' ;;
    *) printf 'sudo apt-get install -y %s' "$1" ;;
  esac
}
# plat_protocol_bins <protocol>: the programs the daemon looks up on PATH for it (go-sdk service.Binaries)
plat_protocol_bins() {
  case $1 in
    wireguard) echo "wg wg-quick" ;;
    amneziawg) echo "awg awg-quick" ;;
    *) echo "$1" ;;
  esac
}
# plat_protocol_present <protocol>: 0 when every program is on the service PATH; else prints the missing names, 1
plat_protocol_present() {
  pp_miss=""
  for pp_b in $(plat_protocol_bins "$1"); do
    PATH="$(plat_svc_path):$PATH" command -v "$pp_b" >/dev/null 2>&1 || pp_miss="$pp_miss $pp_b"
  done
  [ -z "$pp_miss" ] && return 0
  echo "${pp_miss# }"; return 1
}

# ─── how this script was run, so a "next" can repeat it exactly ───
CMD_BASE="sh direct/$(basename "$0")"
CMD_PRE="${NODE:+NODE=$NODE }"
# connect.sh repeats the PROTOCOL you set (only a valid one: a bad value stops below with usage)
case $CMD_BASE:${PROTOCOL_SET:-}:" $PROTOCOLS " in
  *connect.sh:1:*" $PROTOCOL "*|*fund-request.sh:1:*" $PROTOCOL "*|*fund-device.sh:1:*" $PROTOCOL "*) CMD_PRE="PROTOCOL=$PROTOCOL $CMD_PRE" ;;
esac
# ... and the money settings you set: a retry or the --yes after a preview must pay what was shown, not the
# defaults (an rpc-busy retry without ESCROW would deposit a whole GB). Valid values only: a bad one stops in
# connect.sh with usage and a next that unsets it.
case $CMD_BASE in
  *connect.sh|*fund-request.sh|*fund-device.sh)   # fund-device only passes them on, to its next
    for cv_n in UNITS ESCROW ALLOWANCE; do
      eval "cv_v=\${$cv_n:-}"
      case $cv_v in ''|0*|*[!0-9]*) ;; *) CMD_PRE="$cv_n=$cv_v $CMD_PRE" ;; esac
    done
    if printf '%s' "${MAX_PRICE:-}" | grep -Eq '^([0-9]+([.][0-9]{1,6})?|[.][0-9]{1,6})$'; then CMD_PRE="MAX_PRICE=$MAX_PRICE $CMD_PRE"; fi ;;
esac
CMD="$CMD_PRE$CMD_BASE"
for a in "$@"; do case $a in *[!A-Za-z0-9._=/-]*) CMD="$CMD '$a'" ;; *) CMD="$CMD $a" ;; esac; done

# INSTANCE goes into paths and every "next": letters, digits, - and _ only (usage, exit 3)
case $INSTANCE in
  *[!A-Za-z0-9_-]*) INSTANCE_SET=""; fail "$E_USAGE" usage "INSTANCE must be letters, digits, - or _ (got $INSTANCE)" "env -u INSTANCE $CMD" none ;;
esac

# --help / -h on any script: print its header comment, then one JSON line whose next is the preview to run
for a in "$@"; do
  case $a in --help|-h)
    sed -n '2,/^set -eu/p' "$0" | sed -e '/^set -eu/d' -e 's/^# \{0,1\}//'
    case $CMD_BASE in
      *install.sh) hn="sudo $CMD_BASE" ;;
      *close-all.sh) hn="sh direct/refund.sh" ;;   # close-all needs --to <wallet>; refund.sh previews what is still held
      *) hn=$CMD_BASE ;;
    esac
    printf '{"ok":true,"step":"help","next":"%s"}\n' "$(jstr "$(carry "$hn")")"
    exit 0 ;;
  esac
done

# Path B (direct/*.sh) runs on Linux (the plat_* bodies above) and macOS (direct/macos/platform.sh redefines
# them). Windows has direct/*.ps1. Anything else: the app (Path A)
LIB_DIR=${HERE:-$(dirname "$0")}
case $(uname -s) in
  Linux) ;;
  Darwin)
    [ -f "$LIB_DIR/macos/platform.sh" ] || fail "$E_OTHER" unsupported-os \
      "this host is macOS but $LIB_DIR/macos/platform.sh is missing: unpack the release again; nothing was run" "ls -l direct" none
    . "$LIB_DIR/macos/platform.sh" ;;
  *) fail "$E_OTHER" unsupported-os \
       "this host is $(uname -s): Path B (direct/) runs on Linux and macOS; nothing was run. Use the app (Path A): https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet" \
       "grep -n unsupported-os docs/DIRECT-REFERENCE.md" none ;;
esac
plat_paths

# PROTOCOL: one of the 6 services (usage, exit 3). Set on any script, it must still be valid
case " $PROTOCOLS " in
  *" $PROTOCOL "*) ;;
  *) PROTOCOL_SET=""; fail "$E_USAGE" usage "PROTOCOL must be one of: $PROTOCOLS (got $PROTOCOL)" "env -u PROTOCOL $CMD" none ;;
esac

# ─── confirm gate: anything that signs previews first ───
YES=${YES:-0}
# parse_args "$@": --yes/-y, plus the script's own ARGS_BOOL (e.g. "--revoke") and ARGS_VAL (e.g. "--sol --to")
# flags. A value flag takes "--sol 0.02" or "--sol=0.02" and sets ARG_sol. Anything else: usage (exit 3)
parse_args() {
  pa_want=""
  for a in "$@"; do
    if [ -n "$pa_want" ]; then
      case $a in -*) fail "$E_USAGE" usage "$pa_want needs a value" "$CMD_BASE --help" none ;; esac
      eval "ARG_$(printf '%s' "${pa_want#--}" | tr - _)=\$a"; pa_want=""; continue
    fi
    case $a in
      --yes|-y) YES=1 ;;
      --*=*) pa_f=${a%%=*}
             case " ${ARGS_VAL:-} " in *" $pa_f "*) ;; *) fail "$E_USAGE" usage "unknown option $pa_f" "$CMD_BASE --help" none ;; esac
             pa_v=${a#*=}; [ -n "$pa_v" ] || fail "$E_USAGE" usage "$pa_f needs a value" "$CMD_BASE --help" none
             eval "ARG_$(printf '%s' "${pa_f#--}" | tr - _)=\$pa_v" ;;
      *) case " ${ARGS_VAL:-} " in
           *" $a "*) pa_want=$a ;;
           *) case " ${ARGS_BOOL:-} " in
                *" $a "*) eval "ARG_$(printf '%s' "${a#--}" | tr - _)=1" ;;
                *) fail "$E_USAGE" usage "unknown option or argument: $a" "$CMD_BASE --help" none ;;
              esac ;;
         esac ;;
    esac
  done
  [ -z "$pa_want" ] || fail "$E_USAGE" usage "$pa_want needs a value" "$CMD_BASE --help" none
}

# ─── who gets paid: every preview lists it (S6) ───
# payee <role> <to> <tDVPN base units> <lamports> <comes back: yes|no|unspent-part> <payer: owner|device|program>
#   role: deposit, transfer, rent, refund (money coming back to you)
# fee_tx <n>: n more transactions this step sends; each has one signature = 5000 lamports
# Rent: what the network asks now for a grant (201 bytes), a channel (299) and a user account (117), read by rent_now
# before a preview. These are the fallback, measured on devnet 2026-11-20: higher than today's, so never too low.
RENT_GRANT=1671320; RENT_CHANNEL=2169160; RENT_USER=1244600
RENT_SRC="measured on devnet 2026-11-20"
# rent_now: one batched getMinimumBalanceForRentExemption read; a failed read keeps the fallback and never fails
rent_now() {
  rn_j=$(sol_rpc '[{"jsonrpc":"2.0","id":1,"method":"getMinimumBalanceForRentExemption","params":[201]},{"jsonrpc":"2.0","id":2,"method":"getMinimumBalanceForRentExemption","params":[299]},{"jsonrpc":"2.0","id":3,"method":"getMinimumBalanceForRentExemption","params":[117]}]' 2>/dev/null) || rn_j=""
  rn_v=$(printf '%s' "$rn_j" | jq -r 'if type == "array" and length == 3 and all(.[]; (.result | type) == "number" and .result > 0)
    then (sort_by(.id) | map(.result | tostring) | join(" ")) else empty end' 2>/dev/null) || rn_v=""
  if [ -n "$rn_v" ]; then
    set -- $rn_v; RENT_GRANT=$1; RENT_CHANNEL=$2; RENT_USER=$3; RENT_SRC="read from the network now"
  else
    echo "rent: the network did not answer the rent read; the preview uses the amounts measured on devnet 2026-11-20 (higher than today's)" >&2
    RENT_SRC="measured on devnet 2026-11-20 (the network did not answer)"
  fi
}
# sol <lamports>: SOL with 9 decimals
sol() { awk -v l="$1" 'BEGIN { printf "%.9f", l / 1000000000 }'; }
# acct_lamports <fallback> <address...>: the lamports these accounts hold now (an old account can hold an old rent),
# summed; an account the read does not return counts as <fallback>. Never fails.
acct_lamports() {
  al_f=$1; shift; al_n=$#
  [ "$al_n" -gt 0 ] || { echo 0; return 0; }
  al_a=$(printf '"%s",' "$@"); al_a=${al_a%,}
  al_j=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getMultipleAccounts\",\"params\":[[$al_a],{\"encoding\":\"base64\",\"dataSlice\":{\"offset\":0,\"length\":0}}]}" 2>/dev/null) || al_j=""
  al_s=$(printf '%s' "$al_j" | jq -r --argjson f "$al_f" --argjson n "$al_n" \
    'if (.result.value | type) == "array" and (.result.value | length) == $n then [.result.value[] | if . == null or (.lamports // 0) == 0 then $f else .lamports end] | add else empty end' 2>/dev/null) || al_s=""
  [ -n "$al_s" ] || { echo "rent: could not read the accounts' own lamports; counting $al_f each" >&2; al_s=$((al_n * al_f)); }
  echo "$al_s"
}
PROGRAM_ID=${PROGRAM_ID:-J52dyXW3a6mkatvrQct3fo6dA9vqUtcsdBt5gGqrTBXs}   # the devnet build id (sentinel-dvpn version)
PAYEES=""; FEE_TX=0; RENT=0
payee() {
  [ -n "$PAYEES" ] && PAYEES="$PAYEES,"
  PAYEES="$PAYEES{\"role\":\"$1\",\"to\":\"$2\",\"payer\":\"$6\",\"baseUnits\":$3,\"tdvpn\":\"$(tdvpn "$3")\",\"lamports\":$4,\"comesBack\":\"$5\"}"
  case $1 in rent) RENT=$((RENT + $4)) ;; esac
}
fee_tx() { FEE_TX=$((FEE_TX + $1)); }

# confirm <what> <command line to repeat>: the preview line (exit 2) with what, payees, fee and rent
confirm() {
  [ "$YES" = 1 ] && return 0
  cw=$(key_mode_problem); cwj=""
  [ -z "$cw" ] || cwj=",\"warnings\":[\"$(jstr "$cw"); --yes refuses (insecure-key) until then\"]"
  printf '{"ok":false,"needsConfirm":true,"step":"%s","what":"%s","payees":[%s],"feeLamports":%s,"feeSource":"%s","rentLamports":%s,"rentSource":"%s"%s,"next":"%s --yes"}\n' \
    "${STEP:-direct}" "$(jstr "$1")" "$PAYEES" "$((FEE_TX * 5000))" \
    "fixed: 5000 lamports per signature, $FEE_TX transaction(s) with one signature each${FEE_NOTE:+; $FEE_NOTE}" \
    "$RENT" "$RENT_SRC: grant $RENT_GRANT, channel $RENT_CHANNEL, user account $RENT_USER lamports${RENT_SRC_MORE:-}" \
    "$cwj" "$(jstr "$(carry "$2")")" >&3
  echo "$E_CONFIRM" > "$FAIL_CODE_FILE"
  exit "$E_CONFIRM"
}

# ─── upstream error -> code / exit / money / next ───
# classify <error text> <money class if the outcome is not known: none|open|unclear|refund>
# A program error, a failed simulation or a refusal before sending proves that this call moved no tDVPN: unclear
# becomes none ($z). A deposit the caller already knows about (open, refund) is never talked away. Any other error
# keeps $m. Program errors are matched by number only where one is printed as such (prog_code), never as digits
# somewhere in the text: "escrow 16000000" is not error 6000.
classify() {
  t=$1; m=${2:-none}
  # money not known: refund.sh's preview lists every channel that holds a deposit and what it would do
  CHECK="sh direct/refund.sh"
  case $m in open|refund) z=$m; xu=$E_OTHER ;; *) z=none; xu=$E_USAGE ;; esac   # exit 3 only with money none
  if is_rpc_busy "$t"; then busy=busy; else busy=""; fi
  case "#$(prog_code "$t")#$busy# $t" in
    *[Ii]ndeterminate*)   # the SDK sent the transaction and could not learn its fate: never none, never a rerun
      [ "$m" != none ] || m=unclear
      fail "$E_OTHER" unknown "$t" "$CHECK" "$m" ;;
    *InvalidAccountForFee*)
      fail "$E_OTHER" device-sol "$t" "sh direct/fund-device.sh --sol 0.02 --yes && $CMD" "$z" ;;
    *"insufficient lamports"*|*"insufficient funds"*)
      fail "$E_OPERATOR" not-funded "$t" "sh direct/fund-request.sh" "$z" ;;
    "#6024#"*|*AmountExceedsAllowance*)
      fail "$E_OPERATOR" spending-limit "$t" "$(raise_cap_cmd)" "$z" ;;
    "#6045#"*|*GrantExpired*|"#6046#"*|*PermissionNotGranted*|"#6047#"*|*GrantTargetMismatch*|"#6000#"*|*"Error Code: Unauthorized"*)
      fail "$E_OTHER" device-permission "$t" "sh direct/refund.sh --revoke --yes && sh direct/connect.sh --yes" "$z" ;;
    "#6001#"*|*OperationPaused*)
      fail "$E_OTHER" service-down "$t" "sentinel-dvpn program status" "$z" ;;
    "#6015#"*|*NodeNotListed*|"#6042#"*|*NodeReopened*)
      fail "$E_OTHER" node-gone "$t" "env -u NODE sh direct/connect.sh" "$z" ;;
    "#6016#"*|*NodeNotLive*)
      fail "$E_OTHER" node-stale "$t" "env -u NODE sh direct/connect.sh" "$z" ;;
    "#6017#"*|*NodePriceChanged*)
      fail "$E_OTHER" price-changed "$t" "$CMD" "$z" ;;
    "#6035#"*|*GraceNotElapsed*)
      fail "$E_OTHER" close-wait "$t" "sh direct/refund.sh" refund ;;
    "#6033#"*|*ChannelNotClosing*)
      fail "$E_OTHER" not-closing "$t" "sh direct/refund.sh --yes" refund ;;
    "#6032#"*|*ChannelNotOpen*)
      fail "$E_OTHER" deposit-unusable "$t" "sh direct/connect.sh --yes" refund ;;
    "#6023#"*|*BalanceZero*)
      fail "$E_OTHER" nothing-to-withdraw "$t" "sh direct/refund.sh" refund ;;
    *"escrow below node minimum"*)   # W77: the daemon refused before any deposit: nothing was sent
      fail "$xu" escrow-below-minimum "$t" "env -u ESCROW sh direct/connect.sh" "$z" ;;
    *"not the voucher signer"*)   # the deposit was opened by another device key: only its vouchers count
      fail "$E_OTHER" deposit-unusable "$t" "sh direct/refund.sh" "$z" ;;
    *"binary not found"*|*"missing on PATH"*|*"executable file not found"*)   # go-sdk ErrBinaryNotFound / preflight
      if [ "$m" = none ]; then
        fail "$E_USAGE" protocol-missing "$t" "sudo sh direct/install.sh && $CMD" none
      fi
      fail "$E_OTHER" protocol-missing "$t" "sudo sh direct/install.sh && $CHECK" "$m" ;;
    *"a session is already active"*)
      fail "$E_OTHER" session-active "$t" "sh direct/status.sh" "$z" ;;   # look first: it may be another run's session (K13 class)
    *"no active session"*)
      fail "$E_OTHER" no-session "$t" "sentinel-dvpn client sessions --instance $INSTANCE" "$z" ;;
    *"accepts "*" arg"*|*"unknown flag"*|*"unknown command"*|*"is required"*|*"required flag"*)
      if [ "$m" = none ]; then
        fail "$E_USAGE" usage "$t" "$CMD_BASE --help" none
      fi
      fail "$E_OTHER" usage "$t" "$CHECK" "$m" ;;
    *ConstraintSeeds*|"#2006#"*|*ConstraintAddress*|"#2012#"*)
      fail "$E_OTHER" wrong-account "$t" "grep -n -A1 wrong-account docs/DIRECT-REFERENCE.md" "$z" ;;
    *daemon.sock*|*"code = Unavailable"*)
      if [ "$m" = none ]; then
        fail "$E_OTHER" daemon-unavailable "$t" "$(plat_svc_start_cmd) && $CMD" none
      fi
      fail "$E_OTHER" daemon-unavailable "$t" "$CHECK" "$m" ;;
    "#"*"#busy#"*)
      if [ "$m" = none ]; then
        fail "$E_NETWORK" rpc-busy "$t" "sleep 30 && $CMD" none
      fi
      fail "$E_OTHER" rpc-busy "$t" "$CHECK" "$m" ;;
    *timeout*|*"deadline exceeded"*|*DeadlineExceeded*|*"no such host"*|*"dial tcp"*|*"connection refused"*|*EOF*)
      if [ "$m" = none ]; then
        fail "$E_NETWORK" rpc-unavailable "$t" "sleep 60 && $CMD" none
      fi
      fail "$E_OTHER" rpc-unavailable "$t" "$CHECK" "$m" ;;
    *"fetching node"*|*"node not found"*)
      if [ "$m" = none ]; then
        fail "$E_OTHER" node-gone "$t" "env -u NODE sh direct/connect.sh" none
      fi
      fail "$E_OTHER" node-gone "$t" "$CHECK" "$m" ;;
    *)
      if [ "$m" = none ]; then
        fail "$E_OTHER" unknown "$t" "grep -n -A14 'If something fails' docs/DIRECT-REFERENCE.md" none
      fi
      fail "$E_OTHER" unknown "$t" "$CHECK" "$m" ;;
  esac
}

# prog_code <error text>: the program's error number, from the forms the RPC and the tools print: "Name (N): Message"
# (the Sentinel tools, sentinel-programs/clients/go/dvpn/errors.go), "Error Number: N",
# "custom program error: 0xHEX", {"Custom":N} (also as Go prints it: "Custom": (json.Number) (len=4) "N"). Else empty.
prog_code() {
  pc=$(printf '%s' "$1" | sed -nE 's/.*Error Number: ?([0-9]+).*/\1/p' | head -n 1)
  [ -n "$pc" ] || pc=$(printf '%s' "$1" | sed -nE 's/(^|.*[^A-Za-z])[A-Z][A-Za-z]+ \(([0-9]{4,5})\): .*/\2/p' | head -n 1)
  if [ -z "$pc" ]; then
    pc=$(printf '%s' "$1" | sed -nE 's/.*custom program error: ?0x([0-9a-fA-F]{1,8}).*/\1/p' | head -n 1)
    [ -z "$pc" ] || pc=$(printf '%d' "0x$pc")
  fi
  [ -n "$pc" ] || pc=$(printf '%s' "$1" | sed -nE 's/.*[^A-Za-z]Custom[^A-Za-z0-9]{1,6}(\([A-Za-z0-9.]+\) ?)?(\(len=[0-9]+\) ?)?"?([0-9]+).*/\3/p' | head -n 1)
  printf '%s' "$pc"
}

# raise_cap_cmd: the exact owner commands that raise the grant cap by ALLOWANCE (default 5 tDVPN), and at least to the
# deposit connect.sh wants (ESCROW): a smaller raise would be refused again
raise_cap_cmd() {
  g=${GRANT:-}
  new=$(( ${LEFT:-0} + ${ALLOWANCE:-5000000} ))
  [ "$new" -ge "${ESCROW:-0}" ] || new=$ESCROW
  if [ -n "$g" ]; then
    echo "sentinel-dvpn grant update-grant --grant $g --allowance $new && sentinel-dvpn wallet approve-delegate --amount-base-units $new && $CMD"
  else
    echo "sh direct/refund.sh --revoke --yes && sh direct/connect.sh --yes"
  fi
}

# 429 only as a number of its own ("Code: (int) 429", "status 429"), not inside an amount, an address or a signature
is_rpc_busy() {
  # "indeterminate": the transaction was sent and its fate is not known, so it is never a retry, whatever else it says
  case $1 in *[Ii]ndeterminate*) return 1 ;; esac
  case $1 in *"Too Many Requests"*|*"too many requests"*|*"Too many requests"*|*"rate limit"*) return 0 ;; esac
  printf '%s' "$1" | grep -Eq '(^|[^0-9A-Za-z.])429([^0-9A-Za-z]|$)'
}

# squash <error text>: the whole error on one line, so a multi-line RPC error keeps its "Code: 429"
squash() { printf '%s' "$1" | sed 's/^error: //' | tr '\n\t' '  ' | tr -s ' ' | cut -c1-600; }

# try <money class if it fails in an unknown way> <command...>: run, keep stdout, classify stderr.
# A 429 (public RPC rate limit) on a call that cannot have paid anything (money none) is retried
# once after 30 s. Calls that may pay (client start) are retried by connect.sh, which checks first.
try() {
  m=$1; shift
  n=0
  while :; do
    printf '+ %s\n' "$*" >&2; printf "%s" "$*" > "${LAST_RUN_FILE:-/dev/null}"
    errf=$(mktemp)
    if out=$("$@" 2>"$errf"); then cat "$errf" >&2; rm -f "$errf"; printf '%s\n' "$out"; return 0; fi
    err=$(cat "$errf"); rm -f "$errf"; echo "$err" >&2
    if [ "$m" = none ] && [ "$n" = 0 ] && is_rpc_busy "$err"; then
      n=1; echo "RPC busy (429): retrying once in 30 s" >&2; sleep 30; continue
    fi
    classify "$(squash "$err")" "$m"
  done
}

# try_raw <command...>: run once; on failure keep stderr in TRY_ERR and return 1 (no classify)
try_raw() {
  printf '+ %s\n' "$*" >&2; printf "%s" "$*" > "${LAST_RUN_FILE:-/dev/null}"
  errf=$(mktemp)
  if out=$("$@" 2>"$errf"); then cat "$errf" >&2; rm -f "$errf"; printf '%s\n' "$out"; return 0; fi
  TRY_ERR=$(cat "$errf"); rm -f "$errf"; echo "$TRY_ERR" >&2
  printf '%s' "$TRY_ERR" > "${TRY_ERR_FILE:-/dev/null}"
  return 1
}

# ─── daemon socket: works before you log in again after install (falls back to sudo) ───
dclient() {
  if [ -w "$SOCK" ]; then sentinel-dvpn client "$@"; else sudo sentinel-dvpn client "$@"; fi
}

# delegate_left <owner>: base units the program may still move out of the owner's token accounts (0: no approval, or it
# is for someone else). Prints nothing when it could not be read. A grant alone opens no deposit: this must cover it too.
MINT=${MINT:-Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa}   # the devnet tDVPN mint
PROGRAM_DELEGATE=${PROGRAM_DELEGATE:-Cu5vofxVQgZXRVwfBqApw84ZWy1hjhDmHkznyDr6TRiQ}   # the program's authority account for PROGRAM_ID
delegate_left() {
  for dl_w in 5 0; do
    dl_r=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getTokenAccountsByOwner\",\"params\":[\"$1\",{\"mint\":\"$MINT\"},{\"encoding\":\"jsonParsed\",\"commitment\":\"confirmed\"}]}") || dl_r=""
    dl_n=$(printf '%s' "$dl_r" | jq -r --arg d "$PROGRAM_DELEGATE" '.result.value | if type == "array" and length > 0
      then ([.[].account.data.parsed.info | select(.delegate == $d) | .delegatedAmount.amount | tonumber] | max // 0) else empty end' 2>/dev/null) || dl_n=""
    [ -z "$dl_n" ] || { printf '%s' "$dl_n"; return 0; }
    [ "$dl_w" = 0 ] || sleep "$dl_w"
  done
  echo "could not read the program's approval on $1 from $NODE_RPC: $(printf '%s' "${dl_r:-(no reply)}" | tr '\n' ' ' | cut -c1-200)" >&2
}

# ssh_login_open: is anyone logged in to this box over SSH? (sshd's own process titles; the listener does not count)
ssh_login_open() { ps -axo args= 2>/dev/null | grep -Eq '^(sshd|sshd-session): [^ /]+(@| \[priv\])'; }

# own_open_channel: from a `channel search` reply on stdin, the first open channel this device signs vouchers for
own_open_channel() { jq -r --arg d "$DEVICE" '[.[]? | select(.value.status == 0 and .value.voucher_signer == $d)][0].address // empty'; }

# ─── daemon lifecycle: the daemon refuses to start until the grant exists ("preflight failed: grant") ───
# The instance folder is 0750 root:sentinel-dvpn: until your login session has the group (a new install, or macOS's
# cached membership) you cannot see the socket, and a running daemon, with its session, would look absent. Root looks then.
daemon_running() {
  if [ -S "$SOCK" ]; then plat_svc_active; return; fi
  [ ! -x "$IHOME" ] && plat_svc_active && sudo test -S "$SOCK"
}

# daemon_up: start the service (after the grant) and wait up to DAEMON_WAIT (30) s for its socket.
# A failed `service start` still waits: its first try can hit a public-RPC 429, and systemd's Restart=
# brings the daemon up seconds later (PB-1, live on devnet). If it never comes up, the journal says why:
# a 429 there is rpc-busy (exit 6, wait and repeat this command), anything else daemon-unavailable.
daemon_up() {
  daemon_running && return 0
  plat_svc_reset 2>/dev/null || echo "reset-failed: nothing to reset for sentinel-dvpnd@$INSTANCE" >&2
  du_started=1
  plat_svc_start >&2 || {
    du_started=0
    echo "service start failed: waiting up to ${DAEMON_WAIT:-30} s for systemd to restart it" >&2
  }
  i=0; while [ $i -lt "${DAEMON_WAIT:-30}" ]; do daemon_running && return 0; sleep 1; i=$((i + 1)); done
  du_log=$(plat_svc_log 20) || du_log=""
  du_cmd=$(plat_svc_log_cmd 20)
  if is_rpc_busy "$du_log"; then
    fail "$E_NETWORK" rpc-busy "the daemon could not start: the public RPC is rate-limiting (429): $du_cmd" \
      "sleep 30 && $CMD" none
  fi
  [ "$du_started" = 1 ] || fail "$E_OTHER" daemon-unavailable "the daemon did not start: $du_cmd" \
    "$(plat_doctor_cmd)" none
  fail "$E_OTHER" daemon-unavailable "the daemon started but its socket $SOCK did not appear" "$(plat_doctor_cmd)" none
}

# ─── protocol programs: checked before anything is signed ───
# protocol_check: protocol-missing (exit 3, money none) when the daemon cannot run PROTOCOL here. Two layers:
#   1. plat_protocol_present: the programs on the service PATH (cheap, no daemon)
#   2. the daemon's own view: `sentinel-dvpnd doctor` run with the service PATH. Its JSON rows
#      service_binaries_<protocol> ("missing on PATH: [...]") and service_userspace_<protocol> (no kernel module
#      and no userspace fallback) are warnings to the daemon, but the session would fail after the deposit opened.
#   doctor exits non-zero before the grant exists ("preflight failed: grant") yet prints its rows first, so the
#   rows are read whatever the exit. Doctor answering no JSON (a busy RPC) does not block: the session start's
#   own error is classified as protocol-missing too.
# doctor_gaps <protocol...>: the daemon's own view (doctor run with the service PATH). Prints one line
# "<protocol>: <detail>" per listed protocol it cannot run; returns 2 (and prints nothing) when the doctor gave no rows
doctor_gaps() {
  dg_d=$(plat_dvpnd_bin) && [ -n "$dg_d" ] || { echo "doctor: sentinel-dvpnd not found" >&2; return 2; }
  printf '+ %s\n' "sudo env PATH=$(plat_svc_path) $dg_d doctor --instance $INSTANCE" >&2
  dg_out=$(sudo env PATH="$(plat_svc_path)" "$dg_d" doctor --instance "$INSTANCE" 2>/dev/null) \
    || echo "doctor exited non-zero (expected before the grant exists); reading its rows" >&2
  dg_rows=$(printf '%s' "$dg_out" | tr '\n' ' ' | sed 's/^[^[]*//')   # from the first "[": the rows, one line
  [ -n "$dg_rows" ] || { echo "doctor printed no rows" >&2; return 2; }
  printf '%s' "$dg_rows" | jq -r --arg ps " $* " '.[] | select(.name | test("^service_(binaries|userspace)_"))
    | (.name | sub("^service_(binaries|userspace)_"; "")) as $p | select($ps | contains(" " + $p + " ")) | "\($p): \(.detail)"' 2>/dev/null \
    || { echo "doctor rows are not JSON" >&2; return 2; }
}
protocol_check() {
  pc_next="sudo sh direct/install.sh && $CMD"
  if ! pc_miss=$(plat_protocol_present "$PROTOCOL"); then
    fail "$E_USAGE" protocol-missing "$PROTOCOL needs${pc_miss:+ $pc_miss} on the daemon's PATH ($(plat_svc_path)); not found. Nothing was signed" "$pc_next" none
  fi
  pc_rc=0; pc_bad=$(doctor_gaps "$PROTOCOL") || pc_rc=$?
  if [ "$pc_rc" = 2 ]; then echo "protocol check: the daemon's own check is skipped (no doctor rows)" >&2; return 0; fi
  [ -z "$pc_bad" ] || fail "$E_USAGE" protocol-missing \
    "the daemon cannot run $(printf '%s' "$pc_bad" | tr '\n' ';'). Nothing was signed" "$pc_next" none
  echo "protocol $PROTOCOL: the daemon finds its programs" >&2
}

# other_protocol: the first protocol (in PROTOCOLS order, not PROTOCOL) with at least one live node, or empty.
# Read-only, one node search per protocol, stops at the first hit
other_protocol() {
  for op_p in $PROTOCOLS; do
    [ "$op_p" != "$PROTOCOL" ] || continue
    printf '+ %s\n' "sentinel-dvpn node search --service $op_p --live" >&2
    # a hint only: a failed search counts as no nodes (its stderr is shown), it never ends the script
    op_n=$(sentinel-dvpn node search --service "$op_p" --live | jq 'length') || { echo "node search for $op_p failed; skipped" >&2; op_n=0; }
    [ "${op_n:-0}" -gt 0 ] && { echo "$op_p"; return 0; }
  done
  return 0
}

# ─── market numbers (Rule 4): read from the live node list, never fixed ───
FALLBACK_PRICE=50000000   # 50 tDVPN/GB: the cap when fewer than 3 nodes match or the list is empty
UNITS=${UNITS:-1}         # GB bought by one deposit
# market <node list json>: sets P50 and P75 of channel_price_per_gb (base units; prices above
# 10 x p50 dropped as outliers) and NMATCH, the nodes left. Fewer than 3: P75 = FALLBACK_PRICE
market() {
  set -- $(printf '%s' "$1" | jq -r '[.[].value.channel_price_per_gb | numbers] | sort
    | (if length == 0 then 0 else .[((length - 1) / 2 | floor)] end) as $p50
    | (map(select(. <= 10 * $p50))) as $k | ($k | length) as $n
    | "\($p50) \(if $n == 0 then 0 else $k[((($n * 0.75) | ceil) - 1)] end) \($n)"' 2>/dev/null || echo "0 0 0")
  P50=${1:-0}; P75=${2:-0}; NMATCH=${3:-0}
  [ "$NMATCH" -ge 3 ] || P75=$FALLBACK_PRICE
}
# session_proxy <session json>: the SOCKS endpoint of a V2Ray/Xray session (the daemon's proxy_endpoint), or empty
session_proxy() { printf '%s' "$1" | jq -r '.proxy_endpoint // .proxyEndpoint // empty' 2>/dev/null; }
# ─── one rule for connect.sh and fund-request.sh: the same settings give the same deposit ───
# check_settings: NODE, MAX_PRICE, ESCROW, ALLOWANCE, UNITS before anything is read or signed (usage, exit 3); empty = unset
check_settings() {
  for cs_n in ESCROW ALLOWANCE UNITS; do
    eval "cs_v=\${$cs_n:-1}"
    case $cs_n in UNITS) cs_w="a whole number of GB" ;; *) cs_w="a whole number of base units" ;; esac
    case $cs_v in 0*|*[!0-9]*) fail "$E_USAGE" usage "$cs_n must be $cs_w above 0 (got $cs_v)" "env -u $cs_n $CMD_BASE" none ;; esac
  done
  [ -z "${NODE:-}" ] || printf '%s' "$NODE" | grep -Eq '^[1-9A-HJ-NP-Za-km-z]{32,44}$' \
    || fail "$E_USAGE" usage "NODE is not a base58 node address: $NODE" "env -u NODE $CMD_BASE" none
  [ -z "${MAX_PRICE:-}" ] || { printf '%s' "$MAX_PRICE" | grep -Eq '^([0-9]+([.][0-9]{1,6})?|[.][0-9]{1,6})$' && [ "$(base_units "$MAX_PRICE")" -gt 0 ]; } \
    || fail "$E_USAGE" usage "MAX_PRICE must be tDVPN per GB above 0, up to 6 decimals (got $MAX_PRICE)" "env -u MAX_PRICE $CMD_BASE" none
}
# price_cap (after market): PRICE_CAP = MAX_PRICE, else p75, then never below ALLOWANCE / 10 per unit
price_cap() {
  if [ -n "${MAX_PRICE:-}" ]; then PRICE_CAP=$(base_units "$MAX_PRICE"); else PRICE_CAP=$P75; fi
  if [ -n "${ALLOWANCE:-}" ] && [ -z "${MAX_PRICE:-}" ] && [ "$PRICE_CAP" -lt $((ALLOWANCE / 10 / UNITS)) ]; then
    PRICE_CAP=$((ALLOWANCE / 10 / UNITS))
  fi
}
# pick_node <node list json>: PICK = "<address> <price>" of the cheapest node at or under PRICE_CAP, single-protocol
# nodes first; PICK_MULTI=1 when only a node listing several protocols is left; PICK empty when none is under the cap
pick_node() {
  PICK_MULTI=0
  PICK=$(cheapest_under "$(single_protocol "$1")" "$PRICE_CAP")
  [ -n "$PICK" ] || { PICK=$(cheapest_under "$1" "$PRICE_CAP"); [ -z "$PICK" ] || PICK_MULTI=1; }
}
# node_price <node show json> <node>: its price per GB in base units; node-gone when it has none
node_price() {
  np=$(printf '%s' "$1" | jq -r '.value.channel_price_per_gb // empty' 2>/dev/null) || np=""
  case $np in ''|*[!0-9]*) fail "$E_OTHER" node-gone "node $2 has no price on chain" "env -u NODE sh direct/connect.sh" none ;; esac
  printf '%s' "$np"
}
# single_protocol <node list json>: the nodes whose protocols mask has exactly one bit set. A node listing several
# protocols picks one itself at session start (client start has no protocol flag), so connect.sh prefers these.
single_protocol() {
  printf '%s' "$1" | jq -c '[.[] | select((.value.protocols // 0) as $m | $m > 0 and (pow(2; ($m | log2 | round)) == $m))]'
}
# cheapest_under <node list json> <cap>: the cheapest node priced at or below the cap, and its price
cheapest_under() {
  printf '%s' "$1" | jq -r --argjson cap "$2" '[.[] | select(.value.channel_price_per_gb <= $cap)]
    | sort_by(.value.channel_price_per_gb) | .[0] | if . == null then "" else "\(.address) \(.value.channel_price_per_gb)" end'
}
tdvpn() { awk -v b="$1" 'BEGIN { s = sprintf("%.6f", b / 1000000); sub(/0+$/, "", s); sub(/\.$/, "", s); print s }'; }
base_units() { awk -v t="$1" 'BEGIN { printf "%d", t * 1000000 + 0.5 }'; }
# key_mode_problem: empty, or one sentence when the owner key file has a mode other than 600 / 400
key_mode_problem() {
  km_f=${OWNER_KEYFILE:-$HOME/.sentinel-dvpn/keys/owner.json}
  [ -f "$km_f" ] || return 0
  km_m=$(plat_mode "$km_f" 2>/dev/null) || return 0
  case $km_m in 600|400) ;; *) echo "owner key $km_f has mode $km_m: readable by other users (a plain secret key); fix: chmod 600 $km_f" ;; esac
}
# owner_address: the owner key's address.
#   KEYFILE= / OWNER_KEYFILE= naming no file -> keyfile-missing (exit 4); the default key is never used in its place
#   no key -> no-wallet (exit 4); next imports a key file you already have (install.sh KEYFILE=)
#   a key file readable by other users: a warning (the preview carries it in warnings[]); with --yes: insecure-key (exit 5)
owner_address() {
  kf=${OWNER_KEYFILE:-$HOME/.sentinel-dvpn/keys/owner.json}
  for kv in OWNER_KEYFILE KEYFILE; do
    eval "kp=\${$kv:-}"
    [ -z "$kp" ] || [ -f "$kp" ] || fail "$E_OPERATOR" keyfile-missing \
      "$kv=$kp is not a file; nothing was read or signed, and the default owner key is not used in its place" "ls -l $(dirname "$kp")" none
  done
  km=$(key_mode_problem)
  if [ -n "$km" ]; then
    echo "warning: $km" >&2
    [ "$YES" != 1 ] || fail "$E_SAFETY" insecure-key "$km. Refused before anything was signed" "chmod 600 $kf && $CMD" none
  fi
  a=$(sentinel-dvpn key show owner 2>/dev/null | jq -r '.public_key // empty') || a=""
  [ -n "$a" ] || fail "$E_OPERATOR" no-wallet \
    "no owner key ($kf). Have a funded key file? next imports it (mode 600; put its path in KEYFILE=). No key at all: sudo sh direct/install.sh makes a new one" \
    "sudo KEYFILE=/path/to/your-key.json sh direct/install.sh" none
  echo "$a"
}
# device_address: the daemon's device key; missing -> no-device (install did not finish)
device_address() {
  a=$(sudo sentinel-dvpnd key show "$DEVICE_KEY_NAME" --instance "$INSTANCE" 2>/dev/null | jq -r '.public_key // empty') || a=""
  [ -n "$a" ] || fail "$E_OTHER" no-device "no device key in instance $INSTANCE (sentinel-dvpnd key show $DEVICE_KEY_NAME failed)" "sudo sh direct/install.sh" none
  echo "$a"
}

# ─── own signer: build + sign + send one transaction with python3 -I and openssl only (no Solana CLI, no app) ───
# sol_rpc <json>: one JSON-RPC call to NODE_RPC
sol_rpc() { curl -s -m 20 "$NODE_RPC" -H 'content-type: application/json' -d "$1"; }
# sol_send <keyfile> <signer address> <money if it fails after sending> <describe> <kind> <args...>
#   kind/args as direct/soltx.py. Sets TX_SIG once the transaction is confirmed; any failure ends the script
#   with rpc-unavailable / rpc-busy / unknown. The signing key lives only in a mktemp file, deleted after signing.
sol_send() {
  ss_key=$1; ss_from=$2; ss_money=$3; ss_what=$4; shift 4
  ss_work=$(mktemp -d)
  ss_bh=$(sol_rpc '{"jsonrpc":"2.0","id":1,"method":"getLatestBlockhash","params":[{"commitment":"confirmed"}]}' | jq -r '.result.value.blockhash // empty')
  [ -n "$ss_bh" ] || { rm -rf "$ss_work"; fail "$E_NETWORK" rpc-unavailable "cannot read a recent blockhash from $NODE_RPC" "sleep 60 && $CMD" none; }
  ss_pem=$(umask 077; mktemp "$ss_work/pem.XXXXXX")   # a template, not -p (GNU only)
  python3 -I "$HERE/soltx.py" "$ss_key" "$ss_from" "$ss_bh" "$ss_work" "$ss_pem" "$@" >&2 \
    || { rm -rf "$ss_work"; fail "$E_OTHER" unknown "could not build: $ss_what (see the Python error above)" "sentinel-dvpn key show owner" none; }
  # W30: decode the message from its bytes and compare it with the intended send before anything is signed
  if ! ss_chk=$(python3 -I "$HERE/soltx.py" check "$ss_work/msg.bin" "$ss_from" "$@" 2>&1); then
    rm -rf "$ss_work"
    fail "$E_SAFETY" tx-mismatch "the built transaction differs from the intended send ($ss_what): $ss_chk; nothing was signed or sent" "$CMD" none
  fi
  # a script that previewed this send (PREVIEW_CHECK=1): the decoded transfer must be one of the preview's payees
  if [ "${PREVIEW_CHECK:-0}" = 1 ] && [ "$1" = sol ]; then
    printf '[%s]' "$PAYEES" | jq -e --arg to "$2" --argjson l "$3" 'any(.[]; .role == "transfer" and .to == $to and .lamports == $l)' >/dev/null || {
      rm -rf "$ss_work"
      fail "$E_SAFETY" tx-mismatch "the built transfer ($3 lamports to $2) is not a payee the preview showed: [$PAYEES]; nothing was signed or sent" "$CMD" none
    }
  fi
  echo "$ss_chk" >&2
  ss_pub=$(openssl pkey -in "$ss_pem" -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n')
  [ "$ss_pub" = "$(cat "$ss_work/pub.hex")" ] \
    || { rm -rf "$ss_work"; fail "$E_OTHER" unknown "openssl derived a different public key; not signing" "sentinel-dvpn key show owner" none; }
  openssl pkeyutl -sign -inkey "$ss_pem" -rawin -in "$ss_work/msg.bin" -out "$ss_work/sig.bin" || : > "$ss_work/sig.bin"
  rm -f "$ss_pem"
  # the signature is known before anything is sent: whatever sendTransaction answers, this is what to look for
  TX_SIG=$(python3 -I "$HERE/soltx.py" sig "$ss_work/sig.bin") \
    || { rm -rf "$ss_work"; fail "$E_OTHER" unknown "could not sign: $ss_what (see the error above); nothing was sent" "sentinel-dvpn key show owner" none; }
  ss_tx=$( (printf '\001'; cat "$ss_work/sig.bin" "$ss_work/msg.bin") | plat_b64)
  rm -rf "$ss_work"
  printf '+ sendTransaction (%s) signature %s\n' "$ss_what" "$TX_SIG" >&2
  # from here until the answer is known, a kill must not say "nothing paid, run it again" (on_exit reads these)
  ss_prev=$MONEY_STATE; MONEY_STATE=$ss_money
  SENT_NEXT="sh direct/fund-request.sh"
  SENT_NOTE="It is not known whether transaction $TX_SIG landed: read the balances (sh direct/fund-request.sh) before you rerun."
  ss_res=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sendTransaction\",\"params\":[\"$ss_tx\",{\"encoding\":\"base64\",\"preflightCommitment\":\"confirmed\"}]}") || ss_res=""
  # refused (money none) = only a JSON-RPC error code that proves the node never passed the transaction on: -32002
  # (preflight), -32600/-32601/-32602 (bad request), 429 (rate limit). By .code, never by words in the text. Anything
  # else (no reply, a cut connection, an HTML page, -32603 or a gateway's own error) says nothing about the
  # transaction: it may have landed, so its signature is polled. "already been processed" means it did land.
  ss_err=$(printf '%s' "$ss_res" | jq -c 'if type == "object" then (.error // empty) else empty end' 2>/dev/null | cut -c1-300) || ss_err=""
  ss_code=$(printf '%s' "$ss_res" | jq -r '.error | objects | .code // empty' 2>/dev/null) || ss_code=""
  case $ss_err in *"already been processed"*|*AlreadyProcessed*) ss_code=landed ;; esac
  case $ss_code in
    429|-32002|-32600|-32601|-32602)
      MONEY_STATE=$ss_prev; SENT_NEXT=""; SENT_NOTE=""
      [ "$ss_code" != 429 ] || fail "$E_NETWORK" rpc-busy "$ss_err" "sleep 30 && $CMD" none
      fail "$E_OTHER" unknown "sendTransaction refused ($ss_what): $ss_err" "$CMD" none ;;
    landed) echo "the RPC already has $TX_SIG; reading its status" >&2 ;;
    *) printf '%s' "$ss_res" | jq -e 'type == "object" and (.result | type == "string")' >/dev/null 2>&1 \
         || echo "sendTransaction gave no usable reply ($(printf '%s' "${ss_res:-no reply}" | tr '\n' ' ' | cut -c1-120)): it may have landed; looking for $TX_SIG" >&2 ;;
  esac
  ss_i=0
  while [ $ss_i -lt 30 ]; do
    # "<status> <ok|failed>"; a read that fails or is not JSON is only a missed read
    ss_st=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getSignatureStatuses\",\"params\":[[\"$TX_SIG\"]]}" \
      | jq -r '.result.value[0] // empty | "\(.confirmationStatus) \(if .err == null then "ok" else "failed" end)"' 2>/dev/null) || ss_st=""
    case $ss_st in
      "confirmed ok"|"finalized ok") MONEY_STATE=$ss_prev; SENT_NEXT=""; SENT_NOTE=""; return 0 ;;
      "confirmed failed"|"finalized failed")
        fail "$E_OTHER" unknown "transaction $TX_SIG ($ss_what) landed but failed on chain" "sh direct/fund-request.sh" none \
          "Nothing was moved; only the transaction fee was paid." ;;
    esac
    sleep 2; ss_i=$((ss_i + 1))
  done
  fail "$E_OTHER" unknown "sent $TX_SIG ($ss_what): not known whether it landed (not confirmed within 60 s)" "$SENT_NEXT" "$ss_money" "$SENT_NOTE"
}

# chain_now: the chain's clock (block time of the latest confirmed slot); the local clock if the RPC has none
chain_now() {
  cn_s=$(sol_rpc '{"jsonrpc":"2.0","id":1,"method":"getSlot","params":[{"commitment":"confirmed"}]}' | jq -r '.result // empty' 2>/dev/null) || cn_s=""
  cn_t=""
  [ -z "$cn_s" ] || cn_t=$(sol_rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getBlockTime\",\"params\":[$cn_s]}" | jq -r '.result // empty' 2>/dev/null) || cn_t=""
  case $cn_t in ''|*[!0-9]*) date +%s ;; *) echo "$cn_t" ;; esac
}
