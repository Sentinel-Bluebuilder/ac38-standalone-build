while sudo launchctl print system/co.sentinel.direct.sentinel-dvpnd.c1 >/dev/null 2>&1; do sudo launchctl bootout system/co.sentinel.direct.sentinel-dvpnd.c1; sleep 2; done
sudo rm -f /Library/LaunchDaemons/co.sentinel.direct.sentinel-dvpnd.c1.plist
for f in sentinel-dvpn sentinel-dvpnd jq; do case "$(readlink /usr/local/bin/$f)" in /Library/SentinelDirect/*) sudo rm -f /usr/local/bin/$f ;; esac; done
sudo rm -rf "/Library/Application Support/sentinel-dvpn/c1"
sudo rm -rf /Library/SentinelDirect /Library/Logs/SentinelDirect
rm -rf "${XDG_CACHE_HOME:-$HOME/.cache}/sentinel-direct"
sudo rmdir "/Library/Application Support/sentinel-dvpn" && sudo dseditgroup -o delete sentinel-dvpn
