#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d ./test.XXXXXXXX)
trap 'rm -rf -- "$T"' EXIT
umask 077
sed -n "/^cat .*<<'SB_SCRIPT'$/,/^SB_SCRIPT$/p" install.sh | sed '1d;$d' > "$T/panel"
sed -n "/^ *cat .*<<'RELAY_EOF'$/,/^RELAY_EOF$/p" "$T/panel" | sed '1d;$d' > "$T/relay"
for f in install.sh "$T/panel" "$T/relay"; do test -s "$f"; bash -n "$f"; done
sed -e '/^acquire_lock$/,$d' -e "s|/etc/sing-box|$T/config|g; s|/root/|$T/root/|g" "$T/panel" > "$T/lib"
source "$T/lib"
INIT_SYS=systemd
[[ "$(service_path)" == /etc/systemd/system/sing-box.service ]]
INIT_SYS=runit
[[ "$(service_path)" == /etc/sv/sing-box/run ]]
NONINTERACTIVE=1
prompt -p test input
[[ -z "$input" ]]
printf 'ID=debian\n' > "$T/os"
OS_RELEASE_FILE="$T/os" detect_os
[[ "$OS_ID" == debian ]]
NONINTERACTIVE=0
[[ "$(printf 'invalid\n::1\n' | ask_listen_addr)" == ::1 ]]
for address in :: 2001:db8::1 192.0.2.1 ::ffff:127.0.0.1; do valid_ip "$address"; done
for address in 400.1.1.1 123 ::a::b 1:2:3; do if valid_ip "$address"; then exit 1; fi; done
for port in 0 65536 -1 1.5 0x20 0123; do if valid_port "$port"; then exit 1; fi; done
valid_port 65535
valid_port_range 10000-20000
for bad in 8080 0-1 65535-65536 10000-9999; do
    if valid_port_range "$bad"; then exit 1; fi
done
[[ "$(url_encode '/a?x&y=2')" == "%2Fa%3Fx%26y%3D2" ]]
echo "PASS: Bash syntax, noninteractive file reads, address, URI and port validation"

ss() { echo 'udp UNCONN 0 0 *:55001 *:* users:(("sing-box",pid=11,fd=3))'; }
svc_ctl() { :; }
INIT_SYS=sysv
EXPECTED_PORTS="udp 55001"
health_sample
EXPECTED_PORTS="tcp 55001"
if health_sample; then exit 1; fi
TX=$T
if port_available 55001; then exit 1; fi
[[ "$(ask_port test 55002)" == 55002 ]]
if port_available 55002; then exit 1; fi
TX=""
printf abc > "$T/archive"
verify_digest "$T/archive" sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
echo bad >> "$T/archive"
if verify_digest "$T/archive" sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad; then exit 1; fi
echo "PASS: UDP, reservations, TCP mismatch and digest rejection"

mkdir -p "$LIVE"/{certs,.removed} "$T/bin"
export PATH="$T/bin:$PATH"
cat > "$T/bin/sing-box" <<'FAKE'
#!/usr/bin/env bash
if [[ $1 == version ]]; then echo 'sing-box version 1.14.10'; else jq -e '.valid' "$3" >/dev/null; fi
FAKE
chmod +x "$T/bin/sing-box"
echo '{"valid":true,"inbounds":[]}' > "$CONFIG_PATH"
echo old > "$CACHE_FILE"
echo old > "$PROTOCOL_FILE"
echo old > "$LIVE/.removed/node.json"
echo old > "$LIVE/certs/privkey.pem"
echo old > "$LIVE/wireguard-client.conf"
wait_healthy() { grep -q old "$LIVE/.config_cache"; }
for valid in false true; do
    set +e
    (
        set -e
        begin_change
        echo "{\"valid\":$valid,\"inbounds\":[]}" > "$CONFIG_PATH"
        echo bad > "$CACHE_FILE"
        echo bad > "$PROTOCOL_FILE"
        rm -f "$REMOVED_DIR/node.json" "$STATE/wireguard-client.conf"
        echo bad > "$STATE/certs/privkey.pem"
        apply_change restart
    )
    rc=$?
    set -e
    [[ "$rc" != 0 ]]
    for f in .config_cache .protocols .removed/node.json certs/privkey.pem wireguard-client.conf; do
        grep -qx old "$LIVE/$f"
    done
    jq -e '.valid' "$CONFIG_PATH" >/dev/null
done
full_backup
verify_backup "$LAST_BACKUP"
echo bad >> "$LAST_BACKUP/data/.config_cache"
if verify_backup "$LAST_BACKUP"; then exit 1; fi
echo "PASS: invalid candidate, failed restart, full rollback and backup tamper detection"
