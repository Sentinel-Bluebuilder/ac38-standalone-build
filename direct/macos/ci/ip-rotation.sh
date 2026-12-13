#!/bin/bash
# ─── direct/macos/ci/ip-rotation.sh: does this runner's public IPv4 change by itself? No tunnel, no money ───
# 30 rounds, 4 s apart, each reads api.ipify.org and ifconfig.me. Last line: JSON with the distinct addresses per site.
set -uo pipefail
T=$(mktemp); n=1
while [ $n -le 30 ]; do
  for u in https://api.ipify.org https://ifconfig.me/ip; do
    ip=$(curl -s -4 -m 10 "$u") || ip=""
    printf '%s' "$ip" | grep -Eqx '([0-9]{1,3}[.]){3}[0-9]{1,3}' || ip=none
    printf '%s %s %s %s\n' "$(date -u +%H:%M:%S)" "$n" "$u" "$ip" | tee -a "$T"
  done
  n=$((n + 1)); sleep 4
done
echo "default route: $(route -n get 1.1.1.1 | awk '$1 == "interface:" { print $2 }')"
changes=$(awk '$4 != "none" { if (p != "" && $4 != p) c++; p = $4 } END { print c + 0 }' "$T")
for u in api.ipify.org ifconfig.me; do grep -F "$u" "$T" | awk '{ print $4 }' | sort | uniq -c | sed "s/^/$u /"; done
d=$(awk '$4 != "none" { print $4 }' "$T" | sort -u | wc -l | tr -d ' ')
printf '{"ok":true,"step":"ip-rotation","reads":%s,"distinct":%s,"changes":%s}\n' "$(wc -l < "$T" | tr -d ' ')" "$d" "$changes"
