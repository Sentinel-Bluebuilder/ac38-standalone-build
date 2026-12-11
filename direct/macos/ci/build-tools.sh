#!/bin/bash
# ─── direct/macos/ci/build-tools.sh: build the macOS bundle's tools/ from pinned source (darwin-arm64) ───
#
# Runs on a GitHub Actions macOS runner (macos-15, arm64), never on a laptop. Output in $OUT (default ./out):
#   tools/{wg,wg-quick,wireguard-go,awg,awg-quick,amneziawg-go,openvpn,bash}
#   SHA256SUMS            one line per file, path relative to the bundle root ("tools/wg"): install.sh's format
#   tools.lock.recorded   every source as found (version, url, sha256 / commit): the pins for tools.lock
#   versions.txt          each program's own --version line
#   otool.txt             `otool -L` of every Mach-O: the proof that nothing loads from Homebrew
#   licenses/             each project's license file (GPL/LGPL: the bundle ships them with the binaries)
#
# No Homebrew anywhere: PATH is the system dirs plus Go, pkg-config is off, and OpenVPN links OpenSSL, LZO
# and LZ4 statically from our own builds. So the bundle has no *.dylib. otool.txt proves it: the run fails
# if any binary loads something outside /usr/lib or /System.
#
#   MODE=verify (default)  every source must match tools.lock; an unpinned ("-") source fails the run
#   MODE=record            unpinned sources are taken as found and written to tools.lock.recorded; pinned ones
#                          still have to match. Use it once, then commit the recorded values in tools.lock.
#
# bash 3.2 safe (the runner's /bin/bash): no associative arrays, no ${x,,}, no mapfile.
set -euo pipefail

HERE=$(cd -P "$(dirname "$0")" && pwd -P)
LOCK=${LOCK:-$HERE/tools.lock}
MODE=${MODE:-verify}
OUT=${OUT:-$PWD/out}
WORK=${WORK:-$PWD/work}
JOBS=$(sysctl -n hw.ncpu)

case $MODE in verify|record) ;; *) echo "MODE must be verify or record (got $MODE)" >&2; exit 3 ;; esac
[ "$(uname -s)" = Darwin ] || { echo "this builds macOS tools: run it on macOS" >&2; exit 3; }
[ "$(uname -m)" = arm64 ] || { echo "darwin-arm64 only for now (this host is $(uname -m))" >&2; exit 3; }
command -v go >/dev/null || { echo "go is not on PATH (actions/setup-go)" >&2; exit 3; }

# ─── isolate from Homebrew ───
GO_DIR=$(dirname "$(command -v go)")
export PATH="$GO_DIR:/usr/bin:/bin:/usr/sbin:/sbin"
unset CPATH LIBRARY_PATH C_INCLUDE_PATH PKG_CONFIG_PATH || echo "note: nothing to unset" >&2
export PKG_CONFIG=/usr/bin/false PKG_CONFIG_LIBDIR=/nonexistent
export MACOSX_DEPLOYMENT_TARGET=13.0
export CC=/usr/bin/clang CFLAGS="-O2 -arch arm64"
export CGO_ENABLED=0 GOFLAGS=-mod=readonly GOTOOLCHAIN=local

rm -rf "$OUT" "$WORK"
mkdir -p "$OUT/tools" "$OUT/licenses" "$WORK/src" "$WORK/deps"
DEPS=$WORK/deps
REC=$OUT/tools.lock.recorded
printf '# recorded %s by build-tools.sh MODE=%s on %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MODE" "$(sw_vers -productVersion)" > "$REC"

say() { printf '\n=== %s\n' "$*" >&2; }

# lock_get NAME → "version kind url pin" (fails when NAME has no line)
lock_get() {
  awk -v n="$1" '$1 == n { print $2, $3, $4, $5; f = 1; exit } END { exit !f }' "$LOCK" \
    || { echo "tools.lock has no line for $1" >&2; exit 1; }
}

# fetch NAME: the source in $WORK/src/NAME (unpacked tarball or git checkout), checked against its pin
fetch() {
  local name=$1 version kind url pin got
  read -r version kind url pin <<EOF
$(lock_get "$name")
EOF
  say "fetch $name $version ($kind)"
  case $kind in
    tar)
      curl -fsSL --retry 3 -o "$WORK/src/$name.tar.gz" "$url"
      got=$(shasum -a 256 "$WORK/src/$name.tar.gz" | awk '{ print $1 }')
      mkdir -p "$WORK/src/$name"
      tar -xzf "$WORK/src/$name.tar.gz" -C "$WORK/src/$name" --strip-components 1 ;;
    git)
      git -c advice.detachedHead=false clone -q --depth 1 --branch "$version" "$url" "$WORK/src/$name"
      got=$(git -C "$WORK/src/$name" rev-parse HEAD) ;;
    *) echo "tools.lock: $name has kind $kind (tar or git)" >&2; exit 1 ;;
  esac
  printf '%-16s %-14s %s %s %s\n' "$name" "$version" "$kind" "$url" "$got" >> "$REC"
  if [ "$pin" = - ]; then
    [ "$MODE" = record ] || { echo "$name is not pinned in tools.lock (found $got): run once with MODE=record, then commit the pin" >&2; exit 5; }
    echo "$name: recorded $got (unpinned, MODE=record)" >&2
  elif [ "$got" != "$pin" ]; then
    echo "$name: PIN MISMATCH: tools.lock wants $pin, the source is $got. Not built." >&2; exit 5
  else
    echo "$name: pin OK ($got)" >&2
  fi
}

lic() { # lic NAME FILE...: the first license file that exists → licenses/NAME.txt
  local n=$1 f; shift
  for f in "$@"; do [ -f "$f" ] && { cp "$f" "$OUT/licenses/$n.txt"; return 0; }; done
  echo "$n: no license file found in $*" >&2; exit 1
}

# ─── static libraries for OpenVPN ───
fetch openssl
say "build openssl (static)"
# --openssldir: where the CLI looks for openssl.cnf; none is shipped (pkey / pkeyutl need none)
( cd "$WORK/src/openssl" && ./Configure darwin64-arm64-cc no-shared no-tests no-docs no-module --prefix="$DEPS" --libdir=lib \
    --openssldir=/Library/SentinelDirect/ssl >/dev/null \
  && make -j"$JOBS" >/dev/null && make install_sw >/dev/null )
# the openssl CLI too: macOS /usr/bin/openssl is LibreSSL, and lib.sh's signer needs ed25519 `pkeyutl -sign -rawin`
install -m 755 "$DEPS/bin/openssl" "$OUT/tools/openssl"
lic openssl "$WORK/src/openssl/LICENSE.txt"

fetch lzo
say "build lzo (static)"
( cd "$WORK/src/lzo" && ./configure --disable-shared --enable-static --prefix="$DEPS" >/dev/null && make -j"$JOBS" >/dev/null && make install >/dev/null )
lic lzo "$WORK/src/lzo/COPYING"

fetch lz4
say "build lz4 (static)"
( cd "$WORK/src/lz4" && make -j"$JOBS" -C lib liblz4.a >/dev/null \
  && install -d "$DEPS/lib" "$DEPS/include" && install -m 644 lib/liblz4.a "$DEPS/lib/" && install -m 644 lib/lz4.h lib/lz4hc.h lib/lz4frame.h "$DEPS/include/" )
lic lz4 "$WORK/src/lz4/lib/LICENSE" "$WORK/src/lz4/LICENSE"

# ─── OpenVPN, linked against the static libraries above ───
# configure's AC_CHECK_LIB links "-llz4" / "-llzo2": they need -L to our dir (a bare .a path is not enough; run
# 48812644211 "No compatible LZ4 compression library found"). $DEPS/lib holds only .a files (no-shared,
# --disable-shared, liblz4.a), so -l resolves to the static ones; the otool gate below proves it.
fetch openvpn
say "build openvpn"
( cd "$WORK/src/openvpn" && ./configure \
    OPENSSL_CFLAGS="-I$DEPS/include" OPENSSL_LIBS="$DEPS/lib/libssl.a $DEPS/lib/libcrypto.a" \
    LZO_CFLAGS="-I$DEPS/include" LZO_LIBS="-L$DEPS/lib -llzo2" \
    LZ4_CFLAGS="-I$DEPS/include" LZ4_LIBS="-L$DEPS/lib -llz4" \
    --disable-plugin-auth-pam --disable-plugin-down-root --disable-pkcs11 --disable-debug --enable-lzo --enable-lz4 >/dev/null \
  && make -j"$JOBS" >/dev/null )
install -m 755 "$WORK/src/openvpn/src/openvpn/openvpn" "$OUT/tools/openvpn"
lic openvpn "$WORK/src/openvpn/COPYING"

# ─── bash 5 (wg-quick / awg-quick need bash 4+; macOS ships 3.2) ───
fetch bash
say "build bash"
( cd "$WORK/src/bash" && ./configure --disable-nls --without-bash-malloc --enable-readline --with-installed-readline=no >/dev/null \
  && make -j"$JOBS" >/dev/null )
install -m 755 "$WORK/src/bash/bash" "$OUT/tools/bash"
lic bash "$WORK/src/bash/COPYING"

# ─── WireGuard ───
fetch wireguard-tools
say "build wg"
make -C "$WORK/src/wireguard-tools/src" -j"$JOBS" wg >/dev/null
install -m 755 "$WORK/src/wireguard-tools/src/wg" "$OUT/tools/wg"
install -m 755 "$WORK/src/wireguard-tools/src/wg-quick/darwin.bash" "$OUT/tools/wg-quick"
lic wireguard-tools "$WORK/src/wireguard-tools/COPYING"

fetch wireguard-go
say "build wireguard-go"
( cd "$WORK/src/wireguard-go" && go build -trimpath -ldflags=-buildid= -o "$OUT/tools/wireguard-go" . )
lic wireguard-go "$WORK/src/wireguard-go/LICENSE"

# ─── AmneziaWG (the macOS app's pins; awg-quick is shipped as upstream wrote it, install fixes it: platform.sh) ───
fetch amneziawg-tools
say "build awg"
make -C "$WORK/src/amneziawg-tools/src" -j"$JOBS" wg >/dev/null
install -m 755 "$WORK/src/amneziawg-tools/src/wg" "$OUT/tools/awg"
install -m 755 "$WORK/src/amneziawg-tools/src/wg-quick/darwin.bash" "$OUT/tools/awg-quick"
lic amneziawg-tools "$WORK/src/amneziawg-tools/COPYING"

fetch amneziawg-go
say "build amneziawg-go"
( cd "$WORK/src/amneziawg-go" && go build -trimpath -ldflags=-buildid= -o "$OUT/tools/amneziawg-go" . )
lic amneziawg-go "$WORK/src/amneziawg-go/LICENSE"

# ─── checks: arm64, nothing loaded from outside the OS, each program starts ───
say "check Mach-O linkage"
: > "$OUT/otool.txt"
BAD=0
for f in "$OUT"/tools/*; do
  file -b "$f" | grep -q 'Mach-O' || continue
  file -b "$f" | grep -q 'arm64' || { echo "$f is not arm64: $(file -b "$f")" >&2; BAD=1; }
  { echo "## tools/$(basename "$f")"; otool -L "$f" | tail -n +2; } >> "$OUT/otool.txt"
  # every load path must be the OS's own: /usr/lib or /System; no Homebrew, /usr/local, @rpath, @loader_path
  if otool -L "$f" | tail -n +2 | awk '{ print $1 }' | grep -vE '^(/usr/lib/|/System/)' | grep -q .; then
    echo "tools/$(basename "$f") loads a library outside the OS:" >&2
    otool -L "$f" | tail -n +2 | awk '{ print $1 }' | grep -vE '^(/usr/lib/|/System/)' >&2
    BAD=1
  fi
done
cat "$OUT/otool.txt" >&2
[ $BAD = 0 ] || { echo "linkage check FAILED" >&2; exit 1; }
! grep -qE '/opt/homebrew|/usr/local' "$OUT/otool.txt" || { echo "a Homebrew path is in otool.txt" >&2; exit 1; }

say "versions"
{
  echo "openvpn:      $("$OUT/tools/openvpn" --version 2>&1 | head -1)"
  echo "bash:         $("$OUT/tools/bash" --version | head -1)"
  echo "wg:           $("$OUT/tools/wg" --version 2>&1 | head -1)"
  echo "awg:          $("$OUT/tools/awg" --version 2>&1 | head -1)"
  echo "wireguard-go: $("$OUT/tools/wireguard-go" --version 2>&1 | head -1)"
  echo "amneziawg-go: $("$OUT/tools/amneziawg-go" --version 2>&1 | head -1)"
} | tee "$OUT/versions.txt" >&2
# a program that cannot start prints nothing useful: every line needs a version number
if awk -F': *' '$2 !~ /[0-9]+\.[0-9]+/ { print; f = 1 } END { exit !f }' "$OUT/versions.txt" >&2; then
  echo "a tool did not print a version (above)" >&2; exit 1
fi
"$OUT/tools/bash" -c '[ "${BASH_VERSINFO[0]}" -ge 4 ]' || { echo "built bash is not 4+" >&2; exit 1; }
# the exact openssl calls lib.sh's sol_send makes: ed25519 key, DER public key, raw one-shot sign
say "openssl ed25519 smoke test (lib.sh sol_send)"
echo "openssl:      $("$OUT/tools/openssl" version)" | tee -a "$OUT/versions.txt" >&2
( umask 077; t=$(mktemp -d "$WORK/ossl.XXXXXX")
  "$OUT/tools/openssl" genpkey -algorithm ed25519 -out "$t/edkey" \
  && "$OUT/tools/openssl" pkey -in "$t/edkey" -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n' | grep -qE '^[0-9a-f]{64}$' \
  && printf 'message' > "$t/m.bin" \
  && "$OUT/tools/openssl" pkeyutl -sign -inkey "$t/edkey" -rawin -in "$t/m.bin" -out "$t/s.bin" \
  && [ "$(wc -c < "$t/s.bin" | tr -d ' ')" = 64 ] \
  && "$OUT/tools/openssl" pkeyutl -verify -pubin -inkey <("$OUT/tools/openssl" pkey -in "$t/edkey" -pubout) -rawin -in "$t/m.bin" -sigfile "$t/s.bin" >&2
  rc=$?; rm -rf "$t"; exit $rc ) || { echo "openssl cannot do lib.sh's ed25519 sign" >&2; exit 1; }
# what macOS itself has, for the record (LibreSSL): does IT do it? (informational, never fails the run)
{ echo "system openssl: $(/usr/bin/openssl version 2>&1)"
  t=$(mktemp -d "$WORK/sys.XXXXXX")
  if /usr/bin/openssl genpkey -algorithm ed25519 -out "$t/edkey" 2>"$t/e" && printf m > "$t/m" \
     && /usr/bin/openssl pkeyutl -sign -inkey "$t/edkey" -rawin -in "$t/m" -out "$t/s" 2>>"$t/e"; then
    echo "system openssl ed25519 -rawin sign: works"
  else echo "system openssl ed25519 -rawin sign: FAILS ($(tr '\n' ' ' < "$t/e" | cut -c1-200))"; fi
  rm -rf "$t"; } | tee -a "$OUT/versions.txt" >&2

say "SHA256SUMS"
( cd "$OUT" && find tools -type f | LC_ALL=C sort | while read -r f; do shasum -a 256 "$f"; done ) > "$OUT/SHA256SUMS"
cat "$OUT/SHA256SUMS" >&2
echo "done: $OUT" >&2
