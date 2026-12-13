#!/usr/bin/env bash
# ─── direct/release.sh: assemble the files of one standalone release (run on a Linux box, not by users) ───
#
#   RELEASE_URL=<https://…/releases/download/direct-v2> LINUX=<tar.gz> WINDOWS=<zip> DARWIN=<tar.gz> \
#   SOURCES=<gpl-sources.tar.gz> bash direct/release.sh <out dir>
#
# In: the three verified bundles (the darwin one already merged with its tools/, direct/macos/ci/merge-bundle.sh) and
# this repository's direct/ + docs/DIRECT.md + docs/DIRECT-REFERENCE.md as committed at HEAD (never the working tree).
# Out: the bundles, agentic-privacy-direct.{tar.gz,zip} (the scripts), get.sh, get.ps1 and SHA256SUMS. get.sh and
# get.ps1 carry SHA256SUMS's own hash, so they accept only the files of this release. Same inputs give the same bytes.
set -euo pipefail
OUT=${1:?usage: release.sh <out dir>}
: "${RELEASE_URL:?}" "${LINUX:?}" "${WINDOWS:?}" "${DARWIN:?}" "${SOURCES:?}"
case "$RELEASE_URL" in https://github.com/*/releases/download/*) ;; *) echo "release: RELEASE_URL is not a GitHub release URL" >&2; exit 2 ;; esac
for v in OUT LINUX WINDOWS DARWIN SOURCES; do
  case "${!v}" in /*) ;; *) printf -v "$v" %s "$PWD/${!v}" ;; esac   # the script changes folder next
done
cd "$(dirname "$0")/.."
ROOT=$PWD
[ -e "$OUT" ] && { echo "release: $OUT exists; give a new directory" >&2; exit 2; }
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
STAMP='2026-12-12 00:00:00 UTC'

cp "$LINUX" "$OUT/standalone-linux-amd64.tar.gz"
cp "$WINDOWS" "$OUT/standalone-windows-amd64.zip"
cp "$DARWIN" "$OUT/standalone-darwin-arm64.tar.gz"
cp "$SOURCES" "$OUT/gpl-sources.tar.gz"   # the source of the GPL programs in the bundles (direct/macos/ci/gpl-sources.sh)

# the scripts an agent runs; CI files, the templates and this script stay out
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/s"
git archive HEAD direct docs/DIRECT.md docs/DIRECT-REFERENCE.md mcp/server.js | tar -x -C "$W/s"
rm -rf "$W/s/direct/ci" "$W/s/direct/macos/ci" "$W/s/direct/windows" "$W/s/direct/dist" \
  "$W/s/direct/get.sh" "$W/s/direct/get.ps1" "$W/s/direct/release.sh" "$W"/s/direct/*.yml
# which commit these scripts come from (in the build repo: the source commit it was mirrored from)
if [ -f SOURCE-SHA ]; then cp SOURCE-SHA "$W/s/SOURCE-COMMIT"; else git rev-parse HEAD > "$W/s/SOURCE-COMMIT"; fi
find "$W/s" -type d -exec chmod 755 {} +
find "$W/s" -type f -exec chmod 644 {} +
find "$W/s" -name '*.sh' -exec chmod 755 {} +
find "$W/s" -exec touch -d "$STAMP" {} +
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="$STAMP" -C "$W/s" -cf - . | gzip -n > "$OUT/agentic-privacy-direct.tar.gz"
(cd "$W/s" && find . -type f | LC_ALL=C sort | TZ=UTC zip -qX "$OUT/agentic-privacy-direct.zip" -@)

cd "$OUT"
sha256sum agentic-privacy-direct.tar.gz agentic-privacy-direct.zip gpl-sources.tar.gz standalone-*.tar.gz standalone-*.zip > SHA256SUMS
SUMS=$(sha256sum SHA256SUMS | cut -d' ' -f1)
for f in get.sh get.ps1; do
  sed -e "s|@@RELEASE@@|$RELEASE_URL|g" -e "s|@@SUMS_SHA@@|$SUMS|g" "$ROOT/direct/$f" > "$f"
  if grep -q '@@' "$f"; then echo "release: $f still has a placeholder" >&2; exit 1; fi
done
cat SHA256SUMS
echo "source commit $(git -C "$ROOT" rev-parse HEAD)"
echo "release files in $OUT; SHA256SUMS is $SUMS"
