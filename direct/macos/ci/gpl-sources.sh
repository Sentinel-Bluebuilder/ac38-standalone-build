#!/usr/bin/env bash
# ─── gpl-sources.sh: one archive with the source of every copyleft program in the bundles ───
#   bash direct/macos/ci/gpl-sources.sh <out.tar.gz>
# The release carries it next to the binaries (GPL: source from the same place). Every source must match its pin:
# tools.lock for the macOS tools, the line below for the OpenVPN Windows installer. Same inputs give the same bytes.
set -euo pipefail
OUT=${1:?usage: gpl-sources.sh <out.tar.gz>}
case "$OUT" in /*) ;; *) OUT=$PWD/$OUT ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
# the build recipe of OpenVPN-2.6.23-I002-amd64.msi (unmodified upstream installer in the Windows bundle)
WIN_BUILD=5d4139bbda6feea5077954bbbb717c256c71ba03
WIN_BUILD_SHA=d6258bee0188ea79968d44dad983c31349d083da214f1845eaab38eec8badac9
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
S=$W/gpl-sources; mkdir -p "$S"
for name in openvpn bash lzo wireguard-tools amneziawg-tools; do
  read -r version kind url pin < <(awk -v n="$name" '$1 == n { print $2, $3, $4, $5 }' "$HERE/tools.lock")
  [ -n "${pin:-}" ] && [ "$pin" != - ] || { echo "gpl-sources: $name has no pin in tools.lock" >&2; exit 5; }
  case $kind in
    tar)
      curl -fsSL --retry 3 -o "$S/$name-$version.tar.gz" "$url"
      printf '%s  %s\n' "$pin" "$S/$name-$version.tar.gz" | sha256sum -c - >&2 ;;
    git)
      git -c advice.detachedHead=false clone -q --depth 1 --branch "$version" "$url" "$W/$name"
      got=$(git -C "$W/$name" rev-parse HEAD)
      [ "$got" = "$pin" ] || { echo "gpl-sources: $name is $got, tools.lock wants $pin" >&2; exit 5; }
      git -C "$W/$name" archive --prefix="$name-$version/" HEAD | gzip -n > "$S/$name-$version.tar.gz"
      echo "$name: commit OK" >&2 ;;
    *) echo "gpl-sources: $name has kind $kind" >&2; exit 1 ;;
  esac
done
curl -fsSL --retry 3 -o "$S/openvpn-build-$WIN_BUILD.tar.gz" "https://codeload.github.com/OpenVPN/openvpn-build/tar.gz/$WIN_BUILD"
printf '%s  %s\n' "$WIN_BUILD_SHA" "$S/openvpn-build-$WIN_BUILD.tar.gz" | sha256sum -c - >&2
cp "$HERE/build-tools.sh" "$HERE/tools.lock" "$S/"     # how the macOS tools were built from these sources
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2026-12-12 00:00:00 UTC' -C "$W" -cf - gpl-sources | gzip -n > "$OUT"
tar -tzf "$OUT" >&2
