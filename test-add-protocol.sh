#!/usr/bin/env bash
# Functional test for the new "add protocol" menu feature.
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

echo "=== Test A: add SS to VLESS-only config ==="
OUT_A=$(run_menu 4 1 "" "" "" "" 0)
echo "$OUT_A" | grep -q "新协议已添加" && echo "PASS: A shows success" && PASS=$((PASS+1)) || { echo "FAIL: A shows success"; FAIL=$((FAIL+1)); }
jqeq "A inbound count = 2" '.inbounds | length' 2 "$T/etc/sing-box/config.json"
jqeq "A vless uuid unchanged" '.inbounds[] | select(.type=="vless") | .users[0].uuid' "11111111-2222-3333-4444-555555555555" "$T/etc/sing-box/config.json"
jqeq "A vless private_key unchanged" '.inbounds[] | select(.type=="vless") | .tls.reality.private_key' "ORIGINAL_PRIVATE_KEY_AAAAAAAAAAAAAAAAAAAAAAAAAAA=" "$T/etc/sing-box/config.json"
jqeq "A ss inbound exists" '.inbounds[] | select(.type=="shadowsocks") | .tag' "ss-in" "$T/etc/sing-box/config.json"
jqeq "A ss method default" '.inbounds[] | select(.type=="shadowsocks") | .method' "2022-blake3-aes-128-gcm" "$T/etc/sing-box/config.json"
check "A .protocols ENABLE_SS=true" grep -q '^ENABLE_SS=true$' "$T/etc/sing-box/.protocols"
check "A cache has SS_PORT" grep -q '^SS_PORT=' "$T/etc/sing-box/.config_cache"
check "A cache ENABLE_SS=true" grep -q '^ENABLE_SS=true$' "$T/etc/sing-box/.config_cache"
check "A uris.txt has ss link" grep -q '^ss://' "$T/etc/sing-box/uris.txt"
check "A uris.txt still has vless link" grep -q '^vless://' "$T/etc/sing-box/uris.txt"
check "A backup exists" test -f "$T/etc/sing-box/config.json.bak"

echo "=== Test B: add HY2 + TUIC ==="
OUT_B=$(run_menu 4 "2 3" "" "" "" "" "" "" "" "" "" "" "" 0)
echo "$OUT_B" | grep -q "新协议已添加" && echo "PASS: B shows success" && PASS=$((PASS+1)) || { echo "FAIL: B shows success"; FAIL=$((FAIL+1)); }
jqeq "B inbound count = 4" '.inbounds | length' 4 "$T/etc/sing-box/config.json"
jqeq "B hy2 inbound exists" '.inbounds[] | select(.type=="hysteria2") | .tag' "hy2-in" "$T/etc/sing-box/config.json"
jqeq "B tuic inbound exists" '.inbounds[] | select(.type=="tuic") | .tag' "tuic-in" "$T/etc/sing-box/config.json"
check "B certs generated" test -f "$T/etc/sing-box/certs/fullchain.pem"
check "B uris.txt has hy2 link" grep -q '^hy2://' "$T/etc/sing-box/uris.txt"
check "B uris.txt has tuic link" grep -q '^tuic://' "$T/etc/sing-box/uris.txt"
check "B .protocols ENABLE_HY2" grep -q '^ENABLE_HY2=true$' "$T/etc/sing-box/.protocols"
check "B .protocols ENABLE_TUIC" grep -q '^ENABLE_TUIC=true$' "$T/etc/sing-box/.protocols"

echo "=== Test C: add already-installed SS again (no change) ==="
BEFORE_C=$(md5sum "$T/etc/sing-box/config.json" | cut -d' ' -f1)
OUT_C=$(run_menu 4 1 0)
echo "$OUT_C" | grep -q "SS 已安装" && echo "PASS: C warns already installed" && PASS=$((PASS+1)) || { echo "FAIL: C warns already installed"; FAIL=$((FAIL+1)); }
AFTER_C=$(md5sum "$T/etc/sing-box/config.json" | cut -d' ' -f1)
[ "$BEFORE_C" = "$AFTER_C" ] && echo "PASS: C config unchanged" && PASS=$((PASS+1)) || { echo "FAIL: C config unchanged"; FAIL=$((FAIL+1)); }

echo "=== Test D: fresh SS-only config, add VLESS (key generation path) ==="
cat > "$T/etc/sing-box/config.json" <<'JSON'
{
  "log": {"level": "info", "timestamp": true},
  "ntp": {"enabled": true, "server": "time.apple.com", "server_port": 123, "interval": "30m"},
  "inbounds": [
    {"type": "shadowsocks", "listen": "::", "listen_port": 33333, "method": "2022-blake3-aes-128-gcm", "password": "OLDPASS", "tag": "ss-in"}
  ],
  "outbounds": [{"type": "direct", "tag": "direct-out"}]
}
JSON
cat > "$T/etc/sing-box/.protocols" <<'EOF'
ENABLE_SS=true
ENABLE_HY2=false
ENABLE_TUIC=false
ENABLE_REALITY=false
ENABLE_ANYTLS=false
EOF
cat > "$T/etc/sing-box/.config_cache" <<'EOF'
ENABLE_SS=true
ENABLE_HY2=false
ENABLE_TUIC=false
ENABLE_REALITY=false
ENABLE_ANYTLS=false
SS_PORT=33333
SS_PSK=OLDPASS
SS_METHOD=2022-blake3-aes-128-gcm
CUSTOM_IP=203.0.113.10
EOF
rm -f "$T/etc/sing-box/.reality_pub" "$T/etc/sing-box/.reality_sid"
OUT_D=$(run_menu 4 4 1 "" "" "" "" "" 0)
echo "$OUT_D" | grep -q "新协议已添加" && echo "PASS: D shows success" && PASS=$((PASS+1)) || { echo "FAIL: D shows success"; FAIL=$((FAIL+1)); }
jqeq "D inbound count = 2" '.inbounds | length' 2 "$T/etc/sing-box/config.json"
jqeq "D ss password unchanged" '.inbounds[] | select(.type=="shadowsocks") | .password' "OLDPASS" "$T/etc/sing-box/config.json"
jqeq "D vless uses generated private key" '.inbounds[] | select(.type=="vless") | .tls.reality.private_key' "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" "$T/etc/sing-box/config.json"
jqeq "D vless uses generated sid" '.inbounds[] | select(.type=="vless") | .tls.reality.short_id[0]' "0123456789abcdef" "$T/etc/sing-box/config.json"
check "D .reality_pub written" test -f "$T/etc/sing-box/.reality_pub"
check "D uris.txt vless link has generated pbk" grep -q 'pbk=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=' "$T/etc/sing-box/uris.txt"
check "D uris.txt vless link has generated sid" grep -q 'sid=0123456789abcdef' "$T/etc/sing-box/uris.txt"

echo "=== Test E: add AnyTLS to VLESS config (key reuse path) ==="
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
OUT_E=$(run_menu 4 5 1 "" "" "" 0)
echo "$OUT_E" | grep -q "新协议已添加" && echo "PASS: E shows success" && PASS=$((PASS+1)) || { echo "FAIL: E shows success"; FAIL=$((FAIL+1)); }
jqeq "E anytls reuses vless private key" '.inbounds[] | select(.type=="anytls") | .tls.reality.private_key' "ORIGINAL_PRIVATE_KEY_AAAAAAAAAAAAAAAAAAAAAAAAAAA=" "$T/etc/sing-box/config.json"
jqeq "E anytls reuses vless sid" '.inbounds[] | select(.type=="anytls") | .tls.reality.short_id[0]' "abcdef0123456789" "$T/etc/sing-box/config.json"
check "E uris.txt has anytls link" grep -q '^anytls://' "$T/etc/sing-box/uris.txt"
check "E anytls link has original pbk" grep -q 'pbk=ORIGINAL_PUBLIC_KEY_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=' "$T/etc/sing-box/uris.txt"
check "E uris.txt has vless link with uuid" grep -q 'vless://11111111-2222-3333-4444-555555555555@' "$T/etc/sing-box/uris.txt"

echo ""
echo "=========================="
echo "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" = 0 ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"

[ "$FAIL" = 0 ]
