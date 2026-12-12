#!/bin/sh
# ─── direct/install.sh: install Sentinel's own client tools for Solana devnet (Linux / macOS, no app) ───
#
#   sudo sh direct/install.sh       # from your normal user; creates your owner key if you have none
#   sudo KEYFILE=$HOME/owner.json sh direct/install.sh   # use a key file you already have (mode 600;
#                                                        # $HOME, not ~: dash does not expand ~ after sudo)
#
# What it does, in order (each command is printed before it runs; safe to run again):
#   1. checks it runs as root and finds the user who called sudo
#   2. gets the bundle and checks every file against its SHA-256 before anything is installed:
#        BUNDLE_DIR=<dir>  an unpacked bundle you already have (bin/, v2ray/, xray/, hysteria2/, SHA256SUMS)
#        BUNDLE_URL=<url>  the standalone release: SHA256SUMS + standalone-<os>-<arch>.tar.gz
#                          BUNDLE_SUMS_SHA256=<hex>: refuse a SHA256SUMS with any other SHA-256 (get.sh sets it)
#        neither, but direct/RELEASE is there (get.sh wrote it: line 1 the release URL, line 2 the SHA-256 of its
#                          SHA256SUMS): that same release, so a plain rerun repairs what get.sh installed
#        neither           the direct-v1 release (sentinel-dvpnd + sentinel-dvpn, direct/SHA256SUMS) plus V2Ray,
#                          Xray and Hysteria2 from their publishers, pinned by version + SHA-256 as the Linux app
#                          (the Linux app's build/deps.lock.json); BUILD=1 builds the two Sentinel binaries with direct/build.sh
#   3. installs the protocol programs: Linux = WireGuard, OpenVPN, nftables (apt), AmneziaWG (ppa:amnezia, else
#      the pinned source build), V2Ray / Xray / Hysteria2 from the bundle; macOS = the bundle's tools.
#      SKIP_PROTOCOLS="amneziawg ..." leaves some out
#   4. puts sentinel-dvpnd + sentinel-dvpn in place
#   5. sentinel-dvpnd init --instance c1 (client role, public devnet RPC). This creates the DEVICE
#      key: a second key that signs and pays fees for the daemon. Your owner key never enters the daemon
#      An instance that is already there is kept; if its config names another owner: wrong-account, nothing changed
#   6. a new instance gets kill_switch = 'off' (see "Remote box" in docs/DIRECT.md: the upstream default 'on' drops
#      all outbound traffic except the tunnel, which cuts SSH). KILL_SWITCH=on or =off sets it; a rerun without
#      KILL_SWITCH keeps what the instance has
#   7. registers the service sentinel-dvpnd@c1 with the protocol programs on its PATH; connect.sh starts
#      it once the grant exists (FOREGROUND=1: skip, run it yourself)
#   8. adds the calling user to the sentinel-dvpn group, so the CLI can reach the daemon socket
#   9. asks the daemon (doctor) whether it finds every protocol's programs: protocol-missing if not
#
# Env: KEYFILE=<path> (an owner key file you already have, e.g. funded: checked and copied in, see step 0),
#      OWNER=<base58> (default: the calling user's "owner" key), BUNDLE_DIR, BUNDLE_URL, BUILD=1, SKIP_PROTOCOLS,
#      KILL_SWITCH=on|off, FOREGROUND=1
#      Put them AFTER sudo (sudo KILL_SWITCH=on sh direct/install.sh): sudo drops variables set before it
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
STEP=install
parse_args "$@"

RELEASE_URL=${RELEASE_URL:-https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v1}
BUNDLE_DIR=${BUNDLE_DIR:-}
BUNDLE_URL=${BUNDLE_URL:-}

[ "$(id -u)" = 0 ] || fail "$E_USAGE" needs-root "run as root" "sudo sh direct/install.sh"
CALLER=${SUDO_USER:-}
for sp in ${SKIP_PROTOCOLS:-}; do
  case " $PROTOCOLS " in *" $sp "*) ;; *) fail "$E_USAGE" usage "SKIP_PROTOCOLS names $sp: not one of $PROTOCOLS" "sudo sh direct/install.sh" none ;; esac
done
case ${KILL_SWITCH:-} in ''|on|off) ;; *) fail "$E_USAGE" usage "KILL_SWITCH=$KILL_SWITCH: only on or off; nothing was changed" "sudo KILL_SWITCH=off sh direct/install.sh" none ;; esac
KS_P=${KILL_SWITCH:+KILL_SWITCH=$KILL_SWITCH }   # a retry line keeps your choice

# instance_owner_check <owner>: an instance is bound to the owner it was made for. With another owner key connect.sh
# would sign a grant as that owner, and the daemon would still deposit from the first owner's tokens. Never re-init over
# it either: the old device key may hold SOL and open deposits. Called before anything is installed, copied or created.
instance_owner_check() {
  [ -f "$CFG" ] || return 0
  IOWNER=$(sed -nE "s/^owner *= *['\"]([1-9A-HJ-NP-Za-km-z]+)['\"].*/\1/p" "$CFG" | head -n 1)
  [ -n "$IOWNER" ] || fail "$E_OTHER" install-failed "instance $INSTANCE exists, but $CFG names no owner" "sudo grep -n owner '$CFG'" none "Nothing was changed."
  [ -n "$1" ] || fail "$E_OPERATOR" no-wallet "instance $INSTANCE ($CFG) belongs to owner $IOWNER, but you have no owner key file; no new key is made for it. Import the key file of that owner" \
    "sudo ${KS_P}KEYFILE=/path/to/owner.json sh direct/install.sh" none "Nothing was changed."
  [ "$IOWNER" = "$1" ] || fail "$E_OTHER" wrong-account "instance $INSTANCE ($CFG) belongs to owner $IOWNER, but this run's owner is $1" \
    "sentinel-dvpn key show owner" none "Nothing was changed."
}

# ─── 0. KEYFILE=<path>: use an owner key file you already have (checked before anything is installed) ───
# It must be a 64-number Solana keypair array with mode 600 (or 400). It is copied, mode 600, to the calling
# user's ~/.sentinel-dvpn/keys/owner.json, where sentinel-dvpn reads it (the owner key never enters the daemon).
# Refused: another owner key already there (it is never overwritten), or OWNER= naming a different address.
KEYFILE=${KEYFILE:-}
if [ -n "$KEYFILE" ]; then
  [ -n "$CALLER" ] || fail "$E_USAGE" usage "KEYFILE= needs sudo from a normal user (not a root shell)" "sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none
  [ -f "$KEYFILE" ] || fail "$E_OPERATOR" keyfile-missing "KEYFILE=$KEYFILE is not a file; nothing was installed, and no new key is made in its place" \
    "ls -l $(dirname "$KEYFILE")" none
  KMODE=$(plat_mode "$KEYFILE")
  case $KMODE in 600|400) ;; *) fail "$E_SAFETY" key-unsafe "KEYFILE=$KEYFILE has mode $KMODE: other users can read it (it is a plain secret key)" \
    "chmod 600 $KEYFILE && sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none ;; esac
  need python3   # reads the key file's address; missing python3 is tool-missing, not "not a keypair"
  # the next shows only the file's size and type, never its bytes (it is a secret key)
  KADDR=$(python3 -I "$HERE/soltx.py" pubkey "$KEYFILE" 2>/dev/null) \
    || fail "$E_USAGE" usage "KEYFILE=$KEYFILE is not a 64-number Solana keypair array" "wc -c $KEYFILE" none
  [ -z "${OWNER:-}" ] || [ "$OWNER" = "$KADDR" ] \
    || fail "$E_OTHER" wrong-account "KEYFILE=$KEYFILE is $KADDR, but OWNER=$OWNER" "sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none
  instance_owner_check "$KADDR"
  CHOME=$(plat_user_home "$CALLER")
  [ -n "$CHOME" ] || fail "$E_OTHER" install-failed "cannot find the home folder of $CALLER" "sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none
  CGROUP=$(plat_user_group "$CALLER")
  DEST=$CHOME/.sentinel-dvpn/keys/owner.json
  if [ -f "$DEST" ]; then
    HAVE=$(python3 -I "$HERE/soltx.py" pubkey "$DEST" 2>/dev/null) || HAVE=unreadable
    [ "$HAVE" = "$KADDR" ] || fail "$E_OTHER" wrong-account "$DEST already holds owner $HAVE, not $KADDR; it is never overwritten" \
      "sentinel-dvpn key show owner" none "Nothing was changed. Move that file away yourself if you mean to replace it."
    echo "KEYFILE: $DEST already holds $KADDR; keeping it" >&2
  else
    step "$E_OTHER" install-failed "sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none \
      install -d -m 700 -o "$CALLER" -g "$CGROUP" "$CHOME/.sentinel-dvpn" "$CHOME/.sentinel-dvpn/keys"
    step "$E_OTHER" install-failed "sudo ${KS_P}KEYFILE=$KEYFILE sh direct/install.sh" none \
      install -m 600 -o "$CALLER" -g "$CGROUP" "$KEYFILE" "$DEST"
  fi
  OWNER=$KADDR
elif [ -f "$CFG" ]; then
  # a rerun without KEYFILE: the owner it will use is OWNER=, else your own key file (section 5 reads the same one)
  if [ -n "${OWNER:-}" ]; then
    instance_owner_check "$OWNER"
  elif [ -n "$CALLER" ]; then
    CKEY=$(plat_user_home "$CALLER")/.sentinel-dvpn/keys/owner.json
    if [ ! -f "$CKEY" ]; then
      instance_owner_check ""   # section 5 would make a NEW owner key, which can never fit this instance
    else
      CADDR=$(sudo -u "$CALLER" sentinel-dvpn key show owner 2>/dev/null | jq -r '.public_key // empty' 2>/dev/null) || CADDR=""
      if [ -n "$CADDR" ]; then instance_owner_check "$CADDR"
      else echo "could not read the address of $CKEY yet; it is compared with the instance's owner after the CLI is installed" >&2; fi
    fi
  fi
fi

# ─── 1. CPU ───
case $(uname -m) in
  x86_64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) fail "$E_USAGE" unsupported-arch "this CPU is $(uname -m): the standalone bundle is built for amd64 (and arm64 where listed); nothing installed. Use the app (Path A): https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet" "grep -n unsupported-arch docs/DIRECT-REFERENCE.md" none ;;
esac
case $(uname -s) in Darwin) OSN=darwin ;; *) OSN=linux ;; esac
need curl

# direct/RELEASE: the release these scripts came with. A rerun without BUNDLE_URL / BUNDLE_DIR / BUILD=1 uses it: the
# direct-v1 fallback below would put other (public-source) binaries over the installed ones, and macOS has no fallback
RELEASE_FILE=${RELEASE_FILE:-$HERE/RELEASE}
if [ -z "$BUNDLE_URL$BUNDLE_DIR" ] && [ "${BUILD:-0}" != 1 ] && [ -e "$RELEASE_FILE" ]; then
  RF_URL=$(sed -n 1p "$RELEASE_FILE") || RF_URL=""
  RF_SUM=$(sed -n 2p "$RELEASE_FILE") || RF_SUM=""
  RF_N=$(awk 'END { print NR }' "$RELEASE_FILE") || RF_N=0
  if [ "$RF_N" != 2 ] || ! printf '%s\n' "$RF_URL" | grep -Eq '^https://[A-Za-z0-9._~:/%-]+$' || ! printf '%s\n' "$RF_SUM" | grep -Eq '^[0-9a-f]{64}$'; then
    fail "$E_USAGE" usage "$RELEASE_FILE is damaged (line 1 must be the release URL, line 2 a SHA-256); nothing installed. Run get.sh again, or set BUNDLE_URL=" "cat '$RELEASE_FILE'" none
  fi
  BUNDLE_URL=$RF_URL; BUNDLE_SUMS_SHA256=$RF_SUM
  echo "using the release these scripts came with: $BUNDLE_URL" >&2
fi

# ─── 2. bundle: every file checked against its SHA-256 before anything is installed ───
TMP=$(mktemp -d)
EXIT_EXTRA='rm -rf "$TMP"'
B=$TMP/bundle
mkdir -p "$B"
if [ -n "$BUNDLE_DIR" ]; then
  [ -f "$BUNDLE_DIR/SHA256SUMS" ] || fail "$E_USAGE" usage "BUNDLE_DIR=$BUNDLE_DIR has no SHA256SUMS" "ls -l $BUNDLE_DIR" none
  plat_sha256_check "$BUNDLE_DIR/SHA256SUMS" "$BUNDLE_DIR" \
    || fail "$E_SAFETY" checksum-mismatch "BUNDLE_DIR=$BUNDLE_DIR: a file differs from its SHA256SUMS (above); nothing installed" "env -u BUNDLE_DIR sudo ${KS_P}sh direct/install.sh" none
  B=$BUNDLE_DIR
elif [ -n "$BUNDLE_URL" ]; then
  # a retry keeps the bundle and its pin: without them it would install the direct-v1 release instead
  BRETRY="sudo ${KS_P}BUNDLE_URL=$BUNDLE_URL ${BUNDLE_SUMS_SHA256:+BUNDLE_SUMS_SHA256=$BUNDLE_SUMS_SHA256 }sh direct/install.sh"
  BA=standalone-$OSN-$ARCH.tar.gz
  step "$E_NETWORK" download-failed "sleep 60 && $BRETRY" none curl -fsSL -o "$TMP/SHA256SUMS" "$BUNDLE_URL/SHA256SUMS"
  # BUNDLE_SUMS_SHA256 (get.sh passes it): the SHA-256 the release's SHA256SUMS must have. Set but empty is refused too
  if [ -n "${BUNDLE_SUMS_SHA256+set}" ]; then
    printf '%s  SHA256SUMS\n' "$BUNDLE_SUMS_SHA256" > "$TMP/sums.sum"
    plat_sha256_check "$TMP/sums.sum" "$TMP" \
      || fail "$E_SAFETY" checksum-mismatch "$BUNDLE_URL/SHA256SUMS does not have the SHA-256 in BUNDLE_SUMS_SHA256 ($BUNDLE_SUMS_SHA256); nothing installed" "curl -fsSL $BUNDLE_URL/SHA256SUMS" none
  fi
  if ! grep -E "^[0-9a-f]{64} [ *]?$BA\$" "$TMP/SHA256SUMS" > "$TMP/archive.sum"; then
    # the bundle is built per CPU as the patched daemon exists (today linux-amd64 only): no asset = this CPU is not supported yet
    grep -qE " [ *]?standalone-$OSN-[a-z0-9]+[.]tar[.]gz\$" "$TMP/SHA256SUMS" \
      && fail "$E_USAGE" unsupported-arch "the standalone bundle has no $OSN-$ARCH build yet (it lists: $(grep -oE "standalone-$OSN-[a-z0-9]+" "$TMP/SHA256SUMS" | tr '\n' ' ')); nothing installed. Use the app (Path A): https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet" "grep -n unsupported-arch docs/DIRECT-REFERENCE.md" none
    fail "$E_SAFETY" checksum-mismatch "$BUNDLE_URL/SHA256SUMS lists no standalone-$OSN archive; nothing installed" "curl -fsSL $BUNDLE_URL/SHA256SUMS" none
  fi
  step "$E_NETWORK" download-failed "sleep 60 && $BRETRY" none curl -fsSL -o "$TMP/$BA" "$BUNDLE_URL/$BA"
  plat_sha256_check "$TMP/archive.sum" "$TMP" \
    || fail "$E_SAFETY" checksum-mismatch "$BA differs from $BUNDLE_URL/SHA256SUMS; nothing installed" "sleep 60 && $BRETRY" none
  step "$E_OTHER" install-failed "sudo ${KS_P}sh direct/install.sh" none tar -xzf "$TMP/$BA" -C "$B"
  [ -f "$B/SHA256SUMS" ] || fail "$E_SAFETY" checksum-mismatch "$BA has no SHA256SUMS inside; nothing installed" "curl -fsSL $BUNDLE_URL/SHA256SUMS" none
  plat_sha256_check "$B/SHA256SUMS" "$B" \
    || fail "$E_SAFETY" checksum-mismatch "a file in $BA differs from its SHA256SUMS (above); nothing installed" "sleep 60 && $BRETRY" none
else
  # direct-v1: the two Sentinel binaries (direct/SHA256SUMS), plus the three protocol programs, pinned like the Linux app
  mkdir -p "$B/bin"
  if [ "${BUILD:-0}" = 1 ]; then
    [ -n "$CALLER" ] || fail "$E_USAGE" usage "BUILD=1 needs sudo from a normal user" "sudo ${KS_P}BUILD=1 sh direct/install.sh"
    brc=0; run sudo -u "$CALLER" env PATH="$PATH" ARCHES="$ARCH" sh "$HERE/build.sh" >&2 || brc=$?
    case $brc in
      0) ;;
      5) fail "$E_SAFETY" checksum-mismatch "your build's SHA-256 differs from direct/SHA256SUMS with Go 1.27.3; not installed" "sh direct/build.sh" none ;;
      *) fail "$E_OTHER" build-failed "direct/build.sh failed (exit $brc): git, make and Go 1.27.3 are needed" "sh direct/build.sh" none ;;
    esac
    for tool in sentinel-dvpnd sentinel-dvpn; do cp "./dist-build/$tool-linux-$ARCH" "$B/bin/$tool"; done
  else
    step "$E_NETWORK" download-failed "sleep 60 && sudo ${KS_P}sh direct/install.sh" none curl -fsSL -o "$TMP/SHA256SUMS" "$RELEASE_URL/SHA256SUMS"
    for tool in sentinel-dvpnd sentinel-dvpn; do
      step "$E_NETWORK" download-failed "sleep 60 && sudo ${KS_P}sh direct/install.sh" none curl -fsSL -o "$TMP/$tool-linux-$ARCH" "$RELEASE_URL/$tool-linux-$ARCH"
    done
    grep -E " [ *]?sentinel-dvpnd?-linux-$ARCH\$" "$TMP/SHA256SUMS" > "$TMP/bin.sum" || : > "$TMP/bin.sum"
    [ "$(wc -l < "$TMP/bin.sum")" -eq 2 ] && plat_sha256_check "$TMP/bin.sum" "$TMP" \
      || fail "$E_SAFETY" checksum-mismatch "SHA-256 mismatch on the downloaded binaries; not installed" "sudo ${KS_P}BUILD=1 sh direct/install.sh"
    for tool in sentinel-dvpnd sentinel-dvpn; do cp "$TMP/$tool-linux-$ARCH" "$B/bin/$tool"; done
  fi
  [ "$OSN" = linux ] || fail "$E_USAGE" usage "macOS needs the standalone bundle (BUNDLE_URL= or BUNDLE_DIR=): the direct-v1 release is Linux only" "sh direct/install.sh --help" none
  # V2Ray / Xray / Hysteria2: the Linux app's build/deps.lock.json (version, url, sha256 per arch). Kept when already in place
  # with the same pin (PROTO_ROOT/<name>/.pin), so a rerun downloads nothing
  if [ "$ARCH" = amd64 ]; then
    PINS="hysteria2 exe https://github.com/apernet/hysteria/releases/download/app/v2.13.0/hysteria-linux-amd64 907ba8c9693edb104b20582681fb7dc15639d5b64a9cbb616a7b539190a86691
v2ray zip https://github.com/v2fly/v2ray-core/releases/download/v5.53.0/v2ray-linux-64.zip 6bbb8aee65a57d0b12599b4b7c842b3ad0daca4436e661d94015c447cb31b4fa
xray zip https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-linux-64.zip 23cd9af937744d97776ee35ecad4972cf4b2109d1e0fe6be9930467608f7c8ae"
  else
    PINS="hysteria2 exe https://github.com/apernet/hysteria/releases/download/app/v2.13.0/hysteria-linux-arm64 a68a61a84452ca250ce0368202521965ca9cc9d801a404f1dc9008ac6cf677a7
v2ray zip https://github.com/v2fly/v2ray-core/releases/download/v5.53.0/v2ray-linux-arm64-v8a.zip 2bda03a3d6b93122cb418504dc1c9ada10f99ae6be58a1fcc4a5ca1a01e12a30
xray zip https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-linux-arm64-v8a.zip 4d30283ae614e3057f730f67cd088a42be6fdf91f8639d82cb69e48cde80413c"
  fi
  need python3   # unpacks the two zips (python3 -I -m zipfile): no unzip package needed
  printf '%s\n' "$PINS" > "$TMP/pins"
  while read -r pn pk pu ph; do
    case " ${SKIP_PROTOCOLS:-} " in *" $pn "*) continue ;; esac
    mkdir -p "$B/$pn"
    if [ "$(cat "$PROTO_ROOT/$pn/.pin" 2>/dev/null)" = "$ph" ] && [ -x "$PROTO_ROOT/$pn/$pn" ]; then
      echo "$pn: already installed at the pinned SHA-256 $ph" >&2
      cp -R "$PROTO_ROOT/$pn/." "$B/$pn/"
      continue
    fi
    pf=$TMP/$(basename "$pu")
    step "$E_NETWORK" download-failed "sleep 60 && sudo ${KS_P}sh direct/install.sh" none curl -fsSL --retry 3 -m 300 -o "$pf" "$pu"
    echo "$ph  $(basename "$pf")" > "$TMP/$pn.sum"
    plat_sha256_check "$TMP/$pn.sum" "$TMP" \
      || fail "$E_SAFETY" checksum-mismatch "$pu differs from its pinned SHA-256 $ph (the Linux app's pin); nothing installed" "sleep 60 && sudo ${KS_P}sh direct/install.sh" none
    case $pk in
      exe) cp "$pf" "$B/$pn/$pn" ;;
      zip) step "$E_OTHER" install-failed "sudo ${KS_P}sh direct/install.sh" none python3 -I -m zipfile -e "$pf" "$B/$pn"
           [ -f "$B/$pn/$pn" ] || fail "$E_OTHER" install-failed "$(basename "$pf") holds no $pn program" "sudo ${KS_P}sh direct/install.sh" none ;;
    esac
    chmod 755 "$B/$pn/$pn"
    echo "$ph" > "$B/$pn/.pin"
  done < "$TMP/pins"
fi
for tool in sentinel-dvpnd sentinel-dvpn; do
  [ -f "$B/bin/$tool" ] || fail "$E_OTHER" install-failed "the bundle has no bin/$tool" "sudo ${KS_P}sh direct/install.sh" none
done

# ─── 3. protocol programs ───
step "$E_OTHER" install-failed "sudo ${KS_P}sh direct/install.sh" none plat_pkgs "$B"

# ─── 4. the daemon and the CLI ───
for tool in sentinel-dvpnd sentinel-dvpn; do
  step "$E_OTHER" install-failed "sudo ${KS_P}sh direct/install.sh" none plat_install_bin "$B/bin/$tool" "$tool"
done
step "$E_OTHER" install-failed "sudo ${KS_P}sh direct/install.sh" none plat_link_cli
rm -rf "$TMP"; EXIT_EXTRA=""
need jq
step "$E_OTHER" install-failed "sudo ${KS_P}BUILD=1 sh direct/install.sh" none sentinel-dvpn version

# ─── 5. owner address ───
OWNER=${OWNER:-}
if [ -z "$OWNER" ] && [ -n "$CALLER" ]; then
  OWNER=$(sudo -u "$CALLER" sentinel-dvpn key show owner 2>/dev/null | jq -r '.public_key // empty') || OWNER=   # never "null"
  [ -z "$OWNER" ] || instance_owner_check "$OWNER"
  if [ -z "$OWNER" ]; then
    # first run: create the owner (wallet) key for the calling user, a plain file under ~/.sentinel-dvpn/keys
    OWNER=$(run sudo -u "$CALLER" sentinel-dvpn key new owner --unencrypted | jq -r ".public_key // empty") || OWNER=""   # empty -> no-wallet below
    echo "created owner key ~$CALLER/.sentinel-dvpn/keys/owner.json: never print it, never commit it; back it up:" >&2
    echo "  cp ~/.sentinel-dvpn/keys/owner.json /some/safe/place/owner.json && chmod 600 /some/safe/place/owner.json" >&2
  fi
fi
[ -n "$OWNER" ] || fail "$E_OPERATOR" no-wallet "no owner key: run 'sudo sh direct/install.sh' from your normal user (not a root shell), or pass OWNER=<address>" "sudo ${KS_P}sh direct/install.sh"

# ─── 6. daemon instance ───
NEW_INSTANCE=0
if [ ! -f "$CFG" ]; then
  NEW_INSTANCE=1
  step "$E_OTHER" install-failed "sudo sentinel-dvpnd init --instance $INSTANCE --owner $OWNER --plain-key && sudo KILL_SWITCH=${KILL_SWITCH:-off} sh direct/install.sh" none sentinel-dvpnd init --instance "$INSTANCE" --owner "$OWNER" --plain-key
else
  echo "instance $INSTANCE already exists ($CFG); keeping it" >&2
fi

# ─── 7. kill switch ───
KS=${KILL_SWITCH:-}; [ -n "$KS" ] || [ "$NEW_INSTANCE" = 0 ] || KS=off
if [ -n "$KS" ]; then
  step "$E_OTHER" install-failed "sudo KILL_SWITCH=$KS sh direct/install.sh" none plat_sed_i "s/^kill_switch = .*/kill_switch = '$KS'/" "$CFG"
else
  echo "kill switch: kept as it was (KILL_SWITCH=on or KILL_SWITCH=off changes it)" >&2
fi
grep '^kill_switch' "$CFG" >&2

# ─── 8. service (registered every run: a rerun brings its PATH up to date) ───
if [ "${FOREGROUND:-0}" != 1 ]; then
  step "$E_OTHER" install-failed "$(plat_doctor_cmd)" none plat_svc_install
  # Not started here: the daemon refuses to start until the grant exists ("preflight failed: grant").
  # connect.sh opens the grant, then starts it. Restart only if it already runs (config or PATH change).
  if plat_svc_active; then
    step "$E_OTHER" daemon-unavailable "$(plat_svc_log_cmd 20)" none plat_svc_restart
  else
    plat_svc_stop >/dev/null 2>&1 || echo "service sentinel-dvpnd@$INSTANCE was not running" >&2
    plat_svc_reset >/dev/null 2>&1 || echo "service sentinel-dvpnd@$INSTANCE: nothing to reset" >&2
  fi
fi

# ─── 9. socket access ───
[ -z "$CALLER" ] || step "$E_OTHER" install-failed "$(plat_group_add_cmd "$CALLER")" none plat_group_add "$CALLER"

# ─── 10. the daemon's own check: does it find every protocol's programs? ───
WANT=""
for p in $PROTOCOLS; do case " ${SKIP_PROTOCOLS:-} " in *" $p "*) ;; *) WANT="$WANT $p" ;; esac; done
PRC=0; GAPS=$(doctor_gaps $WANT) || PRC=$?
if [ "$PRC" = 2 ]; then
  echo "warning: the daemon's doctor gave no rows; protocol programs were not checked by the daemon (connect.sh checks again)" >&2
elif [ -n "$GAPS" ]; then
  fail "$E_USAGE" protocol-missing "installed, but the daemon cannot run: $(printf '%s' "$GAPS" | tr '\n' ';'). Leave a protocol out with SKIP_PROTOCOLS=\"<names>\"" \
    "sudo ${KS_P}sh direct/install.sh" none
else
  echo "protocols: the daemon finds the programs of:$WANT" >&2
fi

DEVICE=$(device_address)
if [ "${FOREGROUND:-0}" = 1 ]; then NOTE="after connect.sh opened the grant, run in another shell: sudo sentinel-dvpnd run --instance $INSTANCE"; else NOTE="the daemon starts in connect.sh, once the grant exists. No new login needed: the scripts use sudo for the daemon socket until a NEW ssh session, or newgrp sentinel-dvpn, gives you the group"; fi
NOTE="protocols ready:$WANT. kill switch: $(sed -nE "s/^kill_switch *= *['\"]([a-z]+)['\"].*/\1/p" "$CFG"). $NOTE"
summary true install "sh direct/fund-request.sh" "\"note\":\"$(jstr "$NOTE")\",\"owner\":\"$OWNER\",\"device\":\"$DEVICE\",\"instance\":\"$INSTANCE\""
