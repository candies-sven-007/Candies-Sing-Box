[English](../README.md) · [简体中文](README_CN.md) · [繁體中文](README_TW.md) · [日本語](README_JP.md)

# Candies Sing-box 多协议部署与管理

两个安装入口共用一套源码，支持 16 种协议及变体。安装器、管理面板和线路机脚本都支持简体中文、繁體中文、日本語和 English。默认核心版本为 1.14.10。

## 已有服务器

以 root 执行以下命令，只更新面板，保留端口、密码、UUID、密钥和运行中的服务。旧面板会备份在 `/usr/local/bin/` 下。重新安装会重置凭据并使旧链接失效。

```bash
curl -fsSL --retry 3 -o /root/update-menu.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/update-menu.sh &&
bash /root/update-menu.sh
```

执行 `candies-sb` 打开面板。可在菜单底部切换语言，或执行 `candies-sb --lang zh_CN` 保存简体中文设置后重新打开面板。旧版的语言选择会自动保留。

## 全新安装

使用 Bash 4.2 或更高版本，以 root 运行。先选择语言，再输入协议编号，多个编号用空格分隔。

```bash
curl -fsSL --retry 3 -o /root/install-multilingual.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/install-multilingual.sh &&
bash /root/install-multilingual.sh
```

- `install.sh` 跳过语言选择。两个入口均支持 `--lang zh_CN`、`--lang zh_TW`、`--lang ja`、`--lang en` 和 `--panel-only`。
- 无人值守安装请设置 `NONINTERACTIVE=1`、`CANDIES_LANG=zh_CN` 和 `PROTOCOLS`。协议标识见下表。服务器不需要 Python。
- 安装前核对发布文件 SHA-256 和版本，应用前检查配置，重启后验证服务和监听端口。
- 客户端链接保存在 `/etc/sing-box/uris.txt`，通过面板查看。使用自签证书时，请在客户端信任证书或固定指纹。

## 支持的协议和变体

| 协议 | `PROTOCOLS` |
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

## 管理与恢复

运行 `candies-sb` 可新增、卸载、恢复或切换协议，修改端口和配置，控制服务，查看连接，更新核心或生成线路机脚本。线路机脚本包含凭据，请安全传输并在使用后删除。

完整备份位于 `/root/candies-sb-backup/`，包含私钥。恢复前请校验。加密导出需要 GnuPG，配置引用的外部文件请另行备份。

## 开发

修改 `src/` 和 `locales/` 后，执行 `python3 build.py` 和 `python3 build.py --check`，一起提交三个生成脚本。详见[安装、升级和备份恢复说明](INSTALLER_CN.md)。

---

MIT
