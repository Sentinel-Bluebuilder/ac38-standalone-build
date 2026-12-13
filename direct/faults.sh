#!/bin/sh
# ─── direct/faults.sh: drive every failure of the direct/ scripts once, check it against DIRECT.md ───
#
#   sh direct/faults.sh            # from the repo root, on an installed box with the daemon running
#
# Each case makes one fault happen, runs one script, and checks its last JSON line:
#   - "code" is the one expected, and it is listed in docs/DIRECT-REFERENCE.md's Path B code table
#   - the exit matches DIRECT.md's exit table (6 only when money is none, else 1)
#   - "money" is one of none/open/unclear/refund, and "moneyNote" is not empty
#   - "next" is not empty, has no <placeholder>, parses as shell, and every command in it exists
#   - the whole line matches its JSON Schema (direct/schema/: failure, preview, or <step>.json)
# Faults come from real conditions where that is safe (no key, bad key mode, not funded, a bogus
# node, a corrupted download, a dummy tunnel interface, the daemon stopped, a bogus RPC URL) and
# otherwise from a PATH shim that returns the upstream error text seen live.
# NO MONEY MOVES: the shim blocks every `sentinel-dvpn client start`, plain or through sudo, and
# answers fund-device's sendTransaction itself. The one live write is the grant-cap check: two
# `grant update-grant` calls (+1 base unit, then back), 2 fees of 5000 lamports.
# IT CHANGES THE BOX: it stops and restarts the daemon (an active session ends), adds and removes a dummy
# dvpn-$INSTANCE interface, and runs install.sh as root (KEYFILE refusals + one same-key reinstall). Run it on
# a test box with no session you need.
# Prints one line per case, then {"ok":…,"step":"faults","pass":N,"fail":M}. Exit 0 all pass, 1 any fail.
set -u
# --help / -h: print this header and exit, before anything runs
for a in "$@"; do case $a in --help|-h) sed -n '2,/^set -/p' "$0" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'
  echo '{"ok":true,"step":"help","next":"sh direct/faults.sh"}'; exit 0 ;; esac; done
cd "$(dirname "$0")/.."
DOC=docs/DIRECT-REFERENCE.md   # the exit and code tables
[ -f "$DOC" ] || { echo "run from the repo root (docs/DIRECT-REFERENCE.md not found)" >&2; exit 3; }
INSTANCE=${INSTANCE:-c1}
OS_NAME=$(uname -s)
# the daemon socket of this OS (plat_paths: Linux /var/lib/…, macOS /Library/Application Support/…)
SOCK=$(INSTANCE=$INSTANCE sh -c '. direct/lib.sh; printf "%s" "$SOCK"' direct/status.sh)
[ -n "$SOCK" ] || { echo "could not read the daemon socket path from direct/lib.sh" >&2; exit 1; }
# helpers that differ per OS (not plat_*: faults.sh does not source lib.sh into its own shell)
fx_sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
fx_shred() { if command -v shred >/dev/null 2>&1; then shred -u "$@"; else rm -P "$@"; fi; }
fx_plat() { INSTANCE=$INSTANCE sh -c ". direct/lib.sh; $1" direct/status.sh; }   # run one plat_* hook
FX=$(mktemp -d)
LOG=${LOG:-faults-$(date -u +%Y%m%dT%H%M%SZ).log}
PASS=0; FAILN=0
REAL_DVPN=$(command -v sentinel-dvpn)
# ─── a --to that holds tDVPN, for the close-all previews ───
# HOLDER=<address>: use it, no lookup. Else two lookups per round, rounds 10/20/40 s apart, the raw RPC reply
# (300 chars) logged on each failure (the same as faults.ps1):
#   1. getTokenLargestAccounts on the mint, then the owner of the largest account (public RPCs often 429 it,
#      and refuse it outright from some cloud IPs);
#   2. the mint's recent transactions: an on-curve owner with a positive tDVPN balance after the transaction.
# Nothing found: one rpc-unavailable line, exit 6 (no case has run, nothing was paid).
RPCU=${RPC_URL:-https://api.devnet.solana.com}
MINT=Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa
jr() { curl -s -m 20 "$RPCU" -H 'content-type: application/json' -d "$1"; }
rpc_miss() { echo "holder lookup ($1) on $RPCU: $(printf '%s' "${2:-(no reply)}" | tr '\n' ' ' | cut -c1-300)" >&2; }
# the run's own keys are never the holder: close-all refuses --to its own owner (its own deposits are often the
# mint's latest transactions). Read through lib.sh, as SOCK is; a key it cannot read is left out of the list.
SELF_ADDRS=""
for sa in owner_address device_address; do   # one at a time: a key that cannot be read ends only its own subshell
  SELF_ADDRS="$SELF_ADDRS $(INSTANCE=$INSTANCE sh -c ". direct/lib.sh; $sa" direct/status.sh 2>/dev/null 3>/dev/null | tail -1)"
done
SELF_ADDRS=$(printf '%s' "$SELF_ADDRS" | tr -s ' ')
[ -n "${SELF_ADDRS# }" ] || echo "could not read this run's own owner/device addresses; the holder lookup may pick them" >&2
not_self() { case " $SELF_ADDRS " in *" $1 "*) echo "holder lookup: skipped $1 (this run's own key)" >&2; return 1 ;; esac; return 0; }
holder_largest() {
  hl_r=$(jr "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getTokenLargestAccounts\",\"params\":[\"$MINT\"]}")
  hl_ta=$(printf '%s' "$hl_r" | jq -r '.result.value[0].address // empty' 2>/dev/null)
  [ -n "$hl_ta" ] || { rpc_miss getTokenLargestAccounts "$hl_r"; return 0; }
  hl_r=$(jr "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getAccountInfo\",\"params\":[\"$hl_ta\",{\"encoding\":\"jsonParsed\"}]}")
  hl_o=$(printf '%s' "$hl_r" | jq -r '.result.value.data.parsed.info.owner // empty' 2>/dev/null)
  [ -n "$hl_o" ] || { rpc_miss getAccountInfo "$hl_r"; return 0; }
  not_self "$hl_o" || return 0
  printf '%s' "$hl_o"
}
holder_recent() {
  hr_r=$(jr "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getSignaturesForAddress\",\"params\":[\"$MINT\",{\"limit\":15}]}")
  hr_sigs=$(printf '%s' "$hr_r" | jq -r '.result[]? | select(.err == null) | .signature' 2>/dev/null)
  [ -n "$hr_sigs" ] || { rpc_miss getSignaturesForAddress "$hr_r"; return 0; }
  for hr_s in $hr_sigs; do
    hr_t=$(jr "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getTransaction\",\"params\":[\"$hr_s\",{\"encoding\":\"json\",\"maxSupportedTransactionVersion\":1}]}")
    printf '%s' "$hr_t" | jq -e '.result' >/dev/null 2>&1 || { rpc_miss getTransaction "$hr_t"; sleep 1; continue; }
    for hr_o in $(printf '%s' "$hr_t" | jq -r --arg m "$MINT" '.result.meta.postTokenBalances[]?
        | select(.mint == $m and .owner != null and ((.uiTokenAmount.amount // "0") | tonumber) > 0) | .owner' 2>/dev/null); do
      not_self "$hr_o" || continue
      python3 -I direct/soltx.py oncurve "$hr_o" || continue
      # it held tDVPN after that transaction; a wallet swept since then has no token account any more
      hr_n=$(jr "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getTokenAccountsByOwner\",\"params\":[\"$hr_o\",{\"mint\":\"$MINT\"},{\"encoding\":\"jsonParsed\"}]}")
      if printf '%s' "$hr_n" | jq -e 'any(.result.value[]?; (.account.data.parsed.info.tokenAmount.amount | tonumber) > 0)' >/dev/null 2>&1; then printf '%s' "$hr_o"; return 0; fi
      rpc_miss "getTokenAccountsByOwner $hr_o: holds no tDVPN now" "$hr_n"
    done
    sleep 1
  done
}
HOLDER_FROM=given
if [ -n "${HOLDER:-}" ]; then
  printf '%s' "$HOLDER" | grep -Eq '^[1-9A-HJ-NP-Za-km-z]{32,44}$' || { echo "HOLDER is not a base58 address: $HOLDER" >&2; exit 3; }
else
  HOLDER=""; HOLDER_FROM="found at run time"
  for hw in 10 20 40 0; do
    HOLDER=$(holder_largest)
    [ -n "$HOLDER" ] || HOLDER=$(holder_recent)
    [ -z "$HOLDER" ] || break
    [ "$hw" = 0 ] || { echo "no tDVPN holder found yet; retrying in $hw s" >&2; sleep "$hw"; }
  done
fi
if [ -z "$HOLDER" ]; then
  echo "cannot find a tDVPN holder on $RPCU for the close-all cases (set HOLDER=<a wallet that holds tDVPN>)" >&2
  echo '{"ok":false,"step":"faults","code":"rpc-unavailable","money":"none","moneyNote":"Nothing was paid.","error":"no tDVPN holder found for the close-all cases","next":"sleep 60 && sh direct/faults.sh"}'
  exit 6
fi
echo "close-all cases use --to $HOLDER ($HOLDER_FROM)" >&2
# a fresh wallet address with no token account, made at run time (openssl ed25519 key, public half only)
NO_TA=$(openssl genpkey -algorithm ed25519 2>/dev/null | openssl pkey -pubout -outform DER 2>/dev/null | tail -c 32 \
  | python3 -I -c 'import string, sys
A = "".join(c for c in string.digits + string.ascii_uppercase + string.ascii_lowercase if c not in "0OIl")
b = sys.stdin.buffer.read(); n = int.from_bytes(b, "big"); s = ""
while n: n, r = divmod(n, 58); s = A[r] + s
print("1" * (len(b) - len(b.lstrip(b"\0"))) + s)')
[ -n "$NO_TA" ] || { echo "could not make a fresh address (openssl/python3)" >&2; exit 1; }
OWNER_KEY=$HOME/.sentinel-dvpn/keys/owner.json

# faults needs a running daemon, and the daemon starts only once a grant exists (a funded owner key, after install).
if [ ! -w "$SOCK" ]; then
  SVC_START=$(INSTANCE=$INSTANCE sh -c '. direct/lib.sh; plat_svc_start_cmd' direct/status.sh 2>/dev/null) || SVC_START=""
  case $SVC_START in sudo\ *) ;; *) echo "could not read this OS's service start command from direct/lib.sh; the next line shows the Linux one" >&2
    SVC_START="sudo sentinel-dvpnd service start --instance $INSTANCE" ;; esac
  echo "the daemon socket $SOCK is not writable by you: start the daemon and log in again (run faults after funding)" >&2
  echo "{\"ok\":false,\"step\":\"faults\",\"code\":\"daemon-unavailable\",\"money\":\"none\",\"moneyNote\":\"Nothing was paid.\",\"error\":\"daemon socket $SOCK not writable; no case has run\",\"next\":\"$SVC_START && sh direct/faults.sh\"}"
  exit 1
fi

# ─── shims ───
mkdir -p "$FX/bin"
cat > "$FX/bin/sentinel-dvpn" <<EOF
#!/bin/sh
case "\$*" in
  *"client start"*)
    if [ -n "\${FX_START_OUT:-}" ]; then printf '%s\n' "\$FX_START_OUT"; exit 0; fi
    printf '%b\n' "\${FX_START_ERR:-error: faults shim: client start blocked}" >&2; exit 1 ;;
esac
if [ -n "\${FX_HANG_MATCH:-}" ]; then
  case "\$*" in *\$FX_HANG_MATCH*) : > "$FX/hanging"; sleep 30; exit 1 ;; esac
fi
if [ -n "\${FX_SEQ_MATCH:-}" ]; then   # the same command twice: FX_SEQ_OUT1 the first time, FX_SEQ_OUT2 after
  case "\$*" in *\$FX_SEQ_MATCH*)
    n=\$(cat "$FX/seq" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$FX/seq"
    if [ "\$n" = 1 ]; then printf '%s\n' "\$FX_SEQ_OUT1"; else printf '%s\n' "\$FX_SEQ_OUT2"; fi; exit 0 ;;
  esac
fi
if [ -n "\${FX_APPROVE_ERR:-}" ]; then
  case "\$*" in *"wallet approve-delegate"*) printf '%b\n' "\$FX_APPROVE_ERR" >&2; exit 1 ;; esac
fi
if [ -n "\${FX_MATCH2:-}" ]; then
  case "\$*" in *\$FX_MATCH2*) printf '%s\n' "\$FX_OUT2"; exit 0 ;; esac
fi
if [ -n "\${FX_MATCH:-}" ]; then
  case "\$*" in *\$FX_MATCH*)
    if [ -n "\${FX_OUT:-}" ]; then printf '%s\n' "\$FX_OUT"; exit 0; fi
    printf '%b\n' "\$FX_ERR" >&2; exit 1 ;;
  esac
fi
exec $REAL_DVPN "\$@"
EOF
cat > "$FX/bin/sudo" <<'EOF'
#!/bin/sh
case "$*" in *"sentinel-dvpn client start"*) echo "error: faults shim: client start blocked" >&2; exit 1 ;; esac
if [ -n "${FX_SUDO_MATCH:-}" ]; then
  case "$*" in *$FX_SUDO_MATCH*) printf '%s\n' "$FX_SUDO_OUT"; echo 'error: doctor: preflight failed: grant' >&2; exit 1 ;; esac
fi
if [ -n "${FX_MATCH:-}" ]; then
  case "$*" in *$FX_MATCH*) printf '%b\n' "$FX_ERR" >&2; exit 1 ;; esac
fi
exec /usr/bin/sudo "$@"
EOF
cat > "$FX/bin/curl" <<'EOF'
#!/bin/sh
for a in "$@"; do
  case $a in
    *sendTransaction*) [ -z "${FX_CURL_SEND_LOST:-}" ] || { : > "${FX_CURL_SEND_LOST}"; exit 28; }   # curl's timeout, no body
                       [ -n "${FX_CURL_SEND:-}" ] && { printf '%s\n' "$FX_CURL_SEND"; exit 0; }
                       echo '{"error":{"code":-32002,"message":"faults shim: send blocked"}}'; exit 0 ;;
    *getTokenAccountsByOwner*) [ -n "${FX_CURL_TACCTS:-}" ] && { printf '%s\n' "$FX_CURL_TACCTS"; exit 0; } ;;
    *getSignatureStatuses*) [ -n "${FX_CURL_STATUS:-}" ] && { printf '%s\n' "$FX_CURL_STATUS"; exit 0; } ;;
    *getMinimumBalanceForRentExemption*) [ -n "${FX_CURL_RENT:-}" ] && { printf '%s\n' "$FX_CURL_RENT"; exit 0; } ;;
    *getMultipleAccounts*) [ -n "${FX_CURL_ACCTS:-}" ] && { printf '%s\n' "$FX_CURL_ACCTS"; exit 0; } ;;
    *api.ipify.org*|*ifconfig.me*) [ -n "${FX_IPIFY:-}" ] && { printf '%s\n' "$FX_IPIFY"; exit 0; }   # both IP echoes: an error page, not an IP
      [ -z "${FX_IPIFY_SEQ:-}" ] || { "$(dirname "$0")/fx-next" ipify "$FX_IPIFY_SEQ"; exit 0; } ;;
  esac
done
exec /usr/bin/curl "$@"
EOF
# the rent read every preview makes (S32): fixed answers, so the cases below do not depend on the network's numbers
RENT_G=847175; RENT_C=1099525; RENT_U=630875
export FX_CURL_RENT="[{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":$RENT_C},{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":$RENT_G},{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":$RENT_U}]"
REAL_PS=$(command -v ps)
cat > "$FX/bin/ps" <<EOF
#!/bin/sh
[ -z "\${FX_PS:-}" ] || { printf '%s\n' "\$FX_PS"; exit 0; }
exec $REAL_PS "\$@"
EOF
cat > "$FX/bin/uname" <<'EOF'
#!/bin/sh
[ "${1:-}" = -m ] && [ -n "${FX_ARCH:-}" ] && { echo "$FX_ARCH"; exit 0; }
[ "${1:-}" = -s ] && [ -n "${FX_OS:-}" ] && { echo "$FX_OS"; exit 0; }
exec /usr/bin/uname "$@"
EOF
# python3 shim (W30): FX_TAMPER=1 flips one bit of the transfer amount in the message soltx.py just built, so the
# pre-sign check must catch it (args: -I soltx.py <keyfile> <signer> <blockhash> <work dir> ...)
cat > "$FX/bin/python3" <<'EOF'
#!/bin/sh
/usr/bin/python3 "$@"; rc=$?
if [ -n "${FX_TAMPER:-}" ] && [ "$rc" = 0 ]; then
  case ${2:-}:${3:-} in
    *soltx.py:check|*soltx.py:pubkey|*soltx.py:oncurve) ;;
    *soltx.py:*) [ -f "$6/msg.bin" ] && /usr/bin/python3 -I -c 'import sys; p = sys.argv[1]; b = bytearray(open(p, "rb").read()); b[-8] ^= 1; open(p, "wb").write(b)' "$6/msg.bin" ;;
  esac
fi
exit $rc
EOF
# fx-next <counter> "<w1> <w2> …": the next word at each call in one case, then the last one again
cat > "$FX/bin/fx-next" <<'EOF'
#!/bin/sh
c=$(dirname "$0")/../$1-n; n=$(cat "$c" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$c"
set -- $2
[ "$n" -le "$#" ] || n=$#
shift $((n - 1)); echo "$1"
EOF
# FX_IFACE="<name> …": the interface the system says public traffic uses, one word per read (real = ask the system,
# none = the route cannot be read). Linux asks `ip route get <ip>`, macOS `route -n get <ip>`.
REAL_IP=$(command -v ip) || REAL_IP=""
[ -z "$REAL_IP" ] || cat > "$FX/bin/ip" <<EOF
#!/bin/sh
case "\$*" in "route get "*) if [ -n "\${FX_IFACE:-}" ]; then
  w=\$("$FX/bin/fx-next" iface "\$FX_IFACE")
  case \$w in real) ;; none) echo 'RTNETLINK answers: Network is unreachable' >&2; exit 2 ;; *) echo "\$3 dev \$w uid 0"; exit 0 ;; esac
fi ;; esac
exec $REAL_IP "\$@"
EOF
REAL_ROUTE=$(command -v route) || REAL_ROUTE=""
[ -z "$REAL_ROUTE" ] || cat > "$FX/bin/route" <<EOF
#!/bin/sh
case "\$*" in "-n get default") ;; "-n get 1.1.1.1") if [ -n "\${FX_IFACE:-}" ]; then
  w=\$("$FX/bin/fx-next" iface "\$FX_IFACE")
  case \$w in real) ;; none) echo 'route: writing to routing socket: not in table' >&2; exit 1 ;; *) echo "  interface: \$w"; exit 0 ;; esac
fi ;; esac
exec $REAL_ROUTE "\$@"
EOF
chmod +x "$FX/bin/"*
fx_reset() { rm -f "$FX/ipify-n" "$FX/iface-n"; }   # each case starts its word lists from the first word
mkdir -p "$FX/nojq"
for f in /usr/bin/* /usr/local/bin/* /bin/*; do
  b=$(basename "$f"); [ "$b" = jq ] || [ -e "$FX/nojq/$b" ] || ln -s "$f" "$FX/nojq/$b"
done

# ─── DIRECT.md lookups ───
doc_exit() { # doc_exit <code> <money>: the exit the exit table gives (3 and 6 hold only with money none, else 1)
  for n in 3 4 5 6; do
    if grep -E "^\| $n \|" "$DOC" | grep -q "\`$1\`"; then
      if { [ "$n" = 6 ] || [ "$n" = 3 ]; } && [ "$2" != none ]; then echo 1; else echo "$n"; fi
      return
    fi
  done
  # not in the exit table: the code table's own "exit N" for it (e.g. unsupported-arch), else 1
  dx_n=$(grep -E "^\| \`$1\` \|" "$DOC" | grep -oE 'exit [0-9]' | head -1 | cut -c6)
  echo "${dx_n:-1}"
}
doc_code() { # the code is listed in the Path B code table
  awk '/^\| Path B `code` \|/{t=1; next} t && /^$/{exit} t' "$DOC" | grep -q "\`$1\`"
}
runnable() { # runnable <next>
  n=$1
  [ -n "$n" ] || return 1
  case $n in *'<'*|*'>'*) return 1 ;; esac
  sh -n -c "$n" 2>/dev/null || return 1
  printf '%s\n' "$n" | awk '{ gsub(/&&|;/, "\n"); print }' | {   # awk, not sed "\n" (GNU only)
    ok=0
    while read -r seg; do
      # shellcheck disable=SC2086
      set -- $seg
      while [ $# -gt 0 ]; do
        case $1 in
          env) shift; while [ "${1:-}" = -u ]; do shift 2; done ;;
          *=*) shift ;;
          *) break ;;
        esac
      done
      [ $# -gt 0 ] || continue
      case $1 in
        sh) [ -f "${2:-}" ] || ok=1 ;;
        sudo) shift; while case ${1:-} in *=*) true ;; *) false ;; esac; do shift; done
              [ "${1:-}" = sh ] && { [ -f "${2:-}" ] || ok=1; } || command -v "${1:-x}" >/dev/null 2>&1 || ok=1 ;;
        *) command -v "$1" >/dev/null 2>&1 || ok=1 ;;
      esac
    done
    exit $ok
  }
}

# ─── checker ───
# check <case> <want code> <rc> <last json line>
check() {
  name=$1; want=$2; rc=$3; j=$4
  code=$(printf '%s' "$j" | jq -r '.code // empty' 2>/dev/null)
  money=$(printf '%s' "$j" | jq -r '.money // empty' 2>/dev/null)
  note=$(printf '%s' "$j" | jq -r '.moneyNote // empty' 2>/dev/null)
  next=$(printf '%s' "$j" | jq -r '.next // empty' 2>/dev/null)
  why=""
  [ "$code" = "$want" ] || why="$why code=$code(want $want);"
  doc_code "$code" || why="$why code not in DIRECT.md table;"
  dx=$(doc_exit "$code" "$money")
  [ "$rc" = "$dx" ] || why="$why exit=$rc(DIRECT.md says $dx);"
  case $money in none|open|unclear|refund) ;; *) why="$why money=$money;" ;; esac
  [ -n "$note" ] || why="$why no moneyNote;"
  runnable "$next" || why="$why next not runnable: $next;"
  sv=$(python3 -I direct/schema/validate.py "$j" 2>&1) || why="$why schema: $sv;"
  if [ -z "$why" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL:$why"; fi
  printf '%-22s code=%-20s exit=%s money=%-7s next=%s | %s\n' "$name" "$code" "$rc" "$money" "$next" "$v" | tee -a "$LOG"
}
# fx <case> <want code> [VAR=value ...] <command ...>: run with the shims, check the last JSON line
fx() {
  name=$1; want=$2; shift 2
  fx_reset; out=$(env PATH="$FX/bin:$PATH" "$@" 2>"$FX/$name.err" </dev/null); rc=$?
  check "$name" "$want" "$rc" "$(printf '%s\n' "$out" | tail -1)"
}
# ok_case <case> <want exit> <stderr must contain> [VAR=value ...] <command ...>: a case that must not fail
ok_case() {
  name=$1; wx=$2; grepfor=$3; shift 3
  fx_reset; out=$(env PATH="$FX/bin:$PATH" "$@" 2>"$FX/$name.err" </dev/null); rc=$?
  why=""
  [ "$rc" = "$wx" ] || why="$why exit=$rc(want $wx);"
  [ -z "$grepfor" ] || grep -q "$grepfor" "$FX/$name.err" || why="$why stderr lacks '$grepfor';"
  last=$(printf '%s\n' "$out" | tail -1)
  sv=$(python3 -I direct/schema/validate.py "$last" 2>&1) || why="$why schema: $sv;"   # --help too: text, then a help JSON line
  case $name in help*) [ "$(printf '%s' "$last" | jq -r .step 2>/dev/null)" = help ] || why="$why last line is not the help JSON;" ;; esac
  if [ -z "$why" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL:$why"; fi
  printf '%-22s exit=%s last=%s | %s\n' "$name" "$rc" "$(printf '%s\n' "$out" | tail -1 | cut -c1-120)" "$v" | tee -a "$LOG"
}
# sj <case> <jq test> [VAR=value ...] <command ...>: a look-only answer (exit 0) that passes its schema and the jq test
sj() {
  name=$1; test=$2; shift 2
  fx_reset; out=$(env PATH="$FX/bin:$PATH" "$@" 2>"$FX/$name.err" </dev/null); rc=$?
  last=$(printf '%s\n' "$out" | tail -1); why=""
  [ "$rc" = 0 ] || why="$why exit=$rc(want 0);"
  sv=$(python3 -I direct/schema/validate.py "$last" 2>&1) || why="$why schema: $sv;"
  printf '%s' "$last" | jq -e "$test" >/dev/null 2>&1 || why="$why jq test failed: $test;"
  if [ -z "$why" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL:$why"; fi
  printf '%-22s exit=%s last=%s | %s\n' "$name" "$rc" "$(printf '%s' "$last" | cut -c1-120)" "$v" | tee -a "$LOG"
}
# pv <case> <jq test> [VAR=value ...] <command ...>: a preview (exit 2) that passes preview.json and the
# jq test on its payees, feeLamports and rentLamports (S6: every preview names who gets paid)
pv() {
  name=$1; test=$2; shift 2
  fx_reset; out=$(env PATH="$FX/bin:$PATH" "$@" 2>"$FX/$name.err" </dev/null); rc=$?
  last=$(printf '%s\n' "$out" | tail -1); why=""
  [ "$rc" = 2 ] || why="$why exit=$rc(want 2);"
  sv=$(python3 -I direct/schema/validate.py "$last" 2>&1) || why="$why schema: $sv;"
  [ "$(printf '%s' "$last" | jq -r --arg h "$HOLDER" "$test" 2>/dev/null)" = true ] || why="$why payees fail: $test;"
  if [ -z "$why" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL:$why"; fi
  printf '%-22s exit=%s payees=%s fee=%s rent=%s | %s\n' "$name" "$rc" \
    "$(printf '%s' "$last" | jq -c '[.payees[]? | [.role, .payer, .baseUnits, .lamports]]' 2>/dev/null | cut -c1-120)" \
    "$(printf '%s' "$last" | jq -r '.feeLamports // "-"' 2>/dev/null)" "$(printf '%s' "$last" | jq -r '.rentLamports // "-"' 2>/dev/null)" "$v" | tee -a "$LOG"
}
# cl <case> <want code> <money in> <error text>: classify alone (every program-error row)
cl() {
  name=$1; want=$2; m=$3; e=$4
  out=$(sh -c 'e=$1; m=$2; set --; . direct/lib.sh; STEP=classify; classify "$e" "$m"' direct/connect.sh "$e" "$m" 2>/dev/null); rc=$?
  check "$name" "$want" "$rc" "$(printf '%s\n' "$out" | tail -1)"
}

E429='error: searching accounts: (*jsonrpc.RPCError)(0x30)({\n Code: (int) 429,\n Message: (string) (len=31) "Connection rate limits exceeded",\n Data: (interface {}) <nil>\n})'
EREFUSED='error: fetching config: rpc call getAccountInfo() on http://127.0.0.1:9: Post "http://127.0.0.1:9": dial tcp 127.0.0.1:9: connect: connection refused'
ESOCK='error: calling daemon: dial unix /var/lib/sentinel-dvpn/c1/daemon.sock: connect: no such file or directory'
# the cheapest live node that lists ONLY wireguard (a multi-protocol node picks its own protocol: connect.sh avoids it)
NODE_OK=$($REAL_DVPN node search --service wireguard --live 2>/dev/null | jq -r '[.[] | select((.value.protocols // 0) as $m | $m > 0 and (pow(2; ($m | log2 | round)) == $m))]
  | sort_by(.value.channel_price_per_gb) | .[0].address // empty')

# this device's address: a channel record is only reused when this key signs its vouchers
DEV_ADDR=$(/usr/bin/sudo sentinel-dvpnd key show operator --instance "$INSTANCE" | jq -r '.public_key // empty')
[ -n "$DEV_ADDR" ] || { echo "could not read the device address of instance $INSTANCE" >&2; exit 1; }

echo "faults.sh $(date -u +%FT%TZ) on $(hostname -s); node $NODE_OK" | tee "$LOG"

# ─── usage ───
fx  usage-sol            usage        sh direct/fund-device.sh --sol abc
pv  fund-device-carry  '.next | contains("ESCROW=5000000 ") and contains("PROTOCOL=v2ray ") and contains("fund-device.sh --sol 0.001 --yes")' ESCROW=5000000 PROTOCOL=v2ray sh direct/fund-device.sh --sol 0.001
fx  usage-cli            usage        FX_MATCH='program params' FX_ERR='error: unknown flag: --bogus' sh direct/refund.sh
ok_case help             0 ''         sh direct/refund.sh --help
ok_case help-faults      0 ''         sh direct/faults.sh --help   # prints help; must not run the suite
ok_case help-build       0 ''         sh direct/build.sh --help    # prints help; must not build
ok_case help-install     0 ''         sh direct/install.sh --help  # as a user: help, not needs-root
ok_case help-connect     0 ''         sh direct/connect.sh --help
ok_case help-close-all   0 ''         sh direct/close-all.sh --help
fx  usage-instance       usage        INSTANCE='c1;x' sh direct/connect.sh
fx  unsupported-os       unsupported-os FX_OS=FreeBSD sh direct/connect.sh   # Path B is Linux + macOS: the app's next
fx  build-unsupported-os unsupported-os FX_OS=Darwin sh direct/build.sh      # refused before anything is cloned or built
ok_case help-on-darwin   0 ''         FX_OS=Darwin sh direct/install.sh --help   # help still works on another OS
# parse: every script parses under bash -n and bash --posix -n (a uname shim cannot catch a parse error), and has
# no `$(case` (bash 3.2, macOS /bin/sh, cannot parse a bare `pattern)` inside $( ); bash 5 here accepts it)
why=""; nparse=0
for f in direct/*.sh direct/macos/*.sh install.sh; do
  if [ ! -f "$f" ]; then echo "parse-all: $f is not in this checkout (the build-repo mirror has no top-level install.sh)" >&2; continue; fi
  nparse=$((nparse + 1))
  bash -n "$f" 2>/dev/null || why="$why $f:bash-n;"
  bash --posix -n "$f" 2>/dev/null || why="$why $f:posix-n;"
  bad=$(grep -nE '^[^#]*[$][(]case .* in ' "$f" | cut -d: -f1 | tr '\n' ' ')   # code lines only, not comments
  [ -z "$bad" ] || why="$why $f:\$(case at line $bad;"
done
if [ -z "$why" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL:$why"; fi
printf '%-22s %s | %s\n' parse-all "bash -n + bash --posix -n + no \$(case, $nparse files" "$v" | tee -a "$LOG"
# INSTANCE you set is kept in next (an instance with no device key: no-device, next = install with INSTANCE=)
out=$(env PATH="$FX/bin:$PATH" INSTANCE=fxzz sh direct/fund-request.sh 2>"$FX/instance-carry.err" </dev/null); rc=$?
check instance-carry     no-device "$rc" "$(printf '%s\n' "$out" | tail -1)"
case $(printf '%s\n' "$out" | tail -1 | jq -r .next 2>/dev/null) in
  *INSTANCE=fxzz*) ;;
  *) FAILN=$((FAILN + 1)); echo "instance-carry-next    next drops INSTANCE=fxzz: $(printf '%s\n' "$out" | tail -1 | cut -c1-160) | FAIL" | tee -a "$LOG" ;;
esac
fx  needs-root           needs-root   sh direct/install.sh
fx  tool-missing         tool-missing PATH="$FX/nojq" sh direct/disconnect.sh

# ─── keys ───
mkdir -p "$FX/nohome"
fx  no-key               no-wallet    HOME="$FX/nohome" sh direct/fund-request.sh
fx  no-device            no-device    FX_MATCH='sentinel-dvpnd key show' FX_ERR='error: key "operator" not found' sh direct/fund-request.sh
nk=$(env PATH="$FX/bin:$PATH" HOME="$FX/nohome" sh direct/connect.sh 2>/dev/null </dev/null | tail -1 | jq -r .next 2>/dev/null)
case $nk in   # no-wallet: next imports the key file you have (install.sh KEYFILE=), it does not make a new key
  *KEYFILE=*install.sh*) PASS=$((PASS + 1)); echo "no-key-next            next=$nk | PASS" | tee -a "$LOG" ;;
  *) FAILN=$((FAILN + 1)); echo "no-key-next            next is not a KEYFILE= install: $nk | FAIL" | tee -a "$LOG" ;;
esac
fx  keyfile-missing     keyfile-missing OWNER_KEYFILE="$FX/none.json" sh direct/fund-request.sh
fx  keyfile-missing-kf   keyfile-missing KEYFILE="$FX/none.json" sh direct/connect.sh
chmod 644 "$OWNER_KEY"
ok_case key-mode-644     0 'readable by other users' MIN_DVPN=0 MIN_OWNER_SOL=1 MIN_DEVICE_SOL=1 sh direct/fund-request.sh
pv  key-644-warnings '(.warnings | length) == 1 and (.warnings[0] | contains("chmod 600"))'     sh direct/connect.sh
fx  insecure-key         insecure-key sh direct/connect.sh --yes
fx  insecure-key-fund    insecure-key sh direct/fund-device.sh --sol 0.001 --yes
chmod 600 "$OWNER_KEY"

# ─── funding ───
fx  unfunded-dvpn        not-funded   MIN_DVPN=999000000000 sh direct/fund-request.sh
# fund-request's minimum = the deposit in connect's preview for the same settings (unset first: this run's own ESCROW)
BIG='{"value":{"allowance":900000000000000}}'
UNSET="-u NODE -u MAX_PRICE -u ESCROW -u ALLOWANCE -u UNITS -u PROTOCOL -u MIN_DVPN -u WANT_DVPN"
frmin() { grep -oE 'minimum [0-9]+ base units' "$FX/$1.err" | tail -1 | cut -d' ' -f2; }
frsay() { # frsay <case> <got> <want> [note]
  if [ -n "$3" ] && [ "$2" = "$3" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v=FAIL; fi
  printf '%-22s minimum=%s connect deposit=%s %s | %s\n' "$1" "$2" "$3" "${4:-}" "$v" | tee -a "$LOG"
}
frdep() { # frdep [VAR=value ...]: the deposit connect previews (a new channel, a big grant)
  # shellcheck disable=SC2086
  env $UNSET PATH="$FX/bin:$PATH" FX_MATCH='grant show' FX_OUT="$BIG" FX_MATCH2='channel search' FX_OUT2='[]' "$@" sh direct/connect.sh 2>"$FX/frdep.err" </dev/null \
    | tail -1 | jq -r '.payees[]? | select(.role == "deposit") | .baseUnits' 2>/dev/null
}
fr() { # fr <case> [VAR=value ...]: both scripts with the same settings
  fr_n=$1; shift
  # shellcheck disable=SC2086
  fr_o=$(env $UNSET PATH="$FX/bin:$PATH" "$@" sh direct/fund-request.sh 2>"$FX/$fr_n.err" </dev/null | tail -1)
  frsay "$fr_n" "$(frmin "$fr_n")" "$(frdep "$@")"
}
P_OK=$($REAL_DVPN node show "$NODE_OK" | jq -r .value.channel_price_per_gb)
# shellcheck disable=SC2086
env $UNSET PATH="$FX/bin:$PATH" MAX_PRICE=500 FX_MATCH='node search' \
  FX_OUT="[{\"address\":\"$NO_TA\",\"value\":{\"channel_price_per_gb\":2000,\"protocols\":63}},{\"address\":\"$NODE_OK\",\"value\":{\"channel_price_per_gb\":$P_OK,\"protocols\":1}}]" \
  sh direct/fund-request.sh >/dev/null 2>"$FX/fundreq-min-single.err" </dev/null || echo "fundreq-min-single: exit $?" >&2
frsay fundreq-min-single "$(frmin fundreq-min-single)" "$P_OK" "(not the multi-protocol node at 2000)"
fr  fundreq-min-is-pick
fr  fundreq-min-escrow   ESCROW=5000000
case $(printf '%s' "$fr_o" | jq -r .next) in *"ESCROW=5000000 "*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: $(printf '%s' "$fr_o" | cut -c1-200)" ;; esac
printf '%-22s next keeps ESCROW | %s\n' fundreq-next-settings "$v" | tee -a "$LOG"
fr  fundreq-min-units    UNITS=2
fr  fundreq-min-allow    ALLOWANCE=2000000000
fr  fundreq-min-protocol PROTOCOL=v2ray
FR_N=""   # the dearest live node that gives a preview: its price is not just the default pick's
for n in $($REAL_DVPN node search --service wireguard --live 2>/dev/null | jq -r 'sort_by(-.value.channel_price_per_gb) | .[:4][] | "\(.address):\(.value.channel_price_per_gb)"'); do
  FR_P=$(awk -v b="${n#*:}" 'BEGIN { printf "%.6f", b / 1000000 }')
  [ -z "$(frdep NODE="${n%%:*}" MAX_PRICE="$FR_P")" ] || { FR_N=${n%%:*}; break; }
done
fr  fundreq-min-node     NODE="$FR_N" MAX_PRICE="$FR_P"
# a grant with 1 tDVPN left, a deposit of 50, a raise of 2 asked: the next must raise the cap to 50, not to 3
fx  raise-cap-short      spending-limit NODE="$NODE_OK" MAX_PRICE=500 ESCROW=50000000 ALLOWANCE=2000000 \
    FX_MATCH='grant show' FX_OUT='{"value":{"allowance":1000000}}' FX_MATCH2='channel search' FX_OUT2='[]' sh direct/connect.sh
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
case $nx in *"--allowance 50000000 "*"--amount-base-units 50000000 "*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$nx" ;; esac
printf '%-22s the raised cap covers the deposit | %s\n' raise-cap-covers "$v" | tee -a "$LOG"
fx  fundreq-max-price-bad usage       MAX_PRICE=abc sh direct/fund-request.sh
# G1: less than a whole deposit but at least the node's first 100 MB: next checks again with that smaller ESCROW
G1_BLK=$(( (P_OK + 9) / 10 )); G1_MID=$(( G1_BLK + (P_OK - G1_BLK) / 2 ))
g1() { # g1 <case> <owner tDVPN base units> <next must contain> [VAR=value ...]
  g1_n=$1; g1_b=$2; g1_w=$3; shift 3
  fx "$g1_n" not-funded env $UNSET NODE="$NODE_OK" MAX_PRICE=500 FX_MATCH='wallet balance' FX_OUT="{\"dvpn_base_units\":$g1_b,\"lamports\":900000000}" "$@" sh direct/fund-request.sh
  g1_x=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
  case $g1_x in *"$g1_w"*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$g1_x" ;; esac
  printf '%-22s next has %s | %s\n' "$g1_n-next" "$g1_w" "$v" | tee -a "$LOG"
}
g1  fundreq-small-first  "$G1_MID"   "ESCROW=$G1_BLK "
case $g1_x in *"NODE=$NODE_OK "*"sh direct/fund-request.sh") PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$g1_x" ;; esac
printf '%-22s keeps NODE, no --wait | %s\n' fundreq-small-first-rest "$v" | tee -a "$LOG"
# S36: the same on a new install: the device has 0 SOL and the owner can cover it: small deposit, then fund-device
G1_DEV=$(fx_plat 'device_address' 2>/dev/null) || G1_DEV=""
[ -n "$G1_DEV" ] || echo "fundreq-small-nosol: the device address could not be read; the case will fail" >&2
g1  fundreq-small-nosol  "$G1_MID"   "ESCROW=$G1_BLK " FX_MATCH2="wallet balance --owner ${G1_DEV:-unread}" FX_OUT2='{"dvpn_base_units":0,"lamports":0}'
g1  fundreq-small-chain  "$G1_MID"   "sh direct/fund-device.sh --sol 0.02 --yes" ESCROW="$G1_BLK" FX_MATCH2="wallet balance --owner ${G1_DEV:-unread}" FX_OUT2='{"dvpn_base_units":0,"lamports":0}'
g1  fundreq-nosol-poor   "$G1_MID"   "--wait" FX_OUT="{\"dvpn_base_units\":$G1_MID,\"lamports\":6000000}" FX_MATCH2="wallet balance --owner ${G1_DEV:-unread}" FX_OUT2='{"dvpn_base_units":0,"lamports":0}'
g1  fundreq-below-block  "$((G1_BLK - 1))" "--wait"
g1  fundreq-small-min    "$G1_MID"   "--wait" MIN_DVPN="$P_OK"
g1  fundreq-small-escrow "$G1_BLK"   "ESCROW=$P_OK " ESCROW="$P_OK"
fx  fundreq-search-429   rpc-busy     FX_MATCH='node search' FX_ERR="$E429" sh direct/fund-request.sh   # a failed read is never not-funded
fx  fundreq-balance-down rpc-unavailable FX_MATCH='wallet balance' FX_ERR='error: dial tcp: connection refused' sh direct/fund-request.sh
fx  unfunded-sol         not-funded   sh direct/fund-device.sh --sol 1 --yes
fx  device-sol           device-sol   FX_START_ERR='error: Transaction simulation failed: InvalidAccountForFee' sh direct/connect.sh --yes

# ─── daemon ───
fx  daemon-socket        daemon-unavailable FX_MATCH='client sessions' FX_ERR="$ESOCK" sh direct/disconnect.sh
fx  status-socket        daemon-unavailable FX_MATCH='client sessions' FX_ERR="$ESOCK" sh direct/status.sh   # look-only: a coded line, never "not connected"
fx_plat plat_svc_stop >/dev/null 2>&1 || echo "plat_svc_stop failed: the daemon-down cases below show it" >&2
fx  status-daemon-down   daemon-unavailable sh direct/status.sh   # the daemon is stopped: it cannot say "not connected"
ok_case daemon-down-disc 0 'no active session' sh direct/disconnect.sh
ok_case daemon-down-refd 0 ''         FX_MATCH='search --owner' FX_OUT='[]' sh direct/refund.sh   # no channels, no user balance: the case is the daemon, not the clock
fx_plat plat_svc_start >/dev/null 2>&1 || echo "plat_svc_start failed: waiting for the socket anyway" >&2
i=0; while [ $i -lt 30 ] && [ ! -S "$SOCK" ]; do sleep 1; i=$((i + 1)); done

# ─── RPC ───
fx  rpc-429-read         rpc-busy     FX_MATCH='program params' FX_ERR="$E429" sh direct/refund.sh
fx  rpc-429-start        rpc-busy     FX_START_ERR="$E429" sh direct/connect.sh --yes
# node-unreachable: the deposit opened, then the node's /v1/sessions timed out. The channel lookup before the
# start finds none (a new channel), the one after finds it open: money open, next refund.sh. Not confirmed: unclear.
ESILENT='error: calling daemon: rpc error: code = FailedPrecondition desc = failed precondition: opening session: Post "https://192.0.2.1:8447/v1/sessions": performing request: context deadline exceeded (Client.Timeout exceeded while awaiting headers)'
for nu in "node-unreachable node-unreachable open [{\"address\":\"FaultsShimChannel\",\"value\":{\"status\":0,\"voucher_signer\":\"$DEV_ADDR\"}}]" \
          "node-silent-other-device rpc-unavailable unclear [{\"address\":\"FaultsOldChannel\",\"value\":{\"status\":0,\"voucher_signer\":\"FaultsOldDevice\"}}]" \
          "node-silent-no-channel rpc-unavailable unclear []"; do
  set -f; set -- $nu; set +f
  rm -f "$FX/seq"
  out=$(env PATH="$FX/bin:$PATH" FX_SEQ_MATCH='channel search' FX_SEQ_OUT1='[]' FX_SEQ_OUT2="$4" FX_START_ERR="$ESILENT" \
    sh direct/connect.sh --yes 2>"$FX/$1.err" </dev/null); rc=$?
  j=$(printf '%s\n' "$out" | tail -1)
  check "$1" "$2" "$rc" "$j"
  m=$(printf '%s' "$j" | jq -r '.money // empty' 2>/dev/null); nx=$(printf '%s' "$j" | jq -r '.next // empty' 2>/dev/null)
  if [ "$m" = "$3" ] && { [ "$1" != node-unreachable ] || [ "$nx" = "sh direct/refund.sh" ]; }; then PASS=$((PASS + 1)); v=PASS
  else FAILN=$((FAILN + 1)); v="FAIL: money=$m (want $3) next=$nx"; fi
  printf '%-22s money=%s next=%s | %s\n' "$1-money" "$m" "$nx" "$v" | tee -a "$LOG"
done
set --
rm -f "$FX/seq"
# W77: the daemon's "escrow below node minimum" → its own code, money none, and no node route left behind
fx  escrow-below-min     escrow-below-minimum FX_START_ERR='error: opening channel: channel escrow below node minimum' sh direct/connect.sh --yes
RT=${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct/routes-$INSTANCE
if [ ! -f "$RT" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $RT still lists $(tr '\n' ' ' < "$RT")"; fi
printf '%-22s %s | %s\n' escrow-min-routes "routes file after the failed start: $([ -f "$RT" ] && echo present || echo removed)" "$v" | tee -a "$LOG"
fx  rpc-refused          rpc-unavailable FX_MATCH='program params' FX_ERR="$EREFUSED" sh direct/refund.sh
fx  rpc-bogus-url        rpc-unavailable RPC_URL=http://127.0.0.1:9 sh direct/fund-device.sh --sol 0.001
fx  rpc-429-send         rpc-busy     FX_CURL_SEND='{"error":{"code":429,"message":"Too Many Requests"}}' sh direct/fund-device.sh --sol 0.001 --yes
fx  send-refused         unknown      FX_CURL_SEND='{"error":{"code":-32002,"message":"Transaction simulation failed"}}' sh direct/fund-device.sh --sol 0.001 --yes
fx  tx-mismatch          tx-mismatch FX_TAMPER=1 sh direct/fund-device.sh --sol 0.001 --yes   # W30: caught before signing
# W30 offline: soltx.py check passes the message it built and refuses one amount or recipient off (sol and token)
(umask 077; python3 -I -c 'import json, os; print(json.dumps(list(os.urandom(64))))' > "$FX/w30.json"); mkdir -p "$FX/w30"
W30S=$(python3 -I direct/soltx.py pubkey "$FX/w30.json"); BH=11111111111111111111111111111111
T22=TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb; MNT=Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa
w30() { # w30 <case> <kind> <build args> -- <check args>: the build must pass its own check and fail the other
  name=$1; kind=$2; shift 2; ba=""; while [ "$1" != -- ]; do ba="$ba $1"; shift; done; shift
  # shellcheck disable=SC2086
  python3 -I direct/soltx.py "$FX/w30.json" "$W30S" "$BH" "$FX/w30" "$FX/w30/signer.tmp" "$kind" $ba >/dev/null 2>&1; rm -f "$FX/w30/signer.tmp"
  # shellcheck disable=SC2086
  ok=$(python3 -I direct/soltx.py check "$FX/w30/msg.bin" "$W30S" "$kind" $ba >/dev/null 2>&1 && echo pass || echo fail)
  bad=$(python3 -I direct/soltx.py check "$FX/w30/msg.bin" "$W30S" "$kind" "$@" 2>&1); brc=$?
  if [ "$ok" = pass ] && [ "$brc" = 1 ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: own=$ok other-rc=$brc"; fi
  printf '%-22s %s | %s\n' "$name" "$(printf '%s' "$bad" | cut -c1-110)" "$v" | tee -a "$LOG"
}
w30 w30-sol-amount   sol "$HOLDER" 1000000 -- "$HOLDER" 1000001
w30 w30-sol-to       sol "$HOLDER" 1000000 -- "$NO_TA" 1000000
w30 w30-token-amount token "$NO_TA" "$MNT" "$HOLDER" 5000 6 "$T22" "$HOLDER" -- "$NO_TA" "$MNT" "$HOLDER" 5001 6 "$T22" "$HOLDER"
w30 w30-token-rent   token "$NO_TA" "$MNT" "$HOLDER" 5000 6 "$T22" "$HOLDER" -- "$NO_TA" "$MNT" "$HOLDER" 5000 6 "$T22" "$NO_TA"
fx_shred "$FX/w30.json"
fx  send-unconfirmed     unknown     FX_CURL_SEND='{"result":"FaultsShimSignature1111111111111111111111111"}' FX_CURL_STATUS='{"result":{"value":[null]}}' sh direct/fund-device.sh --sol 0.001 --yes
# a lost answer to sendTransaction is not a refusal: the transaction may have landed, so never "money none, rerun"
sent() { # sent <case> <want money> <error must contain> <env...>: a fund-device send that ends unknown
  name=$1; wm=$2; we=$3; shift 3
  out=$(env PATH="$FX/bin:$PATH" "$@" sh direct/fund-device.sh --sol 0.001 --yes 2>"$FX/$name.err" </dev/null); rc=$?
  j=$(printf '%s\n' "$out" | tail -1)
  check "$name" unknown "$rc" "$j"
  if printf '%s' "$j" | jq -e --arg m "$wm" --arg e "$we" '.money == $m and (.error | contains($e)) and (.next | contains("fund-device") | not)' >/dev/null 2>&1
  then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $j"; fi
  printf '%-22s money=%s, next is not a resend | %s\n' "$name-money" "$wm" "$v" | tee -a "$LOG"
}
NOSTATUS='{"result":{"value":[null]}}'
sent send-empty-reply unclear 'not known whether it landed' FX_CURL_SEND_LOST="$FX/lost" FX_CURL_STATUS="$NOSTATUS"
sent send-html-reply  unclear 'not known whether it landed' FX_CURL_SEND='<html><body>502 Bad Gateway</body></html>' FX_CURL_STATUS='<html>502</html>'
# an error that does not prove a refusal is polled too; "4290" in its text is not a 429
E32603='{"error":{"code":-32603,"message":"Internal error: upstream timeout at slot 4290"}}'
sent send-32603-unknown unclear 'not known whether it landed' FX_CURL_SEND="$E32603" FX_CURL_STATUS="$NOSTATUS"
ok_case send-32603-landed 0 'it may have landed' FX_CURL_SEND="$E32603" FX_CURL_STATUS='{"result":{"value":[{"confirmationStatus":"confirmed","err":null}]}}' sh direct/fund-device.sh --sol 0.001 --yes
sent send-failed-chain none   'landed but failed on chain'  FX_CURL_SEND_LOST="$FX/lost" FX_CURL_STATUS='{"result":{"value":[{"confirmationStatus":"confirmed","err":{"InstructionError":[0,{"Custom":1}]}}]}}'
ok_case send-lost-landed 0 'it may have landed' FX_CURL_SEND_LOST="$FX/lost" FX_CURL_STATUS='{"result":{"value":[{"confirmationStatus":"confirmed","err":null}]}}' sh direct/fund-device.sh --sol 0.001 --yes

# ─── nodes ───
BOGUS_NODE="$(printf "%031d" 0 | tr 0 1)2"   # 31 ones + "2": a valid base58 address that is not a node account
fx  node-bogus           node-gone    NODE="$BOGUS_NODE" sh direct/connect.sh
fx  node-offline         node-offline NODE="$NODE_OK" FX_MATCH='node show' FX_OUT='{"value":{"uri":"https://faults.invalid:20000","channel_price_per_gb":2000}}' sh direct/connect.sh
fx  no-nodes             no-nodes     FX_MATCH='node search' FX_OUT='[]' sh direct/connect.sh
# ─── PROTOCOL (standalone contract) ───
fx  usage-protocol       usage        PROTOCOL=bogus sh direct/connect.sh                 # not one of the 6: exit 3
fx  usage-protocol-any   usage        PROTOCOL='wg;x' sh direct/status.sh                  # checked on every script
# no-nodes per protocol: WireGuard's market empty, AmneziaWG's not: next names amneziawg (deterministic: shims)
out=$(env PATH="$FX/bin:$PATH" FX_MATCH='search --service wireguard' FX_OUT='[]' \
  FX_MATCH2='search --service amneziawg' FX_OUT2='[{"address":"FaultsAwgNode1111111111111111111111","value":{"channel_price_per_gb":1000}}]' \
  sh direct/connect.sh 2>"$FX/no-nodes-alt.err" </dev/null); rc=$?
check no-nodes-alt       no-nodes "$rc" "$(printf '%s\n' "$out" | tail -1)"
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
if [ "$nx" = "PROTOCOL=amneziawg sh direct/connect.sh" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: next=$nx"; fi
printf '%-22s next=%s | %s\n' no-nodes-alt-next "$nx" "$v" | tee -a "$LOG"
# a PROTOCOL you set is kept in connect.sh's own next (here: every market empty, so next repeats the command)
out=$(env PATH="$FX/bin:$PATH" PROTOCOL=wireguard FX_MATCH='node search' FX_OUT='[]' sh direct/connect.sh 2>/dev/null </dev/null)
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
case $nx in *"PROTOCOL=wireguard sh direct/connect.sh"*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$nx" ;; esac
printf '%-22s next=%s | %s\n' protocol-carry "$nx" "$v" | tee -a "$LOG"
# protocol-missing, layer 2: the daemon's doctor says no kernel module and no userspace fallback (shim), before any signing
fx  protocol-missing-doc protocol-missing FX_SUDO_MATCH=' doctor ' \
    FX_SUDO_OUT='[{"detail":"","name":"rpc","ok":true,"severity":"ok"},{"detail":"neither the wireguard kernel module nor wireguard-go found on PATH","name":"service_userspace_wireguard","ok":true,"severity":"warning"}]' \
    sh direct/connect.sh
# the doctor's row for ANOTHER protocol never blocks this one
ok_case protocol-other-row 2 'market: ' FX_SUDO_MATCH=' doctor ' \
    FX_SUDO_OUT='[{"detail":"missing on PATH: [xray]","name":"service_binaries_xray","ok":true,"severity":"warning"}]' \
    sh direct/connect.sh
# protocol-missing, layer 1: wg / wg-quick on neither the service PATH nor yours (no daemon asked)
mkdir -p "$FX/nowg"
for f in /usr/bin/* /usr/local/bin/* /bin/*; do
  b=$(basename "$f"); case $b in wg|wg-quick) continue ;; esac; [ -e "$FX/nowg/$b" ] || ln -s "$f" "$FX/nowg/$b"
done
out=$(env PATH="$FX/nowg" sh -c '. direct/lib.sh; STEP=connect; plat_svc_path() { printf "%s" "$PATH"; }; protocol_check' direct/connect.sh 2>"$FX/pp.err" </dev/null); rc=$?
check protocol-missing-path protocol-missing "$rc" "$(printf '%s\n' "$out" | tail -1)"
fx  price-cap-auto       price-cap    MAX_PRICE=0.001 sh direct/connect.sh
fx  price-cap-node       price-cap    MAX_PRICE=0.001 NODE="$NODE_OK" sh direct/connect.sh
fx  usage-max-price      usage        MAX_PRICE=abc sh direct/connect.sh
fx  usage-unknown-flag   usage        sh direct/connect.sh --bogus
fx  usage-stray-arg      usage        sh direct/refund.sh yes
fx  usage-bare-sol       usage        sh direct/fund-device.sh --sol
fx  usage-selftest-flag  usage        sh direct/selftest.sh --bogus        # audit S3: refused before the paid run
fx  usage-selftest-hold  usage        HOLD=abc sh direct/selftest.sh       # audit S1: HOLD=abc no longer skips the hold
fx  usage-sol-empty      usage        sh direct/fund-device.sh --sol=
ok_case sol-equals-form  2 ''         sh direct/fund-device.sh --sol=0.001
fx  usage-escrow         usage        ESCROW=abc sh direct/connect.sh
fx  usage-escrow-zero    usage        ESCROW=0 sh direct/connect.sh
fx  escrow-too-small     escrow-too-small ESCROW=1 NODE="$NODE_OK" sh direct/connect.sh   # below the node's first 100 MB block, before anything signs
fx  usage-node           usage        NODE=not-a-node sh direct/connect.sh
fx  usage-units          usage        UNITS=1.5 sh direct/connect.sh
fx  close-all-no-to      usage        sh direct/close-all.sh
fx  close-all-bad-to     usage        sh direct/close-all.sh --to nope
ok_case close-all-dry    2 ''           sh direct/close-all.sh --to "$HOLDER"
fx  close-all-no-ta      no-token-account sh direct/close-all.sh --to "$NO_TA"
fx  close-all-sysvar     usage        sh direct/close-all.sh --to SysvarC1ock11111111111111111111111111111111
fx  close-all-program    usage        sh direct/close-all.sh --to J52dyXW3a6mkatvrQct3fo6dA9vqUtcsdBt5gGqrTBXs
PDA=$("$REAL_DVPN" channel search --owner "$("$REAL_DVPN" key show owner | jq -r .public_key)" | jq -r '.[0].address // empty')
[ -z "$PDA" ] || fx close-all-pda usage sh direct/close-all.sh --to "$PDA"   # a channel account: off the curve
ok_case market-preview   2 'market: ' sh direct/connect.sh
# the auto-pick either opens a new channel (deposit + channel rent) or spends from an open one to that node
# (no deposit, no rent): both are right; which one depends on what the wallet already holds
pv  payees-connect   'if (.what | test("spend from open channel")) then (.payees == [] and .rentLamports == 0) else (.payees | any(.role == "deposit" and .payer == "owner" and .baseUnits > 0 and .comesBack == "unspent-part")) and (.payees | any(.role == "rent" and .payer == "device" and .lamports == '"$RENT_C"')) and .feeLamports >= 5000 and .rentLamports >= '"$RENT_C"' end'     sh direct/connect.sh
# the grant landed but the approval did not (S13): connect reads both, and signs the one that is missing
dg() { # dg <case> <jq test> <delegate> <delegated amount>
  pv "$1" "$2" NODE="$NODE_OK" MAX_PRICE=500 FX_MATCH='grant show' FX_OUT='{"value":{"allowance":900000000000}}' FX_MATCH2='channel search' FX_OUT2='[]' \
    FX_CURL_TACCTS="{\"result\":{\"value\":[{\"account\":{\"data\":{\"parsed\":{\"info\":{\"delegate\":$3,\"delegatedAmount\":{\"amount\":\"$4\"}}}}}}]}}" sh direct/connect.sh
}
DG_YES='(.what | startswith("approve delegate 900000000000 base units")) and .feeLamports == 10000'
PDEL=$(sh -c '. direct/lib.sh; printf "%s" "$PROGRAM_DELEGATE"' direct/status.sh 2>/dev/null)
dg  delegate-missing     "$DG_YES" null 0
dg  delegate-other       "$DG_YES" '"FaultsOtherDelegate"' 900000000000
dg  delegate-used-up     "$DG_YES" "\"$PDEL\"" 1
dg  delegate-enough      '(.what | contains("approve delegate") | not) and .feeLamports == 5000' "\"$PDEL\"" 900000000000
fx  approve-fails        unknown      FX_MATCH='grant search' FX_OUT='[]' FX_MATCH2='grant open-grant' FX_OUT2='{}' FX_APPROVE_ERR='error: something nobody has seen' sh direct/connect.sh --yes
if printf '%s\n' "$out" | tail -1 | jq -e '.money == "none" and (.moneyNote | contains("This run opened the grant"))' >/dev/null 2>&1; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $(printf '%s\n' "$out" | tail -1 | cut -c1-300)"; fi
printf '%-22s the note says the grant was paid for | %s\n' approve-fails-note "$v" | tee -a "$LOG"
# an open channel of a lost or replaced device key is not reused (S21); this device's own is
pv  channel-other-device '(.payees | any(.role == "deposit" and .payer == "owner" and .baseUnits > 0)) and (.what | contains("into a new channel") and contains("deposit is open on this node (channel FaultsOldChannel)"))' \
    NODE="$NODE_OK" MAX_PRICE=500 FX_MATCH='channel search' FX_OUT='[{"address":"FaultsOldChannel","value":{"status":0,"voucher_signer":"FaultsOldDevice"}}]' sh direct/connect.sh
pv  channel-own-second   '.payees == [] and (.what | contains("spend from open channel FaultsOwnChannel"))' \
    NODE="$NODE_OK" MAX_PRICE=500 FX_MATCH='channel search' FX_OUT="[{\"address\":\"FaultsOldChannel\",\"value\":{\"status\":0,\"voucher_signer\":\"FaultsOldDevice\"}},{\"address\":\"FaultsOwnChannel\",\"value\":{\"status\":0,\"voucher_signer\":\"$DEV_ADDR\"}}]" sh direct/connect.sh
# the instance belongs to another owner than the key that would sign: refused, in the preview already
fx  connect-owner-differs wrong-account FX_MATCH='key show owner' FX_OUT="{\"public_key\":\"$NO_TA\"}" sh direct/connect.sh
fx  connect-owner-differs-yes wrong-account FX_MATCH='key show owner' FX_OUT="{\"public_key\":\"$NO_TA\"}" sh direct/connect.sh --yes
(umask 077; python3 -I -c 'import json, os; print(json.dumps(list(os.urandom(64))))' > "$FX/k-foreign.json")
fx  connect-owner-keyfile wrong-account OWNER_KEYFILE="$FX/k-foreign.json" sh direct/connect.sh --yes
fx_shred "$FX/k-foreign.json"
fx  connect-config-other wrong-account FX_SUDO_MATCH=config.toml FX_SUDO_OUT="owner = '$NO_TA'" sh direct/connect.sh --yes
fx  connect-config-unread install-failed FX_SUDO_MATCH=config.toml FX_SUDO_OUT='nothing to see' sh direct/connect.sh --yes
for n in connect-owner-differs-yes connect-owner-keyfile connect-config-other connect-config-unread; do
  if grep -qE 'open-grant|approve-delegate|client start' "$FX/$n.err"; then FAILN=$((FAILN + 1)); v="FAIL: $(grep -E 'open-grant|approve-delegate|client start' "$FX/$n.err" | head -n 1 | cut -c1-200)"; else PASS=$((PASS + 1)); v=PASS; fi
  printf '%-22s nothing was signed (%s) | %s\n' owner-check-no-sign "$n" "$v" | tee -a "$LOG"
done
pv  connect-owner-same   '.needsConfirm == true' OWNER_KEYFILE="$OWNER_KEY" sh direct/connect.sh
# SSH: warn when a login over SSH would get no route of its own, or only an IPv6 one; an IPv6 client is no route failure
pv  ssh-not-from-session '.what | contains("WARNING: somebody is logged in over SSH")' SSH_CONNECTION= SSH_CLIENT= FX_PS='sshd: someone@pts/0' sh direct/connect.sh
pv  ssh-listener-only    '.what | contains("WARNING") | not' SSH_CONNECTION= SSH_CLIENT= FX_PS='sshd: /usr/sbin/sshd -D [listener] 0 of 10-100 startups' sh direct/connect.sh
pv  ssh-known-client     '.what | contains("WARNING") | not' SSH_CONNECTION='203.0.113.7 5000 203.0.113.2 22' FX_PS='sshd: someone@pts/0' sh direct/connect.sh
pv  ssh-ipv6-client      '.what | contains("uses IPv6")' SSH_CONNECTION='2001:db8::9 5000 2001:db8::1 22' sh direct/connect.sh
fx  ssh-ipv6-start       unknown      SSH_CONNECTION='2001:db8::9 5000 2001:db8::1 22' FX_START_ERR='error: something nobody has seen' sh direct/connect.sh --yes
# S32: the preview's rent is what the network asks now; when the read fails, the older (higher) amounts, said so
pv  rent-read            '(.rentSource | startswith("read from the network now: grant '"$RENT_G"', channel '"$RENT_C"', user account '"$RENT_U"' lamports")) and (.payees | any(.role == "rent" and .lamports == '"$RENT_C"'))' ESCROW=5000000 FX_MATCH='grant search' FX_OUT='[]' sh direct/connect.sh
pv  rent-fallback        '(.rentSource | startswith("measured on devnet 2026-11-20 (the network did not answer): grant 1671320, channel 2169160")) and (.payees | any(.role == "rent" and .lamports == 2169160))' ESCROW=5000000 FX_CURL_RENT='{"error":{"code":429,"message":"Too Many Requests"}}' FX_MATCH='grant search' FX_OUT='[]' sh direct/connect.sh
pv  rent-user-back       '(.payees | map(select(.role == "rent" and (.to | startswith("new user account")))) | all(.comesBack == "yes"))' ESCROW=5000000 FX_MATCH='grant search' FX_OUT='[]' FX_MATCH2='user search' FX_OUT2='[]' sh direct/connect.sh
pv  cap-room-one       '.what | contains("6 tDVPN = room for 1 deposit of 5 tDVPN")' ESCROW=5000000 ALLOWANCE=6000000 FX_MATCH='grant search' FX_OUT='[]' sh direct/connect.sh
pv  cap-room-default   '.what | contains("tDVPN = 10 deposits at this price")' ESCROW=5000000 FX_MATCH='grant search' FX_OUT='[]' sh direct/connect.sh
pv  grant-cap-default '(.payees | map(select(.role == "deposit"))[0].baseUnits) as $e | (if $e == null then (.what | test("open grant cap [0-9]+ \\+ delegate [0-9]+ base units")) else (.what | contains("open grant cap \($e * 10) + delegate \($e * 10) base units")) end) and (.payees | any(.role == "rent" and .lamports == '"$RENT_G"'))' \
    FX_MATCH='grant search' FX_OUT='[]' sh direct/connect.sh
pv  fund-device-rent     '.rentLamports == 0 and (.rentSource | startswith("read from the network now: grant '"$RENT_G"'"))' sh direct/fund-device.sh --sol 0.001
pv  payees-fund-dev  '.payees == [.payees[0]] and .payees[0].role == "transfer" and .payees[0].payer == "owner" and .payees[0].lamports == 1000000 and .feeLamports == 5000 and .rentLamports == 0'     sh direct/fund-device.sh --sol 0.001
CH_OPEN="2$(printf "%042d" 0 | tr 0 1)"; CH_DUE="3$(printf "%042d" 0 | tr 0 1)"   # synthetic channels, built at run time
FX_REFUND_CH="[{\"address\":\"$CH_OPEN\",\"value\":{\"status\":0,\"escrow\":2000,\"redeemed\":0,\"close_started_at\":0}},{\"address\":\"$CH_DUE\",\"value\":{\"status\":1,\"escrow\":1000000,\"redeemed\":12,\"close_started_at\":1}}]"
pv  payees-refund    '(.payees | any(.role == "refund" and .payer == "program" and .baseUnits == 999988)) and (.payees | any(.role == "refund" and .lamports == '"$RENT_C"')) and .feeLamports >= 15000 and .rentLamports == 0'     FX_MATCH='channel search' FX_OUT="$FX_REFUND_CH" sh direct/refund.sh
# S32: a closing channel that holds an older, higher rent: the refund lists what it holds, not today's rent
pv  refund-held-rent     '(.payees | any(.role == "refund" and .lamports == 2169160)) and (.rentSource | endswith("refunds: the lamports each closing account holds now, else the amount above"))' FX_CURL_ACCTS='{"jsonrpc":"2.0","id":1,"result":{"value":[{"lamports":2169160}]}}' FX_MATCH='channel search' FX_OUT="$FX_REFUND_CH" sh direct/refund.sh
# ... and the user account that the last withdraw closes: its rent back to the device
pv  refund-user-rent     '.payees | any(.role == "refund" and .lamports == '"$RENT_U"' and .comesBack == "yes")' FX_CURL_ACCTS='{"jsonrpc":"2.0","id":1,"result":{"value":[null]}}' FX_MATCH='channel search' FX_OUT="[{\"address\":\"$CH_DUE\",\"value\":{\"status\":1,\"escrow\":1000000,\"redeemed\":12,\"close_started_at\":1}}]" FX_MATCH2='user search' FX_OUT2='[{"address":"FaultsUserAccount1111111111111111111111111","value":{"balance":0}}]' sh direct/refund.sh
# getting money back keeps working when the config names another owner
pv  refund-config-other  '.payees | any(.role == "refund")' FX_SUDO_MATCH=config.toml FX_SUDO_OUT="owner = '$NO_TA'" FX_MATCH='channel search' FX_OUT="$FX_REFUND_CH" sh direct/refund.sh
# --revoke closes every grant of the owner, a replaced device's too, and names each one (no channels here, so nothing waits)
pv  revoke-all-grants '(.what | contains("close grant FaultsGrantA (another device: FaultsOldDevice") and contains("close grant FaultsGrantB")) and (.payees | any(.role == "refund" and .lamports == 2 * '"$RENT_G"')) and .feeLamports >= 15000' \
    FX_MATCH='grant search' FX_OUT='[{"address":"FaultsGrantA","value":{"grantee":"FaultsOldDevice"}},{"address":"FaultsGrantB","value":{"grantee":"FaultsDevice"}}]' \
    FX_MATCH2='channel search' FX_OUT2='[]' sh direct/refund.sh --revoke
# unstubbed: the public RPC takes about 9 getTokenAccountsByOwner calls per 10 s, and the cases above used them up
sleep 12
pv  payees-close-all '(.payees | map(select(.role == "transfer" and .to == $h)) | length) >= 1 and .feeLamports >= 5000'     sh direct/close-all.sh --to "$HOLDER"
# the public RPC's 429 reply ends with \r\n, and an error text can hold \" : the last line must stay valid JSON
fx  close-all-429-crlf   rpc-unavailable FX_CURL_TACCTS="$(printf '{"error":{"code":429,"message":"Too \\"many\\" requests"}}\r')" sh direct/close-all.sh --to "$HOLDER"
fx  close-all-err-ctrl   rpc-unavailable FX_CURL_TACCTS="$(printf '<b>\033[31mC:\\dir \\u00 "x"\001\b</b>')" sh direct/close-all.sh --to "$HOLDER"
# two tDVPN token accounts on the owner: the preview sends both balances and both rents
TA1='{"pubkey":"FaultsShimTokenAccount1","account":{"owner":"TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb","lamports":2000,"data":{"parsed":{"info":{"tokenAmount":{"amount":"1000000","decimals":6}}}}}}'
TA2='{"pubkey":"FaultsShimTokenAccount2","account":{"owner":"TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb","lamports":3000,"data":{"parsed":{"info":{"tokenAmount":{"amount":"2000000","decimals":6}}}}}}'
pv  close-all-2-accounts '.payees | any(.role == "transfer" and .to == $h and .baseUnits == 3000000 and .lamports == 5000)' \
    FX_CURL_TACCTS="{\"result\":{\"value\":[$TA1,$TA2]}}" sh direct/close-all.sh --to "$HOLDER"

# ─── sessions + tunnel ───
ok_case already-connected 0 '' FX_IFACE=fx-tun9 FX_IPIFY=203.0.113.9 FX_MATCH='client sessions' FX_OUT="{\"sessions\":[{\"id\":\"fx-1\",\"status\":\"active\",\"node\":\"$NO_TA\",\"channel\":\"$NO_TA\"}]}" sh direct/connect.sh   # connect while connected: ok, alreadyConnected
# S35: the daemon says active, but traffic leaves by the normal interface: tunnel-failed, never "connected"
fx  already-no-tunnel    tunnel-failed FX_IPIFY=203.0.113.9 FX_MATCH='client sessions' FX_OUT="{\"sessions\":[{\"id\":\"fx-1\",\"status\":\"active\",\"node\":\"$NO_TA\",\"channel\":\"$NO_TA\"}]}" sh direct/connect.sh
fx  status-no-tunnel     tunnel-failed FX_IPIFY=203.0.113.9 FX_MATCH='client sessions' FX_OUT='{"sessions":[{"id":"fx-1","status":"active","node":"N1","service":"wireguard","channel":"C1"}]}' sh direct/status.sh
fx  session-active-refd  session-active FX_MATCH='client sessions' FX_OUT='{"sessions":[{"id":"fx-1","status":"active"}]}' sh direct/refund.sh
# K13 class: session-active never tells an agent to end a session it may not own; it says look first (status.sh)
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
if [ "$nx" = "sh direct/status.sh" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: next=$nx"; fi
printf '%-22s next=%s | %s\n' session-active-look "$nx" "$v" | tee -a "$LOG"
# status.sh: look only (signs nothing). Not connected, only an ended session, connected (named, next = conditional disconnect)
sj  status-none      '.connected == false and .next == null and .session == null and .exitIp == null' FX_MATCH='client sessions' FX_OUT='{"sessions":[]}' sh direct/status.sh
sj  status-ended     '.connected == false and .next == null' FX_MATCH='client sessions' FX_OUT='{"sessions":[{"id":"fx-0","status":"ended","node":"N0"}]}' sh direct/status.sh
sj  status-connected '.connected == true and .session == "fx-1" and .node == "FaultsNode1" and .protocol == "wireguard" and .channel == "FaultsChan1" and .exitIp == "203.0.113.9" and (.next | startswith("sh direct/disconnect.sh  # only if this run started"))' \
    FX_IFACE=fx-tun9 FX_MATCH='client sessions' FX_IPIFY=203.0.113.9 FX_OUT='{"sessions":[{"id":"fx-0","status":"ended"},{"id":"fx-1","status":"active","node":"FaultsNode1","service":"wireguard","channel":"FaultsChan1"}]}' sh direct/status.sh
sj  status-ip-page   '.connected == true and .exitIp == null' FX_IFACE=fx-tun9 FX_MATCH='client sessions' FX_IPIFY='<html>"rate limited"</html>' FX_OUT='{"sessions":[{"id":"fx-1","status":"active","node":"N1","service":"v2ray","channel":"C1"}]}' sh direct/status.sh
ok_case help-status      0 ''         sh direct/status.sh --help
fx  usage-status-flag    usage        sh direct/status.sh --yes   # look only: even --yes is refused (there is nothing to confirm)
fx  tunnel-failed        tunnel-failed FX_IPIFY=203.0.113.7 FX_START_OUT='{"session":{"id":"fx-s","channel":"FaultsShimChannel"}}' sh direct/connect.sh --yes
# tunnel-failed only after 3 exit-IP reads (a slow tunnel or one throttled read must not leave a deposit open)
n=$(awk '/exit IP read [12] of 3/ { c++ } END { print c + 0 }' "$FX/tunnel-failed.err")
if [ "$n" = 2 ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $n retry lines, want 2"; fi
printf '%-22s %s retry lines | %s\n' exit-ip-retries "$n" "$v" | tee -a "$LOG"
ok_case tunnel-cleanup   0 ''         sh direct/disconnect.sh
# S35: a public IP that changes is not a tunnel. Start is shimmed (no session, no deposit); each case cleans its routes.
SHIM_START='{"session":{"id":"fx-s","channel":"FaultsShimChannel","service":"wireguard"}}'
ROT='203.0.113.7 203.0.113.8 203.0.113.9 203.0.113.10'   # before, then 3 reads: a NAT pool
# rot <case> <error must contain>: the fx case just run read 3 times and its error says why
rot() {
  n=$(awk '/exit IP read [12] of 3: .*, but / { c++ } END { print c + 0 }' "$FX/$1.err")
  e=$(printf '%s\n' "$out" | tail -1 | jq -r '.error // empty' 2>/dev/null)
  case $n:$e in 2:"exit IP changed from 203.0.113.7 to 203.0.113.10, but $2"*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: $n retry lines, error=$e" ;; esac
  printf '%-22s %s retry lines, the error says why | %s\n' "$1-why" "$n" "$v" | tee -a "$LOG"
  env PATH="$FX/bin:$PATH" sh direct/disconnect.sh >/dev/null 2>"$FX/$1-clean.err" || echo "$1: cleanup failed: $(tail -1 "$FX/$1-clean.err")" >&2
}
fx  rotate-no-tunnel     tunnel-failed FX_IPIFY_SEQ="$ROT" FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
rot rotate-no-tunnel 'traffic still leaves by the normal interface '
fx  rotate-route-unread  tunnel-failed FX_IFACE='real none' FX_IPIFY_SEQ="$ROT" FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
rot rotate-route-unread 'the route to 1.1.1.1 cannot be read'
fx  rotate-other-vpn     tunnel-failed FX_IFACE=fx-vpn7 FX_IPIFY_SEQ="$ROT" FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
rot rotate-other-vpn 'traffic still leaves by the normal interface fx-vpn7'
NODE_OK_HOST=$($REAL_DVPN node show "$NODE_OK" 2>/dev/null | jq -r '.value.uri // empty' | sed -e 's#^https://##' -e 's#:[0-9]*$##' -e 's#/.*##')
NODE_OK_IP=$(fx_plat "plat_resolve_ipv4 '$NODE_OK_HOST'") || NODE_OK_IP=""
sj  exit-node-ip         '.exitIp == .nodeIp and (has("note") | not)' NODE="$NODE_OK" FX_IFACE=none FX_IPIFY_SEQ="203.0.113.7 ${NODE_OK_IP:-node-ip-not-resolved}" FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
ok_case exit-node-clean  0 ''         sh direct/disconnect.sh
OTHER='.exitIp == "203.0.113.8" and (.note | startswith("exit IP 203.0.113.8 is not the node") and endswith("traffic leaves by interface fx-tun9")) and .systemWide == true'
sj  exit-other-tunnel    "$OTHER" FX_IFACE='real fx-tun9' FX_IPIFY_SEQ='203.0.113.7 203.0.113.8' FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
ok_case exit-other-clean 0 ''         sh direct/disconnect.sh
# the tunnel comes up after the first read: no failure with a deposit open
sj  exit-late-tunnel     "$OTHER" FX_IFACE='real real fx-tun9' FX_IPIFY_SEQ='203.0.113.7 203.0.113.8' FX_START_OUT="$SHIM_START" sh direct/connect.sh --yes
ok_case exit-late-clean  0 ''         sh direct/disconnect.sh
# S38: a SOCKS session: systemWide says whether the rest of the box's traffic goes through it too (Linux no, macOS yes)
SHIM_PROXY='{"session":{"id":"fx-s","channel":"FaultsShimChannel","service":"v2ray","proxy_endpoint":"127.0.0.1:1080"}}'
sj  exit-proxy-only      '.systemWide == false and .proxy == "127.0.0.1:1080" and (has("note") | not)' PROTOCOL=v2ray MAX_PRICE=500 FX_IFACE=fx-eth0 FX_IPIFY_SEQ='203.0.113.7 203.0.113.8' FX_START_OUT="$SHIM_PROXY" sh direct/connect.sh --yes
ok_case proxy-only-clean 0 ''         sh direct/disconnect.sh
sj  exit-proxy-wide      '.systemWide == true and .proxy == "127.0.0.1:1080"' PROTOCOL=v2ray MAX_PRICE=500 FX_IFACE='real fx-tun9' FX_IPIFY_SEQ='203.0.113.7 203.0.113.8' FX_START_OUT="$SHIM_PROXY" sh direct/connect.sh --yes
ok_case proxy-wide-clean 0 ''         sh direct/disconnect.sh
# the SSH warning: off for a Linux proxy session, on for a tunnel protocol and for V2Ray on macOS
for w in Linux:v2ray:0 Linux:wireguard:1 Darwin:v2ray:1; do
  wo=${w%%:*}; wp=${w#*:}; ww=${wp#*:}; wp=${wp%%:*}
  [ "$wo" = "$OS_NAME" ] || continue   # each OS checks its own rows
  fx_reset
  env PATH="$FX/bin:$PATH" SSH_CONNECTION='2001:db8::1 5000 2001:db8::2 22' PROTOCOL="$wp" MAX_PRICE=500 sh direct/connect.sh >"$FX/sshw.out" 2>"$FX/sshw.err" </dev/null || :
  n=$(awk '/warning: your SSH client/ { c++ } END { print c + 0 }' "$FX/sshw.err")
  if [ "$n" = "$ww" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $n warnings, want $ww"; fi
  printf '%-22s %s warning lines on %s | %s\n' "ssh-warn-$wp" "$n" "$wo" "$v" | tee -a "$LOG"
done
# a node that lists several protocols picks one itself: a session on another protocol is protocol-mismatch (money open)
fx  protocol-mismatch    protocol-mismatch FX_START_OUT='{"session":{"id":"fx-s","channel":"FaultsShimChannel","service":"v2ray"}}' sh direct/connect.sh --yes
ok_case mismatch-cleanup 0 ''         sh direct/disconnect.sh
# the auto-pick takes a single-protocol node before a cheaper multi-protocol one
NODE_OK_PRICE=$($REAL_DVPN node show "$NODE_OK" 2>/dev/null | jq -r '.value.channel_price_per_gb // empty')
out=$(env PATH="$FX/bin:$PATH" FX_MATCH='node search' \
  FX_OUT="[{\"address\":\"$NO_TA\",\"value\":{\"channel_price_per_gb\":1,\"protocols\":63}},{\"address\":\"$NODE_OK\",\"value\":{\"channel_price_per_gb\":${NODE_OK_PRICE:-0},\"protocols\":1}}]" \
  MAX_PRICE=500 sh direct/connect.sh 2>"$FX/pick-single.err" </dev/null); rc=$?
# the node is in `what` both for a new channel ("… channel to node X") and an open one ("… to node X"); never parse `next`
to=$(printf '%s\n' "$out" | tail -1 | jq -r '[.payees[]? | select(.role == "deposit") | .to][0] // ((.what // "") | capture("node (?<n>[1-9A-HJ-NP-Za-km-z]{32,44})").n) // empty' 2>/dev/null)
if [ "$rc" = 2 ] && [ "$to" = "$NODE_OK" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: rc=$rc deposit to=$to (want $NODE_OK, not the multi-protocol $NO_TA)"; fi
printf '%-22s deposit to=%s | %s\n' pick-single-protocol "$to" "$v" | tee -a "$LOG"

# ─── kill and rerun: a connect killed mid-step still ends with a coded JSON line; a rerun is clean ───
# no open channel (shimmed): with one, connect starts on it and there is no 30 s wait to be killed in
env PATH="$FX/bin:$PATH" FX_START_ERR="$E429" FX_MATCH='channel search' FX_OUT='[]' sh direct/connect.sh --yes >"$FX/kill.out" 2>"$FX/kill.err" </dev/null &
kp=$!
i=0; while [ $i -lt 60 ] && ! grep -q 'RPC busy (429) on client start' "$FX/kill.err" 2>/dev/null; do sleep 1; i=$((i + 1)); done
kill -0 "$kp" 2>/dev/null || echo "kill-mid-connect: connect ended before it could be killed: $(tail -1 "$FX/kill.out")" >&2
kill -TERM "$kp"; wait "$kp"; rc=$?
check kill-mid-connect   interrupted "$rc" "$(tail -1 "$FX/kill.out")"
e=$(tail -1 "$FX/kill.out" | jq -r '.error // empty' 2>/dev/null)
case $e in *"during: "*"client start"*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: error=$e" ;; esac
printf '%-22s the error names the interrupted step, not the cleanup | %s\n' kill-names-step "$v" | tee -a "$LOG"
ok_case rerun-after-kill 2 'market: '   sh direct/connect.sh
ok_case rerun-disconnect 0 ''           sh direct/disconnect.sh
# audit B26: ipify answering a page (rate limit) must give ip "unknown" and valid JSON, never the page in the line
ok_case ipify-page       0 ''           env FX_IPIFY='<html><b>"rate limited"</b></html>' sh direct/disconnect.sh
fx  usage-disconnect-flag usage       sh direct/disconnect.sh --bogus      # audit B26: no longer ignored
# audit B27: build.sh failures are one JSON line. PATH=/usr/bin:/bin never holds a go.dev Go 1.27.3, so this
# stops at the tool check (no clone, no build) on every box
if [ "$OS_NAME" != Darwin ]; then   # build.sh is Linux only (unsupported-os elsewhere, build-unsupported-os above)
  fx  usage-build-flag     usage        sh direct/build.sh --bogus
  fx  build-tool-missing   tool-missing env PATH=/usr/bin:/bin sh direct/build.sh
  # Past the tool check with shims of git / make / go in $FX/bb (nothing is cloned or compiled, no network):
  #   build-git-failed   git clone fails                         → build-failed, exit 1, one JSON line (B27)
  #   build-quote-src    the same with a " in SRC                → still one valid JSON line (bfail escapes)
  #   build-mismatch     a "build" whose bytes cannot match      → checksum-mismatch, exit 5 (32ecbab)
  mkdir -p "$FX/bb" "$FX/bsrc/.git"
  printf '#!/bin/sh\necho "faults shim: git $*" >&2\ncase "$*" in *clone*) exit 128 ;; *rev-parse*) echo 26de52407c5b722cfecad1772dcbeefd984ef6d0 ;; esac\nexit 0\n' > "$FX/bb/git"
  printf '#!/bin/sh\n[ "$1" = -C ] || exit 2\nmkdir -p "$2/bin" && printf planted > "$2/bin/$(basename "$2")"\n' > "$FX/bb/make"
  printf '#!/bin/sh\necho go1.27.3\n' > "$FX/bb/go"
  chmod +x "$FX/bb/git" "$FX/bb/make" "$FX/bb/go"
  fx  build-git-failed     build-failed      env PATH="$FX/bb:/usr/bin:/bin" SRC="$FX/nosrc" DIST="$FX/bdist" ARCHES=amd64 sh direct/build.sh
  fx  build-quote-src      build-failed      env PATH="$FX/bb:/usr/bin:/bin" SRC="$FX/no\"src\\x" DIST="$FX/bdist" ARCHES=amd64 sh direct/build.sh
  fx  build-mismatch       checksum-mismatch env PATH="$FX/bb:/usr/bin:/bin" SRC="$FX/bsrc" DIST="$FX/bdist" ARCHES=amd64 sh direct/build.sh
else
  echo "build-*                skipped on macOS: build.sh is Linux only" | tee -a "$LOG"
fi
# kill refund.sh while it signs (start-close-channel hangs), then the rerun finishes the job (S8)
env PATH="$FX/bin:$PATH" FX_MATCH='channel search' FX_OUT="$FX_REFUND_CH" FX_HANG_MATCH='start-close-channel' \
  sh direct/refund.sh --yes > "$FX/killr.out" 2> "$FX/killr.err" < /dev/null &
kp=$!
rm -f "$FX/hanging"; i=0; while [ $i -lt 60 ] && [ ! -f "$FX/hanging" ]; do sleep 1; i=$((i + 1)); done
kill -TERM "$kp"; wait "$kp"; rc=$?
check kill-mid-refund    interrupted "$rc" "$(tail -1 "$FX/killr.out")"
[ "$(tail -1 "$FX/killr.out" | jq -r '.money + " " + .next' 2>/dev/null)" = "refund sh direct/refund.sh --yes" ] \
  || { FAILN=$((FAILN + 1)); echo "kill-mid-refund-next   money/next not 'refund sh direct/refund.sh --yes': $(tail -1 "$FX/killr.out" | cut -c1-160) | FAIL" | tee -a "$LOG"; }
ok_case rerun-after-refund-kill 0 '' FX_MATCH='search --owner' FX_OUT='[]' sh direct/refund.sh --yes   # nothing left due: done
if [ "$OS_NAME" = Darwin ]; then
  printf '#!/bin/sh\nif [ -n "${FX_UTUN:-}" ]; then printf "Routing tables\\n\\nInternet:\\nDestination Gateway Flags Netif\\n0/1 192.0.2.1 UGScg utun9\\n"; exit 0; fi\nexec /usr/sbin/netstat "$@"\n' > "$FX/bin/netstat"
  chmod +x "$FX/bin/netstat"
  fx  tunnel-closing     tunnel-closing FX_UTUN=1 sh direct/disconnect.sh
else
  /usr/bin/sudo ip link add "dvpn-$INSTANCE" type dummy
  fx  tunnel-closing     tunnel-closing sh direct/disconnect.sh
  /usr/bin/sudo ip link del "dvpn-$INSTANCE"
fi

# ─── install ───
mkdir -p "$FX/rel"
cp direct/SHA256SUMS "$FX/rel/SHA256SUMS"
for t in sentinel-dvpnd sentinel-dvpn; do echo corrupted > "$FX/rel/$t-linux-amd64"; done
if [ "$OS_NAME" != Darwin ]; then
  out=$(/usr/bin/sudo env RELEASE_URL="file://$FX/rel" sh direct/install.sh 2>"$FX/checksum.err" </dev/null); rc=$?
  check checksum-mismatch checksum-mismatch "$rc" "$(printf '%s\n' "$out" | tail -1)"
else
  echo "checksum-mismatch      skipped on macOS: the direct-v1 release is Linux only (bundle-mismatch / bundle-listed-absent cover it)" | tee -a "$LOG"
fi
out=$(/usr/bin/sudo env PATH="$FX/bin:$PATH" FX_ARCH=riscv64 sh direct/install.sh 2>"$FX/arch.err" </dev/null); rc=$?
check unsupported-cpu unsupported-arch "$rc" "$(printf '%s\n' "$out" | tail -1)"
# KEYFILE= (an owner key file you already have): every refusal comes before anything is installed
(umask 077; cp "$OWNER_KEY" "$FX/k-same.json"; cp "$OWNER_KEY" "$FX/k-644.json"; echo '[1,2]' > "$FX/k-bad.json"
 python3 -I -c 'import json, os; print(json.dumps(list(os.urandom(64))))' > "$FX/k-other.json")
chmod 644 "$FX/k-644.json"
kf() { # kf <case> <want code> <env...>: install.sh as root via sudo (SUDO_USER = you)
  name=$1; want=$2; shift 2
  out=$(/usr/bin/sudo env ${BUNDLE_DIR:+"BUNDLE_DIR=$BUNDLE_DIR"} "$@" sh direct/install.sh 2>"$FX/$name.err" </dev/null); rc=$?
  check "$name" "$want" "$rc" "$(printf '%s\n' "$out" | tail -1)"
}
# standalone bundle (BUNDLE_DIR) and SKIP_PROTOCOLS: every refusal comes before anything is installed
mkdir -p "$FX/bdl/bin"; echo planted > "$FX/bdl/bin/sentinel-dvpnd"
kf  skip-protocols-bad   usage         SKIP_PROTOCOLS=wireguard-ish
kf  bundle-no-sums       usage         BUNDLE_DIR="$FX/bdl"
printf '%064d  bin/sentinel-dvpnd\n' 0 > "$FX/bdl/SHA256SUMS"
kf  bundle-mismatch      checksum-mismatch BUNDLE_DIR="$FX/bdl"
( cd "$FX/bdl" && fx_sha256 bin/sentinel-dvpnd > SHA256SUMS && printf '%064d  bin/sentinel-dvpn\n' 0 >> SHA256SUMS )
kf  bundle-listed-absent checksum-mismatch BUNDLE_DIR="$FX/bdl"   # a listed file that is not there is never skipped
# BUNDLE_SUMS_SHA256 pins the release's SHA256SUMS. The right hash gets past it, to the archive that is not there.
# BUNDLE_DIR= : with one set (macOS runs) install.sh would never read BUNDLE_URL
mkdir -p "$FX/brel"; for ba in linux-amd64 darwin-arm64; do printf '%064d  standalone-%s.tar.gz\n' 0 "$ba"; done > "$FX/brel/SHA256SUMS"
BSUM=$(cd "$FX/brel" && fx_sha256 SHA256SUMS | cut -d' ' -f1)
kf  bundle-pin-mismatch  checksum-mismatch BUNDLE_DIR= BUNDLE_URL="file://$FX/brel" BUNDLE_SUMS_SHA256="$(printf '%064d' 0)"
kf  bundle-pin-empty     checksum-mismatch BUNDLE_DIR= BUNDLE_URL="file://$FX/brel" BUNDLE_SUMS_SHA256=
kf  bundle-pin-right     download-failed   BUNDLE_DIR= BUNDLE_URL="file://$FX/brel" BUNDLE_SUMS_SHA256="$BSUM"
# direct/RELEASE (get.sh writes it): a plain rerun uses that release and its pin, never the direct-v1 fallback
printf 'https://127.0.0.1:9/direct-v2\n%064d\n' 7 > "$FX/RELEASE"
kf  release-file-used    download-failed   BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE"
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
case $nx in *"BUNDLE_URL=https://127.0.0.1:9/direct-v2 BUNDLE_SUMS_SHA256=$(printf '%064d' 7) sh direct/install.sh"*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$nx" ;; esac
printf '%-22s the retry keeps the URL and the pin | %s\n' release-file-next "$v" | tee -a "$LOG"
# a first install with KILL_SWITCH=on that fails half way: the retry line must not turn it into off
kf  retry-kill-switch    download-failed   BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE" KILL_SWITCH=on
nx=$(printf '%s\n' "$out" | tail -1 | jq -r '.next // empty' 2>/dev/null)
case $nx in *"sudo KILL_SWITCH=on BUNDLE_URL="*) PASS=$((PASS + 1)); v=PASS ;; *) FAILN=$((FAILN + 1)); v="FAIL: next=$nx" ;; esac
printf '%-22s the retry keeps KILL_SWITCH=on | %s\n' retry-kill-switch-next "$v" | tee -a "$LOG"
kf  release-file-override checksum-mismatch BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE" BUNDLE_URL="file://$FX/brel" BUNDLE_SUMS_SHA256="$(printf '%064d' 0)"
printf 'https://127.0.0.1:9/direct-v2\n' > "$FX/RELEASE"
kf  release-file-one-line usage            BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE"
printf 'https://127.0.0.1:9/direct-v2\n%064d\nmore\n' 7 > "$FX/RELEASE"
kf  release-file-3-lines usage             BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE"
printf 'http://127.0.0.1:9/x; id\n%064d\n' 7 > "$FX/RELEASE"
kf  release-file-bad-url usage             BUNDLE_DIR= RELEASE_FILE="$FX/RELEASE"
rm -rf "$FX/bdl" "$FX/brel" "$FX/RELEASE"
kf  kill-switch-bad      usage         KILL_SWITCH=maybe
# the instance's owner is another account: refused before anything is copied, downloaded or stopped
kf  instance-owner-differs wrong-account OWNER="$NO_TA"
IO_ME=$($REAL_DVPN key show owner | jq -r .public_key)
printf '%s\n' "$out" | tail -1 | jq -e --arg a "$NO_TA" --arg b "$IO_ME" '(.error | contains($a) and contains($b)) and .moneyNote == "Nothing was changed."' >/dev/null 2>&1 \
  && { PASS=$((PASS + 1)); v=PASS; } || { FAILN=$((FAILN + 1)); v="FAIL: $(printf '%s\n' "$out" | tail -1 | cut -c1-300)"; }
printf '%-22s the refusal names both owners | %s\n' instance-owner-names "$v" | tee -a "$LOG"
# an instance but no owner key (an empty home folder): no new key is made
mkdir -p "$FX/nohome" "$FX/hbin"; printf '#!/bin/sh\n[ "$1" = passwd ] && echo "x:x:1:1::%s:/bin/sh"\n' "$FX/nohome" > "$FX/hbin/getent"; chmod 755 "$FX/hbin/getent"
if [ "$(/usr/bin/uname -s)" = Linux ]; then
  kf instance-no-key     no-wallet     PATH="$FX/hbin:$PATH"
  kf instance-foreign-keyfile wrong-account KEYFILE="$FX/k-other.json" PATH="$FX/hbin:$PATH"   # not copied either
  [ ! -e "$FX/nohome/.sentinel-dvpn" ] && { PASS=$((PASS + 1)); v=PASS; } || { FAILN=$((FAILN + 1)); v="FAIL: something was made in the empty home"; }
  printf '%-22s no new key was made | %s\n' instance-no-key-made "$v" | tee -a "$LOG"
fi
kf  keyfile-mode-644     key-unsafe    KEYFILE="$FX/k-644.json"
kf  keyfile-not-a-key    usage         KEYFILE="$FX/k-bad.json"
kf  keyfile-install-none keyfile-missing KEYFILE="$FX/k-none.json"
kf  keyfile-owner-differs wrong-account KEYFILE="$FX/k-same.json" OWNER="$NO_TA"
kf  keyfile-other-key    wrong-account KEYFILE="$FX/k-other.json"
# keyfile-same is a whole, real install. Without a bundle it would put the direct-v1 daemon over the one installed here
# (it did, on 2026-12-12, in the middle of a walk): on Linux it reinstalls the installed files, as a bundle of their own.
SAME_DIR=${BUNDLE_DIR:-}; SAME_SKIP=${SKIP_PROTOCOLS:-}
if [ -z "$SAME_DIR" ] && [ "$(/usr/bin/uname -s)" = Linux ]; then
  SAME_DIR=$FX/same; mkdir -p "$SAME_DIR/bin"; cp /usr/local/bin/sentinel-dvpnd /usr/local/bin/sentinel-dvpn "$SAME_DIR/bin/"
  for p in v2ray xray hysteria2; do
    if [ -d "/usr/local/lib/sentinel-direct/$p" ]; then cp -R "/usr/local/lib/sentinel-direct/$p" "$SAME_DIR/$p"; else SAME_SKIP="$SAME_SKIP $p"; fi
  done
  ( cd "$SAME_DIR" && find . -type f ! -name SHA256SUMS | sed 's#^\./##' | while read -r f; do fx_sha256 "$f"; done > SHA256SUMS )
fi
DVPND=$(command -v sentinel-dvpnd); DVPND_SUM=$(fx_sha256 "$DVPND" | cut -d' ' -f1)
ok_case keyfile-same     0 'already holds' /usr/bin/sudo env ${SAME_DIR:+"BUNDLE_DIR=$SAME_DIR"} ${SAME_SKIP:+"SKIP_PROTOCOLS=$SAME_SKIP"} KEYFILE="$FX/k-same.json" sh direct/install.sh
if [ "$(fx_sha256 "$DVPND" | cut -d' ' -f1)" = "$DVPND_SUM" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: $DVPND was $DVPND_SUM and is now another file: reinstall your bundle"; fi
printf '%-22s the installed daemon is still the same file | %s\n' daemon-unchanged "$v" | tee -a "$LOG"
# KILL_SWITCH: on / off writes that, unset keeps what the instance has. Whole installs with the same files, and with
# FOREGROUND=1, so the service never restarts with the kill switch on (that would cut SSH). The old value comes back last.
FX_CFG=$(fx_plat 'printf %s "$CFG"')
ks_now() { /usr/bin/sudo sed -nE "s/^kill_switch *= *['\"]([a-z]+)['\"].*/\1/p" "$FX_CFG"; }
ks_case() { # ks_case <case> <value after> [KILL_SWITCH=value]
  name=$1; want=$2; shift 2
  out=$(/usr/bin/sudo env ${SAME_DIR:+"BUNDLE_DIR=$SAME_DIR"} ${SAME_SKIP:+"SKIP_PROTOCOLS=$SAME_SKIP"} FOREGROUND=1 "$@" sh direct/install.sh 2>"$FX/$name.err" </dev/null); rc=$?
  now=$(ks_now)
  if [ "$rc" = 0 ] && [ "$now" = "$want" ] && printf '%s\n' "$out" | tail -1 | jq -e --arg w "kill switch: $want." '.note | contains($w)' >/dev/null 2>&1; then
    PASS=$((PASS + 1)); v=PASS
  else FAILN=$((FAILN + 1)); v="FAIL: exit=$rc, the config says $now, $(printf '%s\n' "$out" | tail -1 | cut -c1-200)"; fi
  printf '%-22s kill_switch = %s (want %s) | %s\n' "$name" "$now" "$want" "$v" | tee -a "$LOG"
}
KS_OLD=$(ks_now)
if [ -n "$SAME_DIR" ] && [ -n "$KS_OLD" ]; then
  ks_case kill-switch-on      on  KILL_SWITCH=on
  ks_case kill-switch-kept-on on
  ks_case kill-switch-off     off KILL_SWITCH=off
  ks_case kill-switch-kept-off off
  /usr/bin/sudo sed -i.fxbak "s/^kill_switch = .*/kill_switch = 'persist'/" "$FX_CFG"
  ks_case kill-switch-persist persist
  /usr/bin/sudo sed -i.fxbak "s/^kill_switch = .*/kill_switch = '$KS_OLD'/" "$FX_CFG"; /usr/bin/sudo rm -f "$FX_CFG.fxbak"
  [ "$(ks_now)" = "$KS_OLD" ] || echo "WARNING: kill_switch was $KS_OLD and is now $(ks_now): run sudo KILL_SWITCH=$KS_OLD sh direct/install.sh" >&2
else
  echo "kill-switch reruns: skipped (no BUNDLE_DIR, or no kill_switch line)" | tee -a "$LOG"
fi
fx_shred "$FX"/k-*.json
i=0; while [ $i -lt 30 ] && [ ! -S "$SOCK" ]; do sleep 1; i=$((i + 1)); done

# ─── classify: every program / daemon error row ───
cl  cl-spending-limit    spending-limit     none    'Error Code: AmountExceedsAllowance. Error Number: 6024'
cl  cl-device-permission device-permission  none    'Error Code: PermissionNotGranted. Error Number: 6046'
cl  cl-service-down      service-down       none    'Error Code: OperationPaused. Error Number: 6001'
cl  cl-node-gone         node-gone          none    'Error Code: NodeNotListed. Error Number: 6015'
cl  cl-node-stale        node-stale         none    'Error Code: NodeNotLive. Error Number: 6016'
cl  cl-price-changed     price-changed      none    'Error Code: NodePriceChanged. Error Number: 6017'
cl  cl-close-wait        close-wait         none    'Error Code: GraceNotElapsed. Error Number: 6035'
cl  cl-not-closing       not-closing        none    'Error Code: ChannelNotClosing. Error Number: 6033'
cl  cl-deposit-unusable  deposit-unusable   none    'Error Code: ChannelNotOpen. Error Number: 6032'
cl  cl-nothing-withdraw  nothing-to-withdraw none   'Error Code: BalanceZero. Error Number: 6023'
cl  cl-insufficient      not-funded         none    'Transfer: insufficient lamports 100, need 2169160'
cl  cl-session-active    session-active     none    'calling daemon: a session is already active'
cl  cl-no-session        no-session         none    'calling daemon: no active session'
cl  cl-wrong-account     wrong-account      none    'Error Code: ConstraintSeeds. Error Number: 2006'
cl  cl-protocol-missing  protocol-missing   none    'calling daemon: starting wireguard client: binary not found: wg-quick'
cl  cl-protocol-unclear  protocol-missing   unclear 'calling daemon: rpc error: code = Unknown desc = missing on PATH: [hysteria2]'
cl  cl-daemon-unclear    daemon-unavailable unclear "$ESOCK"
cl  cl-429-unclear       rpc-busy           unclear 'Code: (int) 429, Message: Connection rate limits exceeded'
cl  cl-timeout-none      rpc-unavailable    none    'context deadline exceeded'
cl  cl-timeout-unclear   rpc-unavailable    unclear 'context deadline exceeded'
cl  cl-unknown-none      unknown            none    'something nobody has seen'
cl  cl-unknown-unclear   unknown            unclear 'something nobody has seen'
# a number inside an amount is not a program error, and a deposit already known is never talked away (S14)
clm() { # clm <case> <code> <money in> <money out> <error text>
  cl "$1" "$2" "$3" "$5"
  if [ "$(printf '%s\n' "$out" | tail -1 | jq -r '.money // empty' 2>/dev/null)" = "$4" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v=FAIL; fi
  printf '%-22s money %s -> %s | %s\n' "$1-money" "$3" "$4" "$v" | tee -a "$LOG"
}
clm cl-amount-unclear    unknown            unclear unclear 'opening session: escrow 16000000 of 20060012 base units, node answered 500'
clm cl-amount-429        unknown            unclear unclear 'opening session: escrow 14290000 base units, node answered 500'
clm cl-429-in-signature  unknown            unclear unclear 'transaction 5h429Kq429XyZ outcome unknown'
clm cl-indeterminate     unknown            unclear unclear 'indeterminate: transaction 5hKqXyZ sent; last poll: Code: (int) 429'
clm cl-indeterminate-none unknown           none    unclear 'transaction 5h429KqXyZ: outcome is indeterminate: context deadline exceeded'
clm cl-429-json          rpc-busy           unclear unclear 'rpc answered {"code":429,"message":"slow down"}'
clm cl-http-401          unknown            unclear unclear 'Post "https://rpc.example": 401 Unauthorized'
clm cl-go-unauthorized   device-permission  unclear none    'calling daemon: opening channel: Unauthorized (6000): signer is not the owner'
clm cl-go-node-stale     node-stale         unclear none    'NodeNotLive (6016): listing is older than 24 h'
clm cl-go-401            unknown            unclear unclear 'Unauthorized (401): bad api key'
clm cl-port-in-parens    unknown            unclear unclear 'opening session: port (6000): no answer'
clm cl-hex-code          device-permission  unclear none    'Transaction simulation failed: Error processing Instruction 1: custom program error: 0x1770'
clm cl-custom-json       spending-limit     unclear none    'simulate: error {"InstructionError":[1,{"Custom":6024}]}'
clm cl-custom-go         spending-limit     unclear none    'Err: map[InstructionError: [(json.Number) (len=1) "1", map[string]interface {}) { "Custom": (json.Number) (len=4) "6024" }]'
clm cl-other-signer      deposit-unusable   refund  refund  'calling daemon: rpc error: code = FailedPrecondition desc = the operator key is not the voucher signer of this channel'
clm cl-keeps-open        node-stale         open    open    'Error Code: NodeNotLive. Error Number: 6016'
clm cl-keeps-refund      session-active     refund  refund  'calling daemon: a session is already active'
clm cl-node-text-unclear node-gone          unclear unclear 'opening session: node not found'

# ─── live: is update-grant --allowance absolute? (the spending-limit next relies on it) ───
OWNER=$($REAL_DVPN key show owner | jq -r .public_key)
DEVICE=$(/usr/bin/sudo sentinel-dvpnd key show operator --instance "$INSTANCE" | jq -r .public_key)
G=$($REAL_DVPN grant search --granter "$OWNER" --grantee "$DEVICE" | jq -r '.[0].address // empty')
if [ -n "$G" ] && [ "${FX_NO_LIVE_WRITE:-0}" = 1 ]; then
  echo "update-grant-absolute  skipped: FX_NO_LIVE_WRITE=1 (it signs two update-grant transactions)" | tee -a "$LOG"
elif [ -n "$G" ]; then
  J1=$($REAL_DVPN grant show "$G" | jq -cS .value); A=$(echo "$J1" | jq -r .allowance)
  $REAL_DVPN grant update-grant --grant "$G" --allowance $((A + 1)) >"$FX/ug1.out" 2>&1; sleep 8
  B=$($REAL_DVPN grant show "$G" | jq -r .value.allowance)
  $REAL_DVPN grant update-grant --grant "$G" --allowance "$A" >"$FX/ug2.out" 2>&1; sleep 8
  J3=$($REAL_DVPN grant show "$G" | jq -cS .value); C=$(echo "$J3" | jq -r .allowance)
  if [ "$B" = $((A + 1)) ] && [ "$J3" = "$J1" ]; then PASS=$((PASS + 1)); v=PASS; else FAILN=$((FAILN + 1)); v="FAIL: not absolute, or other grant fields changed: before $J1 after $J3"; fi
  printf '%-22s allowance %s -> update %s gives %s -> update %s gives %s | %s\n' update-grant-absolute "$A" $((A + 1)) "$B" "$A" "$C" "$v" | tee -a "$LOG"
else
  echo "update-grant-absolute  skipped: no grant" | tee -a "$LOG"
fi

printf 'not driven (code-read only): daemon_up start/socket failures (only run when no grant exists), fund-device python/openssl key checks (need a corrupted key), a real build.sh MATCH / MISMATCH (a 9-minute build: build-mismatch drives the MISMATCH line with shims)\n' | tee -a "$LOG"
rm -rf "$FX"
OK=true; [ "$FAILN" = 0 ] || OK=false
printf '{"ok":%s,"step":"faults","pass":%s,"fail":%s,"log":"%s","next":"%s"}\n' "$OK" "$PASS" "$FAILN" "$LOG" \
  "$([ "$FAILN" = 0 ] && echo 'sh direct/selftest.sh' || echo "grep FAIL $LOG")" | tee -a "$LOG"   # the log carries its own result (tools/check-faults-fresh.mjs)
[ "$FAILN" = 0 ]
