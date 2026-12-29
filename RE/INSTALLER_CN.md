# 安装、升级和恢复

`install.sh` 和 `install-multilingual.sh` 使用相同的安装、管理和恢复逻辑。后者会在交互安装时先显示语言菜单。两个入口均可通过 `--lang zh_CN`、`--lang zh_TW`、`--lang ja` 或 `--lang en` 直接指定语言。无人值守安装也可设置 `CANDIES_LANG=en`。

面板从 `/etc/sing-box/.lang` 读取语言，兼容旧版的 `LANG_CODE=ja` 等设置。可在面板底部切换语言，也可运行 `candies-sb --lang ja` 保存后退出，再运行 `candies-sb` 进入日语面板。生成的线路机脚本继承面板语言，运行时可用 `--lang` 覆盖。

## 已有服务器只更新管理面板

当前机器需要已有非空的 `/etc/sing-box/config.json`，并安装 sing-box、jq、openssl 和 ss。在 root 终端使用独立更新脚本即可。

```bash
curl -fsSL --retry 3 -o /root/update-menu.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/refs/heads/main/update-menu.sh &&
bash /root/update-menu.sh
```

更新前会检查新面板的 Bash 语法，并将已有面板备份为 `/usr/local/bin/candies-sb.bak.*`。若要从可信的本地安装包提取面板，可在两个文件所在目录运行 `bash update-menu.sh ./install-multilingual.sh`。

也可以用任一安装入口的 `--panel-only` 选项完成同样的操作。

```bash
curl -fsSL --retry 3 -o /root/candies-install.sh https://raw.githubusercontent.com/candies-sven-007/Candies-Sing-Box/main/install.sh &&
bash /root/candies-install.sh --panel-only
```

这个选项只更新 `/usr/local/bin/candies-sb` 和快捷方式，不重启服务，不改配置、不换密码。运行 `candies-sb` 可查看节点链接。更换核心版本前，先在“完整备份、校验、恢复、加密导出”里做一次备份。

## 首次安装

确认机器环境和下载内容后，以 root 运行 `bash /root/candies-install.sh`。使用 Bash 4.2 或更高版本。依赖由系统包管理器安装。新安装和面板升级使用 GitHub Release 的 Linux 压缩包，验证 GitHub 发布信息里的 SHA-256、架构对应的文件名及实际版本。默认核心版本为 1.14.10。已有同版本核心可选择复用。

使用 `SINGBOX_VERSION=x.y.z` 指定稳定版本，或用 `SINGBOX_VERSION=latest` 请求最新稳定版。更新后的二进制放在 `/usr/local/bin/sing-box`。原系统安装包仍在，服务会指向经过校验的文件。发布信息缺少摘要、GitHub API 限流、下载或验证失败时停止。摘要来自 GitHub 同一发布渠道，不能替代独立签名验证。

下面是无人值守配置示例。请将示例域名换成自己的服务器地址。

```bash
NONINTERACTIVE=1 PROTOCOLS="ss hy2" CUSTOM_IP=server.example.org \
  SINGBOX_PORT_SS=24430 SINGBOX_PORT_HY2=24431 bash /root/candies-install.sh
```

- 非交互模式请指定 `PROTOCOLS`。已有配置时默认拒绝重装。强制重装会重置现有节点凭据。
- 安装完成后，链接保存在 `/etc/sing-box/uris.txt`，默认不写入安装日志。仅在可信终端用 `SHOW_SECRETS=1` 显示。线路机脚本也包含凭据，请安全传输，用完删除。
- 共享 TLS 证书可用 `TLS_CERT`、`TLS_KEY`、`TLS_SNI` 指定。安装时将证书和私钥复制到托管目录，续期后需同步更新。NaiveProxy 单独配置证书。
- 默认链接启用证书验证。自签证书需要在客户端导入信任或固定证书指纹。确需旧链接兼容参数时可在受信环境运行 `ALLOW_INSECURE=1 candies-sb`，选择查看链接。关闭验证会降低安全性。
- 修改协议和升级时会检查配置，在重启后连续确认服务与监听状态。检查的是本机端口，云安全组、外部网络和客户端握手需另行验证。

## 备份与恢复

完整备份位于 `/root/candies-sb-backup/`，包含托管配置、协议状态、证书、已移除的协议记录和 WireGuard 客户端文件等。备份包含明文私钥。导出时可用 GnuPG 对压缩包进行对称加密。只恢复自己保管的可信备份，校验清单用于检测文件缺失或变化。

恢复到另一台机器时，先安装匹配的核心和面板，将解密后的备份目录放入上述目录，限制为 root 可读，再在面板中校验、恢复。请检查公网地址和外部证书路径。用户单独指定的外部文件、包管理器状态和系统网络设置不在配置备份中。卸载前自动创建并校验完整备份。手动完整备份会一直保留，面板支持按编号清理。另保留最近 5 份带时间戳的 JSON 副本。

## 贡献代码

修改 `src/` 模块或 `locales/` 翻译后执行以下检查，将三个生成脚本和源码一起提交。构建需要 Python 3，部署不依赖 Python。

```bash
python3 build.py
python3 build.py --check
for script in install.sh install-multilingual.sh update-menu.sh; do
  bash -n "$script" && shellcheck -S error -s bash "$script" || exit 1
done
for lang in zh_CN zh_TW ja en; do
  bash tests/install.sh install-multilingual.sh "$lang" || exit 1
done
for suite in tests/*.sh test-*.sh; do bash "$suite" || exit 1; done
```

常规测试使用临时目录和模拟服务控制。Linux x86-64 上可额外运行 `RUN_RELEASE_TEST=1 bash tests/linux-release.sh`，下载固定摘要的核心并在回环地址验证 TCP 和 UDP。升级默认版本时同步核对发布摘要和该测试。
