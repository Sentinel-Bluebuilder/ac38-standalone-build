#!/bin/bash
# ─── direct/macos/ci/uninstall-test.sh: runs uninstall-commands.sh (the documented commands) and checks the result ───
# CI runner only, after an install: it deletes the install. Signs nothing. The commands run in zsh, the Mac's default.
# 1. next to a stand-in for the macOS app's instance c0: c1 goes, c0, the group and the owner key stay
# 2. alone: the folder and the group go too, the owner key stays
set -uo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "CI runner only: this deletes the install" >&2; exit 3; }
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT="/Library/Application Support/sentinel-dvpn"; LABEL=co.sentinel.direct.sentinel-dvpnd.c1
APP_PLIST=/Library/LaunchDaemons/co.sentinel.sentinel-dvpnd.c0.plist; KEY=$HOME/.sentinel-dvpn/keys/owner.json
BAD=0
check() { w=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok   $w"; else echo "FAIL $w"; BAD=$((BAD + 1)); fi; }
absent() { ! sudo test -e "$1" && ! sudo test -L "$1"; }
group() { dscl . -read /Groups/sentinel-dvpn; }
keysum() { shasum -a 256 "$KEY" | cut -c1-64; }
gone() {
  check "$1: our service is not loaded" eval '! sudo launchctl print system/$LABEL'
  check "$1: no daemon process of ours" eval '! pgrep -f /Library/SentinelDirect/bin/sentinel-dvpnd'
  for p in "/Library/LaunchDaemons/$LABEL.plist" "$ROOT/c1" /Library/SentinelDirect /Library/Logs/SentinelDirect /usr/local/bin/sentinel-dvpn /usr/local/bin/sentinel-dvpnd; do
    check "$1: gone: $p" absent "$p"; done
  check "$1: owner key unchanged" test "$(keysum)" = "$K0"
}
[ -f "$KEY" ] || { echo "no owner key at the default path: nothing to compare" >&2; exit 1; }
K0=$(keysum)
check "before: our service is loaded" sudo launchctl print "system/$LABEL"
check "before: the group exists" group
[ ! -e "$APP_PLIST" ] && ! sudo test -e "$ROOT/c0" || { echo "a real app instance is here: not touching it" >&2; exit 1; }
sudo mkdir "$ROOT/c0" && echo stand-in | sudo tee "$ROOT/c0/config.toml" "$APP_PLIST" >/dev/null || exit 1
echo "## 1. next to the app's c0"; zsh "$HERE/uninstall-commands.sh" 2>&1
gone "with c0"
check "with c0: the app's folder stays" sudo test -f "$ROOT/c0/config.toml"
check "with c0: the app's plist stays" test -f "$APP_PLIST"
check "with c0: the group stays" group
sudo rm -f "$APP_PLIST" "$ROOT/c0/config.toml"; sudo rmdir "$ROOT/c0"
echo "## 2. alone (and a second run)"; zsh "$HERE/uninstall-commands.sh" 2>&1
gone "alone"
check "alone: the folder is gone" absent "$ROOT"
check "alone: the group is gone" eval '! group'
echo "failed checks: $BAD"
if [ "$BAD" = 0 ]; then echo '{"ok":true,"step":"uninstall"}'; else echo '{"ok":false,"step":"uninstall","code":"uninstall-left-something","money":"none"}'; exit 1; fi
