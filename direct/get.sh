#!/bin/sh
# ─── get.sh: one-line install of the standalone Agentic Privacy tools (Linux x64, macOS Apple silicon; no app) ───
#
#   curl -fsSL https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.sh | sh
#
# or read it first: curl -fsSLO <same URL>, then: sh get.sh
#
# What it does:
#   1. downloads this release's SHA256SUMS and checks it against the hash written into this file
#   2. downloads the scripts (agentic-privacy-direct.tar.gz), checks them, unpacks them into ./agentic-privacy
#      (DIR=<path> to choose another place)
#   3. runs `sudo sh direct/install.sh`, which downloads the bundle for your OS and checks every file in it
# Nothing is paid. Solana devnet only. The last line on stdout is install.sh's JSON line.
#
# Env passed on to install.sh: KEYFILE, OWNER, SKIP_PROTOCOLS, KILL_SWITCH, INSTANCE.
set -eu

RELEASE=@@RELEASE@@
SUMS_SHA=@@SUMS_SHA@@
AGAIN="curl -fsSL $RELEASE/get.sh | sh"   # main adds the settings you passed

say() { printf '%s\n' "$*" >&2; }
# One JSON line on stdout, like every script in direct/ (docs/DIRECT-REFERENCE.md).
die() { # <exit> <code> <error> <next>
  say "error: $3"
  printf '{"ok":false,"step":"get","code":"%s","money":"none","moneyNote":"Nothing was paid.","error":"%s","next":"%s"}\n' "$2" "$3" "$4"
  exit "$1"
}
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# everything runs inside main, called on the last line: a download cut midway then runs nothing
main() {
# a rerun must keep your settings: without KEYFILE, for example, it would make a new owner key
KEEP=""
for v in DIR KEYFILE OWNER SKIP_PROTOCOLS KILL_SWITCH INSTANCE; do
  eval "val=\${$v:-}"
  [ -n "$val" ] || continue
  case "$val" in *[\'\"\\]*) die 3 usage "$v may not hold quotes or backslashes" "$AGAIN" ;; esac
  KEEP="$KEEP$v='$val' "
done
AGAIN="curl -fsSL $RELEASE/get.sh | ${KEEP}sh"
DIR=${DIR:-$PWD/agentic-privacy}
# the script changes folder below, so a relative path must be made absolute first
case "$DIR" in /*) ;; *) DIR=$PWD/$DIR ;; esac
case "${KEYFILE:-}" in ''|/*) ;; *) KEYFILE=$PWD/$KEYFILE ;; esac

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64|Darwin-arm64) ;;
  *) die 3 unsupported-arch "no standalone build for $(uname -s) $(uname -m): use the app" \
       "curl -fsSL https://raw.githubusercontent.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/main/install.sh | sh" ;;
esac
for t in curl tar sudo; do
  command -v "$t" >/dev/null 2>&1 || die 3 tool-missing "$t is not installed" "command -v $t"
done
case "$DIR" in *[!A-Za-z0-9_./+-]*) die 3 usage "DIR may hold only letters, digits and _ . / + -" "$AGAIN" ;; esac

# a git clone holds the same files: replacing direct/ there would delete someone's uncommitted work
[ ! -e "$DIR/.git" ] || die 3 usage "$DIR is a git clone; choose another folder with DIR=" "curl -fsSL $RELEASE/get.sh | DIR=$HOME/agentic-privacy sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fetch() { curl -fsSL --retry 3 --proto '=https' -o "$TMP/$1" "$RELEASE/$1" || die 6 download-failed "could not download $RELEASE/$1" "$AGAIN"; }

fetch SHA256SUMS
[ "$(sha "$TMP/SHA256SUMS")" = "$SUMS_SHA" ] || die 5 checksum-mismatch "SHA256SUMS differs from the hash in get.sh; nothing installed" "$AGAIN"
fetch agentic-privacy-direct.tar.gz
WANT=$(awk '$2 == "agentic-privacy-direct.tar.gz" { print $1; exit }' "$TMP/SHA256SUMS")
[ -n "$WANT" ] && [ "$(sha "$TMP/agentic-privacy-direct.tar.gz")" = "$WANT" ] \
  || die 5 checksum-mismatch "agentic-privacy-direct.tar.gz differs from SHA256SUMS; nothing installed" "$AGAIN"

mkdir -p "$DIR" || die 1 unknown "could not make the folder $DIR" "$AGAIN"
# an older copy of these scripts goes first, so no file that this release dropped stays behind
if [ -f "$DIR/direct/install.sh" ] && [ -f "$DIR/direct/soltx.py" ]; then rm -rf "$DIR/direct"; fi
tar -xzf "$TMP/agentic-privacy-direct.tar.gz" -C "$DIR" || die 1 unknown "could not unpack the scripts into $DIR" "$AGAIN"
# a later plain install.sh uses this same release (line 1: its URL, line 2: the SHA-256 of its SHA256SUMS)
printf '%s\n%s\n' "$RELEASE" "$SUMS_SHA" > "$DIR/direct/RELEASE"
say "scripts are in $DIR; installing (sudo asks for your password)"
cd "$DIR"

# BUNDLE_SUMS_SHA256: install.sh downloads SHA256SUMS itself and must get this same file
set -- BUNDLE_URL="$RELEASE" BUNDLE_SUMS_SHA256="$SUMS_SHA"
[ -n "${KEYFILE:-}" ] && set -- "$@" KEYFILE="$KEYFILE"
[ -n "${OWNER:-}" ] && set -- "$@" OWNER="$OWNER"
[ -n "${SKIP_PROTOCOLS:-}" ] && set -- "$@" SKIP_PROTOCOLS="$SKIP_PROTOCOLS"
[ -n "${KILL_SWITCH:-}" ] && set -- "$@" KILL_SWITCH="$KILL_SWITCH"
[ -n "${INSTANCE:-}" ] && set -- "$@" INSTANCE="$INSTANCE"
rc=0
# not the pipe of `curl | sh`: a command reading stdin would eat the rest (sudo asks on the terminal itself)
sudo "$@" sh direct/install.sh </dev/null > "$TMP/out" || rc=$?
case "$(tail -n 1 "$TMP/out")" in
  '{"ok":'*) ;;
  *) cat "$TMP/out" >&2
     [ "$rc" != 0 ] || rc=1
     die "$rc" install-failed "the installer did not finish (sudo refused, or it was stopped)" "$AGAIN" ;;
esac
# the next commands run from $DIR, and your shell is not there: put the cd into "next"
sed -e "\$ s|\"next\":\"|\"next\":\"cd $DIR \&\& |" "$TMP/out"
[ "$rc" != 0 ] || say "run every next command from: cd $DIR"
exit "$rc"
}
main
