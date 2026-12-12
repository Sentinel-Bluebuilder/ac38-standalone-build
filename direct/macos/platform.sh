#!/bin/sh
# ─── direct/macos/platform.sh: the macOS side of the plat_* hooks (sourced by direct/lib.sh, not run) ───
#
# direct/lib.sh defines every plat_* function for Linux, then sources this file when `uname -s` is
# Darwin, so the same names do the macOS thing. The shared scripts
# only call plat_* and keep their own run/step/fail wrappers around them.
#
# Shell: macOS /bin/sh is bash 3.2 in POSIX mode; Linux /bin/sh is dash. This file stays plain POSIX:
# no arrays, no [[ ]], no ${x,,}, no `local`, no $( case … ) with a bare `pattern)` (bash 3.2 cannot
# parse it, see direct/build.sh). Every function variable starts with its function's prefix.
#
# The macOS map is the macOS app's (devnet-dvpn-mac: its service, setup and tools scripts), proven live
# there. Where it differs from a first guess, the app's evidence wins:
#   - Binaries live in /Library/SentinelDirect, NOT /usr/local/lib: the fork daemon runs only programs
#     whose every ancestor folder is root-owned (sentinel-go-sdk service/trust.go trustedChain).
#     Homebrew on Intel, and the GitHub Actions runner, own /usr/local, so /usr/local/lib failed on
#     connect in the macOS app. No space in the path either: wg-quick / awg-quick break on a space.
#   - Our own LaunchDaemon: sentinel-dvpnd ships no launchd installer on darwin.
#   - The instance home is the daemon's own darwin default, "/Library/Application Support/sentinel-dvpn/
#     <instance>". It HAS A SPACE: every caller quotes "$SOCK", "$IHOME" and "$CFG".
#   - Protocol programs come from the pinned bundle (the public macOS release's tools), never Homebrew.
#   - The daemon itself sets DNS (networksetup) and the kill switch (pf anchor); nothing here touches pf
#     except removing a stale attach line of ours, the way the macOS app does (never pfctl -F all / -d / -f pf.conf).

# ─── names and paths ───
SD_ROOT=/Library/SentinelDirect          # root:wheel 0755, every parent root-owned (trust chain)
SD_BIN=$SD_ROOT/bin                      # sentinel-dvpnd, sentinel-dvpn
SD_TOOLS=$SD_ROOT/tools                  # wg, wg-quick, wireguard-go, bash, awg, awg-quick, amneziawg-go, openvpn, jq, *.dylib
SD_LOGDIR=/Library/Logs/SentinelDirect
SD_DAEMON_ROOT="/Library/Application Support/sentinel-dvpn"
SD_LINKDIR=/usr/local/bin                # CLI symlinks only (PATH); the daemon never runs anything from here
# The macOS app uses co.sentinel.sentinel-dvpnd.c0; ours has its own label, so the app's uninstaller and
# this path never boot out each other's service.
sd_label() { printf 'co.sentinel.direct.sentinel-dvpnd.%s' "$INSTANCE"; }
sd_plist() { printf '/Library/LaunchDaemons/%s.plist' "$(sd_label)"; }

# plat_paths: SOCK, IHOME, CFG, SVC_LOG for $INSTANCE
plat_paths() {
  IHOME="$SD_DAEMON_ROOT/$INSTANCE"
  SOCK="$IHOME/daemon.sock"
  CFG="$IHOME/config.toml"
  SVC_LOG="$SD_LOGDIR/dvpnd-$INSTANCE.log"
}
plat_paths

# plat_bin_dir: where install puts sentinel-dvpnd and sentinel-dvpn
plat_bin_dir() { printf '%s' "$SD_BIN"; }

# The scripts run sentinel-dvpn by name. Our bin dir goes LAST on PATH, never first: a caller's own PATH
# (faults.sh's $FX/bin shims, a test stub) must still win. The CLI is normally found through the
# /usr/local/bin symlinks (plat_link_cli; also what sudo's secure_path sees). The daemon is always run by
# its trusted absolute path: plat_dvpnd_bin, and plat_svc_path starts with $SD_BIN.
case ":$PATH:" in *":$SD_BIN:"*) ;; *) PATH="$PATH:$SD_BIN"; export PATH ;; esac
# openssl: lib.sh's signer (sol_send) needs ed25519 `pkeyutl -sign -rawin`. macOS /usr/bin/openssl is LibreSSL,
# which is not known to do that, so once installed the bundle's OpenSSL 3 answers every `openssl` call here.
# A function, not a PATH entry: it wins over /usr/bin without putting our dir ahead of a caller's shims.
openssl() {
  if [ -x "$SD_TOOLS/openssl" ]; then "$SD_TOOLS/openssl" "$@"; else command openssl "$@"; fi
}
# plat_tool_ok TOOL: 0 = the TOOL that `command -v` found really works here (need() calls it after command -v;
# Linux default: return 0). On macOS without the Command Line Tools, /usr/bin/python3 is a stub that opens an
# install dialog and fails: need python3 then gives tool-missing with next = plat_pkg_hint python3
# (xcode-select --install), before anything runs.
plat_tool_ok() {
  case $1 in
    python3) [ "$(command -v python3 2>/dev/null)" != /usr/bin/python3 ] || xcode-select -p >/dev/null 2>&1 ;;
    *) return 0 ;;
  esac
}

# plat_dvpnd_bin: the daemon binary the root steps run (doctor, init): the root-owned copy, not a symlink
plat_dvpnd_bin() { printf '%s' "$SD_BIN/sentinel-dvpnd"; }

# ─── service: our LaunchDaemon ───
# plat_svc_install: write + lint the plist (not loaded: the daemon refuses to start until the grant
# exists, "preflight failed: grant"; connect.sh starts it). Root. Returns non-zero on any failure.
# plat_svc_path: the PATH the service runs with (the daemon's LookPath sees only this). The shared
# doctor check runs `sentinel-dvpnd doctor` with it, so protocol-missing is the daemon's own view.
# Only root-owned dirs, never a user-writable Homebrew prefix (a launchd PATH finding in the macOS app).
plat_svc_path() {
  sp_p="$SD_BIN:$SD_TOOLS"   # SD_BIN first: `env PATH=… sentinel-dvpnd doctor` finds the trusted copy
  for sp_d in v2ray xray hysteria2; do [ -d "$SD_ROOT/$sp_d" ] && sp_p="$sp_p:$SD_ROOT/$sp_d"; done
  printf '%s' "$sp_p:/usr/bin:/bin:/usr/sbin:/sbin"
}

plat_svc_install() {
  si_path=$(plat_svc_path)
  si_plist=$(sd_plist)
  install -d -m 755 "$SD_LOGDIR" || return 1
  # a loaded old definition would be kickstarted instead of the new one (found in the macOS app's audit)
  plat_svc_stop || { echo "the old service $(sd_label) did not stop within 30 s" >&2; return 1; }
  # ThrottleInterval 20: a device without its grant fails preflight on every start; each retry costs
  # RPC calls, so at most 3 a minute (as in the macOS app). Umask 077 (63): what the daemon creates is root only.
  cat > "$si_plist.new" <<PL || return 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Written by sentinel-agent-connect-solana direct/install.sh (macOS). -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$(sd_label)</string>
  <key>ProgramArguments</key>
  <array><string>$SD_BIN/sentinel-dvpnd</string><string>run</string><string>--instance</string><string>$INSTANCE</string></array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$si_path</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>20</integer>
  <key>ExitTimeOut</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>Umask</key><integer>63</integer>
  <key>StandardOutPath</key><string>$SVC_LOG</string>
  <key>StandardErrorPath</key><string>$SVC_LOG</string>
</dict>
</plist>
PL
  plutil -lint "$si_plist.new" >&2 || { rm -f "$si_plist.new"; return 1; }
  chown root:wheel "$si_plist.new" && chmod 644 "$si_plist.new" && mv -f "$si_plist.new" "$si_plist"
}

# plat_svc_installed: the plist is there
plat_svc_installed() { [ -f "$(sd_plist)" ]; }

# plat_svc_active: 0 = launchd reports the job running
plat_svc_active() { sudo launchctl print "system/$(sd_label)" 2>/dev/null | grep -q 'state = running'; }
sd_loaded() { sudo launchctl print "system/$(sd_label)" >/dev/null 2>&1; }

# plat_svc_start: load (first time) or kickstart. Root via sudo; prints the raw command (+ …) itself.
plat_svc_start() {
  plat_svc_installed || { echo "no LaunchDaemon $(sd_plist): run sudo sh direct/install.sh" >&2; return 1; }
  if sd_loaded; then run sudo launchctl kickstart "system/$(sd_label)" >&2
  else run sudo launchctl bootstrap system "$(sd_plist)" >&2; fi
}

# plat_svc_stop: bootout and wait up to 30 s for launchd to let go (SIGTERM: the daemon ends the session
# and releases the kill switch itself). 0 = stopped or was never loaded.
plat_svc_stop() {
  sd_loaded || return 0
  run sudo launchctl bootout "system/$(sd_label)" >&2 || echo "launchctl bootout system/$(sd_label) returned non-zero; waiting for it to unload" >&2
  ss_i=0
  while [ $ss_i -lt 60 ]; do sd_loaded || return 0; sleep 0.5; ss_i=$((ss_i + 1)); done
  return 1
}

plat_svc_restart() { plat_svc_stop && plat_svc_start; }

# command strings for a "next" / an error text (dvpnd's own `service start|restart` is systemd/SCM only:
# on macOS it has no launchd backend, so a "next" must name launchctl)
plat_svc_start_cmd() { printf 'sudo launchctl kickstart system/%s' "$(sd_label)"; }
plat_svc_restart_cmd() { printf 'sudo launchctl kickstart -k system/%s' "$(sd_label)"; }
plat_doctor_cmd() { printf 'sudo env PATH=%s %s doctor --instance %s' "$(plat_svc_path)" "$(plat_dvpnd_bin)" "$INSTANCE"; }

# plat_svc_reset: systemd's reset-failed has no launchd twin (KeepAlive + ThrottleInterval retry on
# their own); nothing to do.
plat_svc_reset() { return 0; }

# plat_svc_log N: the last N lines of the daemon log; plat_svc_log_cmd: the same as a command for a human
plat_svc_log() { sudo tail -n "${1:-20}" "$SVC_LOG" 2>/dev/null; }
plat_svc_log_cmd() { printf 'sudo tail -n %s %s' "${1:-20}" "$SVC_LOG"; }

# ─── routes ───
# plat_default_route: GW and DEV of the current default route ("" when there is none)
plat_default_route() {
  sd_rt=$(route -n get default 2>/dev/null) || sd_rt=""
  GW=$(printf '%s\n' "$sd_rt" | awk '$1 == "gateway:" { print $2; exit }')
  DEV=$(printf '%s\n' "$sd_rt" | awk '$1 == "interface:" { print $2; exit }')
  # a tunnel already up owns "default" through utun: the node route must use the physical uplink
  case $DEV in utun*)
    DEV=""; GW=""
    sd_rt=$(netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $NF !~ /^utun/ { print $2, $NF; exit }')
    GW=${sd_rt% *}; DEV=${sd_rt#* } ;;
  esac
}

# plat_route_add IP: a host route for IP via $GW on $DEV, replacing any route for it (Linux: ip route
# replace). Caller ran plat_default_route. Prints nothing on stdout; returns route's exit code.
plat_route_add() {
  # replace semantics: drop an older host route for $1 first (route add refuses "File exists")
  if route -n get "$1" 2>/dev/null | awk '$1 == "destination:" { d = $2 } END { exit !(d != "default") }'; then
    run sudo route -n delete -host "$1" >&2 || echo "route -n delete -host $1 failed; adding anyway" >&2
  fi
  # unscoped on purpose: an -ifscope route serves only sockets bound to $DEV, not the tunnel's traffic.
  # $GW is on $DEV's subnet, so the kernel picks $DEV for it.
  run sudo route -n add -host "$1" "$GW" >&2
}
# plat_route_add_cmd IP: the same as one command for a "next"
plat_route_add_cmd() { printf 'sudo route -n add -host %s %s' "$1" "$GW"; }

# plat_route_del IP: drop our host route; 1 when there was none
plat_route_del() { run sudo route -n delete -host "$1" >&2; }
plat_route_show_cmd() { printf 'route -n get default'; }

# plat_tunnel_up: 0 = a VPN tunnel is still up. Linux checks the dvpn-<instance> link instead. Either sign counts:
#   - a full-tunnel route on utun (wg-quick / awg-quick add 0/1 + 128.0/1; some clients a utun default);
#   - a utun interface with an IPv4 address. Hysteria2 is a system tunnel too (sentinel-go-sdk hysteria2: tun
#     block, Interface() = the new utun), but its route shape is not proven here. macOS's own utun0..3 (iCloud,
#     Back to My Mac, ...) carry only IPv6 link-local addresses, so they do not count.
# V2Ray / Xray make no tunnel at all (a local SOCKS proxy), so neither sign appears for them: correct.
plat_tunnel_up() {
  netstat -rn -f inet 2>/dev/null | awk '($1 == "0/1" || $1 == "128.0/1" || $1 == "default") && $NF ~ /^utun/ { f = 1 } END { exit !f }' \
    && return 0
  ifconfig 2>/dev/null | awk '/^[a-z]/ { u = ($1 ~ /^utun[0-9]+:$/) } u && $1 == "inet" { f = 1 } END { exit !f }'
}
plat_tunnel_name() { printf 'a utun tunnel (a utun route in netstat -rn -f inet, or a utun with an IPv4 address in ifconfig)'; }

# ─── protocol programs and tools ───
# plat_protocol_bins PROTOCOL: program names for it on macOS (userspace WireGuard needs the -go daemon
# and bash 4 for the *-quick scripts). Only names; plat_protocol_present checks the exact root-owned paths.
plat_protocol_bins() {
  case $1 in
    wireguard) echo "wg wg-quick wireguard-go bash" ;;
    amneziawg) echo "awg awg-quick amneziawg-go bash" ;;
    *) echo "$1" ;;
  esac
}

# plat_protocol_present PROTOCOL: 0 = every program the daemon needs for it is in our tool dirs
plat_protocol_present() {
  case $1 in
    wireguard) sd_need="$SD_TOOLS/wg $SD_TOOLS/wg-quick $SD_TOOLS/wireguard-go $SD_TOOLS/bash" ;;
    amneziawg) sd_need="$SD_TOOLS/awg $SD_TOOLS/awg-quick $SD_TOOLS/amneziawg-go $SD_TOOLS/bash" ;;
    openvpn) sd_need="$SD_TOOLS/openvpn" ;;
    v2ray) sd_need="$SD_ROOT/v2ray/v2ray" ;;
    xray) sd_need="$SD_ROOT/xray/xray" ;;
    hysteria2) sd_need="$SD_ROOT/hysteria2/hysteria2" ;;
    *) return 2 ;;
  esac
  # stdout: the missing program names, one line (lib.sh shows them in protocol-missing)
  sd_miss=""
  for sd_f in $sd_need; do [ -x "$sd_f" ] || sd_miss="$sd_miss ${sd_f##*/}"; done
  [ -z "$sd_miss" ] || { printf '%s\n' "${sd_miss# }"; return 1; }
  # proven in the macOS app's protocol matrix: the upstream darwin awg-quick is half-renamed and never starts a tunnel
  [ "$1" != amneziawg ] || sd_awg_quick_ok "$SD_TOOLS/awg-quick" || { echo 'awg-quick (unfixed upstream script)'; return 1; }
}

# plat_pkg_hint TOOL: the "next" for a missing tool (need() in lib.sh)
plat_pkg_hint() {
  case $1 in
    python3) printf 'xcode-select --install' ;;
    curl|openssl) printf 'ls -l /usr/bin/%s' "$1" ;;   # part of macOS: missing means a broken system
    *) printf 'sudo sh direct/install.sh' ;;
  esac
}

# amneziawg-tools' darwin awg-quick (v3.1.20260812) checks /var/run/wireguard and calls `wg`; rename both
# (the macOS app's tools script uses the same regexes)
sd_fix_awg_quick() {
  sed -E -e 's|/var/run/wireguard/|/var/run/amneziawg/|g' \
    -e 's/(^|[[:space:](])wg (show|showconf|setconf|syncconf|addconf|set)( |$)/\1awg \2\3/g'
}
sd_awg_quick_ok() { ! grep -qE '/var/run/wireguard/|(^|[[:space:](])wg (show|showconf|setconf|syncconf|addconf|set)( |$)' "$1"; }

# sd_put SRC DST: replace DST with SRC (mode 755) through a temp name, so a cut copy is never live
sd_put() { install -m 755 "$1" "$2.new" && mv -f "$2.new" "$2"; }

# plat_pkgs BUNDLE: install the pinned protocol programs from an unpacked, hash-checked bundle. Root.
# Layout (the macOS release's resources/bin, LEAD phase 0): BUNDLE/tools/{wg,wg-quick,wireguard-go,
# bash,awg,awg-quick,amneziawg-go,openvpn,jq,*.dylib}, BUNDLE/{v2ray,xray,hysteria2}/. A program missing
# from the bundle is skipped and reads protocol-missing later; a failed copy returns 1.
plat_pkgs() {
  pk_b=$1
  [ -d "$pk_b/tools" ] || { echo "bundle $pk_b has no tools/ folder" >&2; return 1; }
  install -d -m 755 "$SD_ROOT" "$SD_BIN" "$SD_TOOLS" || return 1
  for pk_t in wg wireguard-go bash openvpn awg amneziawg-go openssl jq; do
    [ -f "$pk_b/tools/$pk_t" ] || { echo "bundle: no $pk_t (skipped)" >&2; continue; }
    sd_put "$pk_b/tools/$pk_t" "$SD_TOOLS/$pk_t" || return 1
  done
  # wg-quick / awg-quick are bash 4 scripts (macOS bash is 3.2): point them at our bundled bash
  if [ -f "$pk_b/tools/wg-quick" ]; then
    { echo "#!$SD_TOOLS/bash"; tail -n +2 "$pk_b/tools/wg-quick"; } > "$SD_TOOLS/wg-quick.new" \
      && chmod 755 "$SD_TOOLS/wg-quick.new" && mv -f "$SD_TOOLS/wg-quick.new" "$SD_TOOLS/wg-quick" || return 1
  fi
  if [ -f "$pk_b/tools/awg-quick" ]; then
    { echo "#!$SD_TOOLS/bash"; tail -n +2 "$pk_b/tools/awg-quick" | sd_fix_awg_quick; } > "$SD_TOOLS/awg-quick.new" \
      && chmod 755 "$SD_TOOLS/awg-quick.new" && mv -f "$SD_TOOLS/awg-quick.new" "$SD_TOOLS/awg-quick" || return 1
    sd_awg_quick_ok "$SD_TOOLS/awg-quick" || { echo "awg-quick still calls wg or /var/run/wireguard after the fix" >&2; return 1; }
  fi
  # the @loader_path libraries of openvpn / bash (openssl, lzo, lz4, pkcs11-helper, readline, ...)
  for pk_f in "$pk_b"/tools/*.dylib; do
    [ -f "$pk_f" ] || continue
    sd_put "$pk_f" "$SD_TOOLS/$(basename "$pk_f")" || return 1
  done
  for pk_d in v2ray xray hysteria2; do
    [ -d "$pk_b/$pk_d" ] || { echo "bundle: no $pk_d/ (skipped)" >&2; continue; }
    rm -rf "$SD_ROOT/$pk_d.new" && cp -R "$pk_b/$pk_d" "$SD_ROOT/$pk_d.new" \
      && rm -rf "$SD_ROOT/$pk_d" && mv "$SD_ROOT/$pk_d.new" "$SD_ROOT/$pk_d" || return 1
  done
  sd_harden
}

# plat_install_bin SRC NAME: put sentinel-dvpnd / sentinel-dvpn in the root-owned bin dir. Root.
plat_install_bin() { install -d -m 755 "$SD_ROOT" "$SD_BIN" && sd_put "$1" "$SD_BIN/$2" && sd_harden; }

# root:wheel, no group/other write, no quarantine flag (Gatekeeper would block an unsigned download)
sd_harden() {
  chown -R root:wheel "$SD_ROOT" && chmod -R go-w "$SD_ROOT" || return 1
  xattr -dr com.apple.quarantine "$SD_ROOT" 2>/dev/null || echo "note: no quarantine flag to remove under $SD_ROOT" >&2
  return 0
}

# plat_link_cli: sentinel-dvpn (and jq when macOS has none) on the default PATH, as symlinks only
plat_link_cli() {
  install -d -m 755 "$SD_LINKDIR" || return 1
  ln -sf "$SD_BIN/sentinel-dvpn" "$SD_LINKDIR/sentinel-dvpn" && ln -sf "$SD_BIN/sentinel-dvpnd" "$SD_LINKDIR/sentinel-dvpnd" || return 1
  if ! [ -x /usr/bin/jq ] && [ -x "$SD_TOOLS/jq" ]; then ln -sf "$SD_TOOLS/jq" "$SD_LINKDIR/jq" || return 1; fi
  return 0
}

# plat_pf_clean: drop only OUR stale pf attach line and empty our anchor, never anything else (the macOS app's
# _lib.sh pf_drop_our_attach). A stale attach makes the next kill-switch connect fail closed. Root.
plat_pf_clean() {
  pfctl -a "sentinel-dvpn-$INSTANCE" -F all >/dev/null 2>&1 || echo "note: pf anchor sentinel-dvpn-$INSTANCE was empty or absent" >&2
  pc_rules=$(pfctl -sr 2>/dev/null) || pc_rules=""
  printf '%s\n' "$pc_rules" | grep -qE '^anchor "sentinel-dvpn-' || return 0
  printf '%s\n' "$pc_rules" | grep -vE '^anchor "sentinel-dvpn-' | pfctl -R -f - >/dev/null 2>&1
  ! pfctl -sr 2>/dev/null | grep -qE '^anchor "sentinel-dvpn-'
}

# ─── portability one-liners ───
plat_sed_i() { sed -i '' "$@"; }                            # plat_sed_i <expr> <file>
plat_mode() { stat -f %Lp "$1"; }                           # octal permission bits, e.g. 600
plat_user_home() { dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | awk '{ print $2; exit }'; }
plat_user_group() { id -gn "$1"; }
# plat_resolve_ipv4 HOST: the first IPv4 address (no getent on macOS; dscacheutil asks the system resolver)
plat_resolve_ipv4() { dscacheutil -q host -a name "$1" 2>/dev/null | awk '/^ip_address:/ { print $2; exit }'; }
# plat_b64: stdin → base64 on one line (BSD base64 has no -w0)
plat_b64() { base64 | tr -d '\n'; }
# plat_shred FILE: delete a temporary copy of a secret key. No shred on macOS. rm -P overwrites first
# (on APFS / SSD the overwrite is not guaranteed; the copy is short-lived and mode 600 either way).
plat_shred() { rm -P "$1"; }
# plat_sha256_check SUMS DIR: every file SUMS lists must exist in DIR and match (the same rule as
# lib.sh's Linux body: a listed file that is missing FAILS, so a bundle cannot silently lose a file).
# 0 = all listed files match and at least one was checked.
plat_sha256_check() {
  sc_n=0
  while read -r sc_h sc_f; do
    [ -n "$sc_h" ] || continue
    sc_f=${sc_f#\*}
    [ -f "$2/$sc_f" ] || { echo "$sc_f: FAILED open (listed in $1, missing in $2)" >&2; return 1; }
    sc_got=$(shasum -a 256 "$2/$sc_f" | awk '{ print $1 }')
    printf '+ shasum -a 256 %s\n' "$2/$sc_f" >&2
    [ "$sc_got" = "$sc_h" ] || { echo "$sc_f: FAILED (want $sc_h, got $sc_got)" >&2; return 1; }
    echo "$sc_f: OK" >&2; sc_n=$((sc_n + 1))
  done < "$1"
  [ $sc_n -gt 0 ]
}
# plat_group_add USER: the socket group (created if missing) and USER in it. Root.
plat_group_add() {
  dscl . -read /Groups/sentinel-dvpn >/dev/null 2>&1 || dseditgroup -o create sentinel-dvpn || return 1
  dseditgroup -o edit -a "$1" -t user sentinel-dvpn || return 1
  # macOS keeps the user's old group list for about 2 minutes: until then the user cannot enter the instance folder and
  # a running daemon looks absent (measured: 120 s). Flush that cache, so the first connect after an install works.
  dsmemberutil flushcache >&2 || echo "dsmemberutil flushcache failed: $1 may need 2 minutes before the daemon socket is visible" >&2
}
plat_group_add_cmd() { printf 'sudo dseditgroup -o edit -a %s -t user sentinel-dvpn' "$1"; }
