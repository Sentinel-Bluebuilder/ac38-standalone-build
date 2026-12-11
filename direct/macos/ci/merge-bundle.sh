#!/bin/bash
# ─── direct/macos/ci/merge-bundle.sh: base bundle (LEAD) + tools/ (macos-tools run) → one BUNDLE_DIR ───
#
#   BASE_URL=<…/standalone-darwin-arm64-base.tar.gz> BASE_SHA256=<64 hex> TOOLS_DIR=<tools artifact dir> \
#   OUT=<dir> bash direct/macos/ci/merge-bundle.sh
#
# 1. downloads the base tarball and refuses it unless its SHA-256 is BASE_SHA256 (the LEAD's pin; a workflow input)
# 2. unpacks it (no top folder: bin/, v2ray/, xray/, hysteria2/, SHA256SUMS) and checks every file it lists
# 3. checks TOOLS_DIR/tools/* against TOOLS_DIR/SHA256SUMS (the tools run's own list, "tools/<f>" paths)
# 4. copies tools/ (and licenses/) in and appends the tools lines to the bundle's SHA256SUMS; a tools line the base
#    already lists is refused (one owner per file)
# install.sh then checks the merged SHA256SUMS again, file by file (a listed file that is missing fails).
# Runs on the runner. bash 3.2 safe.
set -euo pipefail
: "${BASE_URL:?}" "${BASE_SHA256:?}" "${TOOLS_DIR:?}" "${OUT:?}"
case $BASE_SHA256 in *[!0-9a-f]*|'') echo "BASE_SHA256 must be 64 lowercase hex" >&2; exit 3 ;; esac
[ ${#BASE_SHA256} = 64 ] || { echo "BASE_SHA256 must be 64 lowercase hex" >&2; exit 3; }

# check_sums SUMS DIR: every listed file exists in DIR and matches
check_sums() {
  local n=0 h f got
  while read -r h f; do
    [ -n "$h" ] || continue
    f=${f#\*}
    [ -f "$2/$f" ] || { echo "$f: listed in $1, missing" >&2; return 1; }
    got=$(shasum -a 256 "$2/$f" | awk '{ print $1 }')
    [ "$got" = "$h" ] || { echo "$f: FAILED (want $h, got $got)" >&2; return 1; }
    n=$((n + 1))
  done < "$1"
  [ $n -gt 0 ] || { echo "$1 lists no files" >&2; return 1; }
  echo "$1: $n files OK" >&2
}

rm -rf "$OUT"; mkdir -p "$OUT"
T=$(mktemp -d "${RUNNER_TEMP:-/tmp}/base.XXXXXX")
echo "+ curl -fsSL -o base.tar.gz $BASE_URL" >&2
curl -fsSL --retry 3 -o "$T/base.tar.gz" "$BASE_URL"
GOT=$(shasum -a 256 "$T/base.tar.gz" | awk '{ print $1 }')
[ "$GOT" = "$BASE_SHA256" ] || { echo "base bundle SHA-256 $GOT is not the pinned $BASE_SHA256: refused" >&2; exit 5; }
echo "base bundle SHA-256 OK ($GOT)" >&2
tar -xzf "$T/base.tar.gz" -C "$OUT"
[ -f "$OUT/SHA256SUMS" ] || { echo "the base bundle has no SHA256SUMS" >&2; exit 5; }
check_sums "$OUT/SHA256SUMS" "$OUT"

[ -f "$TOOLS_DIR/SHA256SUMS" ] && [ -d "$TOOLS_DIR/tools" ] || { echo "TOOLS_DIR=$TOOLS_DIR has no tools/ + SHA256SUMS" >&2; exit 3; }
check_sums "$TOOLS_DIR/SHA256SUMS" "$TOOLS_DIR"
if awk '{ print $2 }' "$TOOLS_DIR/SHA256SUMS" | grep -vq '^tools/'; then echo "the tools SHA256SUMS lists a file outside tools/" >&2; exit 5; fi
if awk '$2 ~ /^tools\// { f = 1 } END { exit !f }' "$OUT/SHA256SUMS"; then echo "the base bundle already lists tools/ files" >&2; exit 5; fi

cp -R "$TOOLS_DIR/tools" "$OUT/tools"
[ ! -d "$TOOLS_DIR/licenses" ] || cp -R "$TOOLS_DIR/licenses" "$OUT/licenses"
# artifact zips drop the exec bit; install.sh installs with explicit modes, this is only for a by-hand look
find "$OUT/tools" -type f -exec chmod 755 {} +
cat "$TOOLS_DIR/SHA256SUMS" >> "$OUT/SHA256SUMS"
check_sums "$OUT/SHA256SUMS" "$OUT"
rm -rf "$T"
echo "merged bundle: $OUT ($(wc -l < "$OUT/SHA256SUMS" | tr -d ' ') files listed)" >&2
