#!/usr/bin/env bash
# Exercise the built installer in a private tree without root or service changes.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d ./test.XXXXXXXX)
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/bin" "$T/usr/bin" "$T/etc" "$T/run"
export PATH="$T/bin:$PATH"
if ! command -v sing-box >/dev/null; then
    cat > "$T/bin/sing-box" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
    "version ") echo 'sing-box version 1.14.10' ;;
    "generate reality-keypair"|"generate wg-keypair")
        echo "PrivateKey: test-private"
        echo "PublicKey: test-public" ;;
    "generate rand") echo 0123456789abcdef ;;
    "check -c") jq -e '.inbounds | type=="array"' "$3" >/dev/null ;;
    *) exit 1 ;;
esac
FAKE
    chmod +x "$T/bin/sing-box"
fi
cat > "$T/bin/ss" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$T/bin/ss"
entry=${1:-install.sh}
locale=${2:-zh_CN}
export CANDIES_LANG="$locale"
sed -e "s|/etc/sing-box|$T/etc/sing-box|g; s|/root/|$T/root/|g; s|/run/candies-sb.lock|$T/run/lock|g; s|/usr/local/bin|$T/local/bin|g; s|/usr/bin/candies-sb|$T/usr/bin/candies-sb|g" \
    -e '/^check_root$/c check_system_time() { :; }; install_deps() { :; }; svc_ctl() { return 1; }; wait_healthy() { :; }; setup_service_by_init() { :; }; service_path() { echo ./mock-unit; }; curl() { return 1; }' \
    -e 's|^ln -sf .*candies-sb$|test -x "$SB_PATH"|' \
    -e '/^install_deps$/d; /^setup_bbr$/d; /^setup_logrotate$/d' "$entry" > "$T/install.sh"
export NONINTERACTIVE=1 CUSTOM_IP=192.0.2.11 REALITY_SNI=example.com NAIVE_DOMAIN=example.org
export PROTOCOLS="ss hy2 tuic vless-reality vless-tls anytls-reality anytls-tls trojan-tls trojan-reality vmess-ws vmess-reality naive shadowtls socks http wireguard"
bash "$T/install.sh" </dev/null > "$T/log" 2>&1 || { tail -15 "$T/log"; exit 1; }
cfg="$T/etc/sing-box"
test -x "$T/local/bin/candies-sb"
bash -n "$T/local/bin/candies-sb"
jq -e '(.inbounds|length)==15 and (.endpoints|length)==1 and
  any(.inbounds[]; .tls.server_name=="example.com")' "$cfg/config.json" >/dev/null
before=$(sha256sum "$cfg/config.json" "$cfg/.config_cache")
rm "$T/local/bin/candies-sb"
bash "$T/install.sh" --panel-only </dev/null >> "$T/log" 2>&1
test -x "$T/local/bin/candies-sb"
[[ "$before" == "$(sha256sum "$cfg/config.json" "$cfg/.config_cache")" ]]
test -s "$cfg/wireguard-client.conf"
test -s "$cfg/uris.txt"
if grep -Eiq '(allow)?insecure=1' "$cfg/uris.txt"; then exit 1; fi
! grep -q 'ss://' "$T/log" || exit 1
grep -Fxq "LANG_CODE=$locale" "$cfg/.lang"
case "$locale" in
    zh_CN) grep -q '部署完成' "$T/log" ;;
    zh_TW) grep -q '部署完成' "$T/log" ;;
    ja) grep -q 'セットアップが完了' "$T/log" ;;
    en) grep -q 'deployment complete' "$T/log" ;;
esac
if bash "$T/install.sh" </dev/null > /dev/null 2>&1; then exit 1; fi
echo "PASS: $entry ($locale) noninteractive installer, all protocols, generated panel, reinstall guard"
