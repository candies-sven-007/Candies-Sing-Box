#!/usr/bin/env bash
# Functional test for Trojan/VMess/Naive/ShadowTLS/SOCKS/HTTP/WireGuard panel support.
# Uses a sandbox dir + fake sing-box; never touches /etc/sing-box or the real service.
set -u
cd "$(dirname "$0")" || exit 1
T=$(mktemp -d ./test.XXXXXXXX) || exit 1
export T
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/etc/sing-box" "$T/bin"

# ---------- fake sing-box ----------
cat > "$T/bin/sing-box" <<'FAKE'
#!/usr/bin/env bash
if [ "$1" = "check" ]; then
  shift
  f=""
  while [ $# -gt 0 ]; do case "$1" in -c) f="$2"; shift 2;; *) shift;; esac; done
  jq -e . "$f" 2>/dev/null
  exit $?
fi
if [ "$1" = "generate" ] && [ "$2" = "reality-keypair" ]; then
  echo "PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
  echo "PublicKey: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
  exit 0
fi
if [ "$1" = "generate" ] && [ "$2" = "rand" ]; then
  echo "0123456789abcdef"
  exit 0
fi
if [ "$1" = "generate" ] && [ "$2" = "wg-keypair" ]; then
  n=$(cat $T/wg-counter 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > $T/wg-counter
  echo "PrivateKey: WGPRIVATEKEY${n}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
  echo "PublicKey: WGPUBLICKEY${n}AAAAAAAAAAAAAAAAAAAAAAAAAAAA="
  exit 0
fi
echo "fake sing-box: unknown args $*" >&2
exit 1
FAKE
chmod +x "$T/bin/sing-box"
export PATH="$T/bin:$PATH"

# ---------- extract menu from the NEW install.sh, rewrite paths to sandbox ----------
START=$(grep -n "<<'SB_SCRIPT'" install.sh | head -n1 | cut -d: -f1)
END=$(grep -n '^SB_SCRIPT$' install.sh | head -n1 | cut -d: -f1)
sed -n "$((START+1)),$((END-1))p" install.sh \
  | sed "s|/etc/sing-box|$T/etc/sing-box|g; s|/root/node_names.txt|$T/node_names.txt|g; s|/run/candies-sb.lock|$T/lock|g; /^acquire_lock\$/i svc_ctl() { :; }; wait_healthy() { :; }; ss() { :; }; get_public_ip() { echo 192.0.2.1; }" \
  > "$T/candies-sb-test"
bash -n "$T/candies-sb-test" || { echo "FAIL: test menu syntax"; exit 1; }
echo "-test" > "$T/node_names.txt"

PASS=0; FAIL=0
check() { # check <label> <command...>
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS: $label"; PASS=$((PASS+1));
  else echo "FAIL: $label"; FAIL=$((FAIL+1)); fi
}
jqeq() { # jqeq <label> <jq-expr> <expected> <file>
  local label="$1" expr="$2" expected="$3" file="$4"
  local got
  got=$(jq -r "$expr" "$file" 2>/dev/null)
  if [ "$got" = "$expected" ]; then echo "PASS: $label"; PASS=$((PASS+1));
  else echo "FAIL: $label (got '$got', want '$expected')"; FAIL=$((FAIL+1)); fi
}

# ---------- initial state: VLESS-only ----------
cat > "$T/etc/sing-box/config.json" <<'JSON'
{
  "log": {"level": "info", "timestamp": true},
  "ntp": {"enabled": true, "server": "time.apple.com", "server_port": 123, "interval": "30m"},
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-in",
      "listen": "::",
      "listen_port": 45678,
      "users": [{"uuid": "11111111-2222-3333-4444-555555555555", "flow": "xtls-rprx-vision"}],
      "tls": {
        "enabled": true,
        "server_name": "addons.mozilla.org",
        "reality": {
          "enabled": true,
          "handshake": {"server": "addons.mozilla.org", "server_port": 443},
          "private_key": "ORIGINAL_PRIVATE_KEY_AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
          "short_id": ["abcdef0123456789"]
        }
      }
    }
  ],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
JSON
cat > "$T/etc/sing-box/.protocols" <<'EOF'
ENABLE_SS=false
ENABLE_HY2=false
ENABLE_TUIC=false
ENABLE_REALITY=true
ENABLE_ANYTLS=false
EOF
cat > "$T/etc/sing-box/.config_cache" <<'EOF'
ENABLE_SS=false
ENABLE_HY2=false
ENABLE_TUIC=false
ENABLE_REALITY=true
ENABLE_ANYTLS=false
REALITY_PORT=45678
REALITY_UUID=11111111-2222-3333-4444-555555555555
REALITY_PK=ORIGINAL_PRIVATE_KEY_AAAAAAAAAAAAAAAAAAAAAAAAAAA=
REALITY_SID=abcdef0123456789
REALITY_PUB=ORIGINAL_PUBLIC_KEY_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
REALITY_SNI=addons.mozilla.org
CUSTOM_IP=203.0.113.10
EOF
printf 'ORIGINAL_PUBLIC_KEY_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=' > "$T/etc/sing-box/.reality_pub"
printf 'abcdef0123456789' > "$T/etc/sing-box/.reality_sid"

run_menu() { printf '%s\n' "$@" | bash "$T/candies-sb-test" 2>&1; }


CFG="$T/etc/sing-box/config.json"
URIS="$T/etc/sing-box/uris.txt"

echo "=== Test A: add Trojan TLS+Reality, VMess WS+Reality ==="
# add menu: 6 trojan variant "1 2", 7 vmess variant "1 2"; then per protocol port+listen (vmess-ws extra path)
OUT_A=$(run_menu 4 "6 7" "1 2" "1 2" 52001 "" 52002 "" 52003 "" "" 52004 "" 0)
echo "$OUT_A" | grep -q "新协议已添加" && { echo "PASS: A shows success"; PASS=$((PASS+1)); } || { echo "FAIL: A shows success"; FAIL=$((FAIL+1)); echo "$OUT_A" | tail -20; }
jqeq "A inbound count = 5" '.inbounds | length' 5 "$CFG"
jqeq "A trojan-tls type" '.inbounds[] | select(.tag=="trojan-tls-in") | .type' "trojan" "$CFG"
jqeq "A trojan-reality reality" '.inbounds[] | select(.tag=="trojan-reality-in") | .tls.reality.enabled' "true" "$CFG"
jqeq "A vmess-ws path" '.inbounds[] | select(.tag=="vmess-ws-in") | .transport.path' "/vmess" "$CFG"
jqeq "A vmess-ws alterId" '.inbounds[] | select(.tag=="vmess-ws-in") | .users[0].alterId' "0" "$CFG"
jqeq "A vmess-reality type" '.inbounds[] | select(.tag=="vmess-reality-in") | .type' "vmess" "$CFG"
check "A uris trojan tls" grep -q '^trojan://.*security=tls' "$URIS"
check "A uris trojan reality" grep -q '^trojan://.*security=reality' "$URIS"
check "A uris vmess ws b64" grep -q '^vmess://[A-Za-z0-9+/=]' "$URIS"
check "A uris vmess reality" grep -q '^vmess://.*security=reality' "$URIS"
check "A protocols trojan" grep -q '^ENABLE_TROJAN_TLS=true$' "$T/etc/sing-box/.protocols"

echo "=== Test B: add ShadowTLS (auto SS), SOCKS, HTTP ==="
OUT_B=$(run_menu 4 "9 10 11" 52011 "" "" 52012 "" "" 52013 "" "" 52014 "" 0)
# order: ss auto-added first (port,method,listen), shadowtls (port,sni,listen), socks (port,listen), http (port,listen)
echo "$OUT_B" | grep -q "新协议已添加" && { echo "PASS: B shows success"; PASS=$((PASS+1)); } || { echo "FAIL: B shows success"; FAIL=$((FAIL+1)); echo "$OUT_B" | tail -20; }
jqeq "B ss auto added" '.inbounds[] | select(.tag=="ss-in") | .type' "shadowsocks" "$CFG"
jqeq "B shadowtls version" '.inbounds[] | select(.tag=="shadowtls-in") | .version' "3" "$CFG"
jqeq "B shadowtls detour" '.inbounds[] | select(.tag=="shadowtls-in") | .detour' "ss-in" "$CFG"
check "B shadowtls v3 users set" bash -c "jq -e '.inbounds[] | select(.tag==\"shadowtls-in\") | .users[0].password' \"$CFG\" >/dev/null"
jqeq "B socks type" '.inbounds[] | select(.tag=="socks-in") | .type' "socks" "$CFG"
jqeq "B http type" '.inbounds[] | select(.tag=="http-in") | .type' "http" "$CFG"
check "B uris shadowtls" grep -q '^shadowtls://' "$URIS"
check "B uris socks" grep -q '^socks5://' "$URIS"
check "B uris http" grep -q '^http://' "$URIS"

echo "=== Test C: Naive without domain is skipped, others unaffected ==="
BEFORE_C=$(jq '.inbounds | length' "$CFG")
OUT_C=$(run_menu 4 8 "" 0)
AFTER_C=$(jq '.inbounds | length' "$CFG")
[ "$BEFORE_C" = "$AFTER_C" ] && { echo "PASS: C naive skipped no inbound"; PASS=$((PASS+1)); } || { echo "FAIL: C naive skipped ($BEFORE_C -> $AFTER_C)"; FAIL=$((FAIL+1)); }
check "C naive flag false" grep -q '^ENABLE_NAIVE=false$' "$T/etc/sing-box/.protocols"

echo "=== Test D: Naive with domain + ACME ==="
OUT_D=$(run_menu 4 8 "naive.example.com" "" "" 52021 "" 0)
echo "$OUT_D" | grep -q "新协议已添加" && { echo "PASS: D shows success"; PASS=$((PASS+1)); } || { echo "FAIL: D shows success"; FAIL=$((FAIL+1)); echo "$OUT_D" | tail -20; }
jqeq "D naive type" '.inbounds[] | select(.tag=="naive-in") | .type' "naive" "$CFG"
jqeq "D naive acme domain" '.inbounds[] | select(.tag=="naive-in") | .tls.certificate_provider.domain[0]' "naive.example.com" "$CFG"
check "D uris naive" grep -q '^naive+https://.*naive.example.com:52021' "$URIS"

echo "=== Test E: add WireGuard endpoint ==="
OUT_E=$(run_menu 4 12 52031 0)
echo "$OUT_E" | grep -q "新协议已添加" && { echo "PASS: E shows success"; PASS=$((PASS+1)); } || { echo "FAIL: E shows success"; FAIL=$((FAIL+1)); echo "$OUT_E" | tail -20; }
jqeq "E endpoint type" '.endpoints[] | select(.tag=="wireguard-in") | .type' "wireguard" "$CFG"
jqeq "E endpoint port" '.endpoints[] | select(.tag=="wireguard-in") | .listen_port' 52031 "$CFG"
jqeq "E endpoint address" '.endpoints[] | select(.tag=="wireguard-in") | .address[0]' "10.66.66.1/24" "$CFG"
check "E client conf exists" test -f "$T/etc/sing-box/wireguard-client.conf"
check "E client conf endpoint" grep -q 'Endpoint = 203.0.113.10:52031' "$T/etc/sing-box/wireguard-client.conf"
check "E protocols wg" grep -q '^ENABLE_WIREGUARD=true$' "$T/etc/sing-box/.protocols"

echo "=== Test F: uninstall + restore WireGuard (endpoints) ==="
# menu: 5 uninstall; installed order: ss, vless, trojan-tls, trojan-reality, vmess-ws, vmess-reality, shadowtls, socks, http, naive, wireguard = 11th
OUT_F=$(run_menu 5 11 0)
echo "$OUT_F" | grep -q "已卸载 WireGuard" && { echo "PASS: F wg uninstalled"; PASS=$((PASS+1)); } || { echo "FAIL: F wg uninstalled"; FAIL=$((FAIL+1)); echo "$OUT_F" | tail -20; }
jqeq "F endpoints gone" '(.endpoints // []) | length' "0" "$CFG"
check "F wg backup exists" test -f "$T/etc/sing-box/.removed/wireguard-in.json"
# menu with backup: 4 add,5 uninstall,6 restore,7 switch
OUT_F2=$(run_menu 6 1 0)
echo "$OUT_F2" | grep -q "已恢复 WireGuard" && { echo "PASS: F wg restored"; PASS=$((PASS+1)); } || { echo "FAIL: F wg restored"; FAIL=$((FAIL+1)); echo "$OUT_F2" | tail -20; }
jqeq "F wg endpoint back" '.endpoints[] | select(.tag=="wireguard-in") | .listen_port' 52031 "$CFG"

echo "=== Test G: switch Trojan Reality -> TLS ==="
# first uninstall trojan-tls (menu 5, list: ss1 vless2 trojan-tls3), then switch (menu 7 with backup present)
run_menu 5 3 0 >/dev/null
# switch entries: vless reality->tls(1), trojan reality->tls(2), vmess ws->reality(3), vmess reality->ws(4), ss method(5)
TROJAN_PSK_BEFORE=$(jq -r '.inbounds[] | select(.tag=="trojan-reality-in") | .users[0].password' "$CFG")
OUT_G=$(run_menu 7 3 0)
echo "$OUT_G" | grep -q "Trojan Reality → Trojan TLS" && { echo "PASS: G switched"; PASS=$((PASS+1)); } || { echo "FAIL: G switched"; FAIL=$((FAIL+1)); echo "$OUT_G" | tail -20; }
jqeq "G trojan-reality gone" '[.inbounds[] | select(.tag=="trojan-reality-in")] | length' "0" "$CFG"
jqeq "G trojan-tls port preserved" '.inbounds[] | select(.tag=="trojan-tls-in") | .listen_port' 52002 "$CFG"
jqeq "G trojan psk preserved" '.inbounds[] | select(.tag=="trojan-tls-in") | .users[0].password' "$TROJAN_PSK_BEFORE" "$CFG"

echo ""
echo "=========================="
echo "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" = "0" ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"
[ "$FAIL" = "0" ]
