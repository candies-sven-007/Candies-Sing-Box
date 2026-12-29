[English](../README.md) · [简体中文](README_CN.md) · [繁體中文](README_TW.md) · [日本語](README_JP.md)

# Candies Sing-box のインストールと管理

2 つのインストーラーは同じソースから生成され、16 種類のプロトコルと構成に対応します。インストーラー、管理パネル、中継サーバー用スクリプトは日本語、簡体字中国語、繁体字中国語、英語で使用できます。既定のバージョンは 1.14.10 です。

## 既存のサーバー

root で次のコマンドを実行すると、管理パネルのみを更新できます。ポート、パスワード、UUID、鍵、実行中のサービスはそのままです。旧パネルは `/usr/local/bin/` にバックアップされます。再インストールすると認証情報が変わり、既存のリンクは無効になります。

```bash
curl -fsSL --retry 3 -o /root/update-menu.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/update-menu.sh &&
bash /root/update-menu.sh
```

`candies-sb` でパネルを開き、メニューの下部で言語を選択します。`candies-sb --lang ja` で日本語を保存してから再度パネルを開くこともできます。旧版で選択した言語は引き継がれます。

## 新規インストール

Bash 4.2 以降を使用して root で実行します。言語を選択してから、プロトコルの番号をスペース区切りで入力してください。

```bash
curl -fsSL --retry 3 -o /root/install-multilingual.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/install-multilingual.sh &&
bash /root/install-multilingual.sh
```

- `install.sh` は言語メニューを省略します。どちらのインストーラーでも `--lang ja`、`--lang zh_CN`、`--lang zh_TW`、`--lang en`、`--panel-only` を指定できます。
- 自動インストールでは `NONINTERACTIVE=1`、`CANDIES_LANG=ja`、`PROTOCOLS` を設定します。識別子は下表を参照してください。サーバーに Python は不要です。
- インストール前に SHA-256 とバージョンを検証し、設定の適用前に構文を、再起動後にサービスと待ち受けポートを確認します。
- 接続リンクは `/etc/sing-box/uris.txt` に保存されます。管理パネルから確認できます。自己署名証明書の場合はクライアントで証明書を信頼するかフィンガープリントを固定してください。

## 対応プロトコル

| プロトコル | `PROTOCOLS` |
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

## 管理と復元

`candies-sb` からプロトコルの追加、削除、復元、種類の変更、ポートの変更、設定の編集、サービスの操作、接続の確認、コアの更新、中継サーバー用スクリプトの生成ができます。中継用スクリプトには認証情報が含まれるため、安全に転送し、使用後に削除してください。

完全バックアップは `/root/candies-sb-backup/` に保存され、秘密鍵を含みます。復元前に検証してください。暗号化エクスポートには GnuPG が必要です。外部ファイルは別途バックアップしてください。

## 開発

`src/` と `locales/` を編集し、`python3 build.py` と `python3 build.py --check` を実行して、生成された 3 つのスクリプトをまとめてコミットしてください。

---

MIT
