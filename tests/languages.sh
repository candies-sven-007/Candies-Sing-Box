#!/usr/bin/env bash
# Confirm the three entry points deliver the same panel and never reset old nodes.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d ./test.XXXXXXXX)
trap 'rm -rf -- "$T"' EXIT
unset CANDIES_LANG LANG_CODE NONINTERACTIVE
mkdir -p "$T"/{state,bin,root}
export PATH="$T/bin:$PATH"
for name in sing-box ss; do
    printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/$name"
    chmod +x "$T/bin/$name"
done
# A legacy install may only have the five original tags and LANG_CODE.
jq -n '{inbounds:["ss-in","hy2-in","tuic-in","vless-in","anytls-in"] |
  to_entries | map({tag:.value, listen_port:(45000+.key), users:[{uuid:"legacy"}]}) |
  .[0] += {method:"aes-128-gcm",password:"legacy-test"}}' > "$T/state/config.json"
echo 'CUSTOM_IP=192.0.2.1' > "$T/state/.config_cache"
echo 'LANG_CODE=ja' > "$T/state/.lang"
before=$(sha256sum "$T/state/config.json" "$T/state/.config_cache")
for entry in install.sh install-multilingual.sh update-menu.sh; do
    sed -e "s|/etc/sing-box|$T/state|g; s|/usr/local/bin|$T/bin|g; s|/root/|$T/root/|g; s|/run/candies-sb.lock|$T/lock|g" \
        -e 's/$(id -u)/0/g' -e '/^ln -sf /d' "$entry" > "$T/$entry"
    bash "$T/$entry" --panel-only </dev/null > "$T/log" 2>&1 || { tail "$T/log"; exit 1; }
    if [[ "$entry" == install.sh ]]; then cp "$T/bin/candies-sb" "$T/expected"; fi
    cmp "$T/bin/candies-sb" "$T/expected"
done
panel="$T/bin/candies-sb"
bash "$T/update-menu.sh" "$T/install-multilingual.sh"
cmp "$panel" "$T/expected"
if bash "$T/update-menu.sh" "$T/state/config.json" 2> "$T/error"; then exit 1; fi
grep -q '有効な管理パネルがありません' "$T/error"
[[ "$(bash "$T/update-menu.sh" --help)" == *'[install.sh]'* ]]
[[ "$(bash "$panel" --help)" != *--panel-only* ]]
cmp "$panel" "$T/expected"
grep -qx 'LANG_CODE=ja' "$T/state/.lang"
bash "$panel" <<<0 > "$T/menu"
grep -q '接続リンクを表示' "$T/menu"
# Generate through the actual menu. Run just the initialization with a
# different saved language on the target, never the installer itself.
opt=$(awk '/中継インストーラーを生成/ {print $1}' "$T/menu")
[[ -n "$opt" ]]
printf '%s\n0\n' "${opt%)}" | bash "$panel" > "$T/menu"
generated=("$T"/root/relay-install.*.sh)
[[ -s "${generated[0]}" ]]
bash -n "${generated[0]}"
grep -qx 'relay_language=ja' "${generated[0]}"
sed '/^install_relay "/,$d' "${generated[0]}" > "$T/relay"
printf '%s\n' 'printf "%s\n" "$LANG_CODE"' >> "$T/relay"
printf 'LANG_CODE=en\ntouch %s/unsafe\n' "$T" > "$T/state/.lang"
[[ "$(bash "$T/relay")" == ja ]]
[[ "$(bash "$T/relay" --lang zh_TW)" == zh_TW ]]
[[ "$(CANDIES_LANG=zh_CN bash "$T/relay")" == zh_CN ]]
bash "$panel" <<<0 > "$T/menu"
[[ ! -e "$T/unsafe" ]]
grep -q 'View client links' "$T/menu"
opt=$(awk '/Change language/ {print $1}' "$T/menu")
printf '%s\n2\n0\n' "${opt%)}" | bash "$panel" > "$T/menu"
grep -q '檢視協定連結' "$T/menu"
grep -qx 'LANG_CODE=zh_TW' "$T/state/.lang"

for locale in zh_CN zh_TW ja en; do
    bash "$panel" --lang "$locale"
    grep -qx "LANG_CODE=$locale" "$T/state/.lang"
    printf '4\n\n0\n' | bash "$panel" > "$T/menu" 2>&1
    grep -q 'WireGuard' "$T/menu"
    case "$locale" in
        zh_CN) grep -q '查看协议链接' "$T/menu" ;;
        zh_TW) grep -q '檢視協定連結' "$T/menu" ;;
        ja) grep -q '接続リンクを表示' "$T/menu" ;;
        en) grep -q 'View client links' "$T/menu"
            if grep -qE '已安装|安装|配置|请输入|取消|协议|端口' "$T/menu"; then exit 1; fi ;;
    esac
done
if bash "$panel" --lang invalid; then exit 1; fi
grep -qx 'LANG_CODE=en' "$T/state/.lang"
# Interactively select Japanese, then cancel reinstall. Neither action writes state.
printf '3\nno\n' | bash "$T/install-multilingual.sh" > "$T/log" 2>&1
grep -q '日本語' "$T/log"
grep -q 'キャンセル' "$T/log"
grep -qx 'LANG_CODE=en' "$T/state/.lang"
[[ "$before" == "$(sha256sum "$T/state/config.json" "$T/state/.config_cache")" ]]
echo "PASS: four locales, language switch, legacy state, relay language, standalone updater and cancellation"
