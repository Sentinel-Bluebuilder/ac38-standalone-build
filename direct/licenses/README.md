# Third-party programs in the standalone bundles

The bundles (`standalone-linux-amd64.tar.gz`, `standalone-windows-amd64.zip`, `standalone-darwin-arm64.tar.gz`) carry
these programs unchanged, or, for the macOS tools, built by us from the unchanged source. Each keeps its own license.

| Program | Version | In the bundle for | License | Text | Source |
|---|---|---|---|---|---|
| Hysteria 2 | 2.13.0 | Linux, Windows, macOS | MIT | [`hysteria2.txt`](hysteria2.txt) | <https://github.com/apernet/hysteria/tree/app/v2.13.0> |
| V2Ray | 5.53.0 | Linux, Windows, macOS | MIT | [`v2ray.txt`](v2ray.txt) | <https://github.com/v2fly/v2ray-core/tree/v5.53.0> |
| Xray | 26.3.27 | Linux, Windows, macOS | MPL-2.0 | [`xray.txt`](xray.txt) | <https://github.com/XTLS/Xray-core/tree/v26.3.27> |
| `geoip.dat`, `geosite.dat` | as shipped inside the V2Ray and Xray releases above | Linux, Windows, macOS | the license of their projects: CC-BY-SA-4.0 and MIT (V2Ray's files), GPL-3.0 (Xray's files) | at the source | [v2fly/geoip](https://github.com/v2fly/geoip), [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community), [Loyalsoldier/v2ray-rules-dat](https://github.com/Loyalsoldier/v2ray-rules-dat) |
| Wintun | 0.14.1 | Windows | Prebuilt Binaries License | `xray/wintun-LICENSE.txt` in the bundle | <https://www.wintun.net> |
| WireGuard for Windows | 1.1.1 | Windows | MIT | in its installer | <https://git.zx2c4.com/wireguard-windows> |
| AmneziaWG for Windows | 3.1.0 | Windows | MIT | in its installer | <https://github.com/amnezia-vpn/amneziawg-windows-client> |
| OpenVPN | 2.6.23 (Windows: installer I002) | Windows, macOS | GPL-2.0 | `licenses/openvpn.txt` (macOS), in its installer (Windows) | `gpl-sources.tar.gz` |
| wireguard-tools | 1.0.20250521 | macOS | GPL-2.0 | `licenses/wireguard-tools.txt` in the bundle | `gpl-sources.tar.gz` |
| amneziawg-tools | 3.1.20260812 | macOS | GPL-2.0 | `licenses/amneziawg-tools.txt` in the bundle | `gpl-sources.tar.gz` |
| LZO | 2.10 | macOS (inside OpenVPN) | GPL-2.0 | `licenses/lzo.txt` in the bundle | `gpl-sources.tar.gz` |
| bash | 5.2.37 | macOS | GPL-3.0 | `licenses/bash.txt` in the bundle | `gpl-sources.tar.gz` |
| wireguard-go, amneziawg-go | 0.0.20250522, 3.1.20260812 | macOS | MIT | `licenses/` in the bundle | their repositories |
| OpenSSL, LZ4 | 3.5.4, 1.10.0 | macOS | Apache-2.0, BSD-2-Clause | `licenses/` in the bundle | their repositories |

`gpl-sources.tar.gz` is a file of the same release. It holds the source of the GPL programs, the script that built the
macOS tools (`build-tools.sh`) and the list of pinned versions (`tools.lock`).

`sentinel-dvpnd` and `sentinel-dvpn` are under the Sentinel dVPN License ([`LICENSE`](https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/blob/main/LICENSE)).
The open-source Go modules compiled into the service, with their license texts: [`sentinel-dvpnd-third-party.txt`](sentinel-dvpnd-third-party.txt).
