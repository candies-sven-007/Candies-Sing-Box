[English](../README.md) · [简体中文](README_CN.md) · [繁體中文](README_TW.md) · [日本語](README_JP.md)

# Candies Sing-box 多協定部署與管理

兩個安裝入口共用同一套原始碼，支援 16 種協定及變體。安裝程式、管理面板與中繼伺服器腳本均支援簡體中文、繁體中文、日本語及 English。核心預設版本為 1.14.10。

## 既有伺服器

以 root 執行以下指令，僅更新面板，保留連接埠、密碼、UUID、金鑰及執行中的服務。舊面板會備份到 `/usr/local/bin/`。重新安裝會重設認證資訊並使原有連結失效。

```bash
curl -fsSL --retry 3 -o /root/update-menu.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/update-menu.sh &&
bash /root/update-menu.sh
```

執行 `candies-sb` 開啟面板。可從選單底部切換語言，或執行 `candies-sb --lang zh_TW` 儲存繁體中文設定後重新開啟面板。舊版語言設定會自動保留。

## 全新安裝

需要 Bash 4.2 以上版本及 root 權限。先選擇語言，再輸入協定編號，多個編號以空白分隔。

```bash
curl -fsSL --retry 3 -o /root/install-multilingual.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/install-multilingual.sh &&
bash /root/install-multilingual.sh
```

- `install.sh` 會略過語言選單。兩個入口均支援 `--lang zh_CN`、`--lang zh_TW`、`--lang ja`、`--lang en` 及 `--panel-only`。
- 自動安裝請設定 `NONINTERACTIVE=1`、`CANDIES_LANG=zh_TW` 與 `PROTOCOLS`。協定代碼見下表。伺服器無需安裝 Python。
- 安裝前核對檔案的 SHA-256 與版本，套用前檢查設定，重新啟動後驗證服務與監聽連接埠。
- 用戶端連結儲存於 `/etc/sing-box/uris.txt`，可在面板檢視。使用自簽憑證時，請在用戶端信任該憑證或固定指紋。

## 協定與變體

| 協定 | `PROTOCOLS` |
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

## 管理與還原

執行 `candies-sb` 可新增、移除、還原或切換協定，變更連接埠和設定，管理服務、檢視連線、更新核心或產生中繼伺服器腳本。腳本含有認證資訊，請安全傳輸並在使用後刪除。

完整備份位於 `/root/candies-sb-backup/`，內含私鑰。還原前請先驗證。加密匯出需要 GnuPG，設定所引用的外部檔案須另外備份。

## 開發

修改 `src/` 和 `locales/` 後，執行 `python3 build.py` 及 `python3 build.py --check`，一併提交三個產生的腳本。

---

MIT
