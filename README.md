[English](README.md) · [简体中文](RE/README_CN.md) · [繁體中文](RE/README_TW.md) · [日本語](RE/README_JP.md)

# Candies Sing-box

Install and manage 16 protocol options on Linux. The installer, management panel and relay installer support English, Simplified Chinese, Traditional Chinese and Japanese. Both installers share the same implementation and default to sing-box 1.14.10.

## Existing server

Run as root to update just the panel. This keeps passwords, UUIDs, keys, ports and the running service intact. The previous panel is backed up in `/usr/local/bin/`.

```bash
curl -fsSL --retry 3 -o /root/update-menu.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/update-menu.sh &&
bash /root/update-menu.sh
```

Open the panel with `candies-sb`. To switch to English, run `candies-sb --lang en` and reopen the panel. You can also use the language option at the bottom of the menu. Reinstalling replaces credentials and invalidates existing client links.

## New installation

Run in a root shell with Bash 4.2 or later. Select the language first, then enter protocol numbers separated by spaces.

```bash
curl -fsSL --retry 3 -o /root/install-multilingual.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/install-multilingual.sh &&
bash /root/install-multilingual.sh
```

- `install.sh` skips the language prompt. Both installers accept `--lang en`, `--lang zh_CN`, `--lang zh_TW`, `--lang ja` and `--panel-only`.
- For unattended installs, set `NONINTERACTIVE=1`, `CANDIES_LANG=en` and `PROTOCOLS`. Use the identifiers below. No Python dependency on the server.
- The installer checks the release SHA-256 and version. It checks the configuration before activation and verifies the service and listeners after restart.
- Client links are stored in `/etc/sing-box/uris.txt`. Use the panel to display them. Trust or pin self-signed certificates on the client.

## Protocols and variants

| Protocol | `PROTOCOLS` |
|---|---|
| Shadowsocks | `ss` |
| Hysteria2 | `hy2` |
| TUIC | `tuic` |
| VLESS | `vless-reality` · `vless-tls` |
| AnyTLS | `anytls-reality` · `anytls-tls` |
| Trojan | `trojan-tls` · `trojan-reality` |
| VMess | `vmess-ws` · `vmess-reality` |
| NaiveProxy | `naive` |
| ShadowTLS v3 | `shadowtls` |
| SOCKS5 | `socks` |
| HTTP | `http` |
| WireGuard | `wireguard` |

## Management and recovery

Run `candies-sb` to add, remove, restore or switch protocols, reset ports, edit configuration, control the service, inspect connections, update the core or create a relay installer. Relay scripts contain credentials. Transfer them securely and remove them after use.

Full backups under `/root/candies-sb-backup/` contain private keys. Verify before restoring. Encrypted export requires GnuPG. Externally referenced files need a separate backup.

## Development

Edit `src/` and `locales/`, run `python3 build.py`, then `python3 build.py --check`. Commit the three generated scripts together. [Installation and recovery details in Chinese](RE/INSTALLER_CN.md).

---

MIT
