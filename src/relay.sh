#!/usr/bin/env bash
set -euo pipefail
umask 077
# include: common
# include: language
# include: address
# include: guard

install_relay() {
    local data
    [ "$(id -u)" != "0" ] && err "必须以 root 运行" && exit 1
    data=$(printf '%s' "$1" | base64 -d)
    detect_os
    acquire_lock
    guard_reinstall
    install_deps_by_pkg
    begin_change
    save_language "$STATE"
    install_singbox_any
    UUID=$(rand_uuid)
    REALITY_KEYS=$(sing-box generate reality-keypair)
    REALITY_PK=$(awk '/PrivateKey/ {print $NF}' <<< "$REALITY_KEYS")
    REALITY_PUB=$(awk '/PublicKey/ {print $NF}' <<< "$REALITY_KEYS")
    REALITY_SID=$(sing-box generate rand 8 --hex)
    [[ -n "$UUID" && -n "$REALITY_PK" && -n "$REALITY_PUB" && -n "$REALITY_SID" ]] || return 1
    LISTEN_PORT=$(ask_port relay)
    REALITY_SNI=$(jq -er .sni <<< "$data")
    valid_domain "$REALITY_SNI" || return 1
    jq -n --argjson relay "$data" --argjson port "$LISTEN_PORT" --arg uuid "$UUID" \
        --arg key "$REALITY_PK" --arg sid "$REALITY_SID" '
        {log:{level:"info",timestamp:true},
         inbounds:[{type:"vless",listen:"::",listen_port:$port,tag:"vless-in",
           users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],
           tls:{enabled:true,server_name:$relay.sni,reality:{enabled:true,
             handshake:{server:$relay.sni,server_port:443},private_key:$key,short_id:[$sid]}}}],
         outbounds:[(($relay | del(.sni)) + {type:"shadowsocks",tag:"relay-out"}),{type:"direct",tag:"direct-out"}],
         route:{rules:[{inbound:"vless-in",action:"route",outbound:"relay-out"}]}}' > "$CONFIG_PATH"
    PUB_IP=$(get_public_ip)
    [[ "$PUB_IP" != *:* ]] || PUB_IP="[$PUB_IP]"
    RELAY_URI="vless://$UUID@$PUB_IP:$LISTEN_PORT?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$REALITY_SNI&fp=chrome&pbk=$REALITY_PUB&sid=$REALITY_SID#relay"
    printf '%s\n' "$RELAY_URI" > "$STATE/relay_uri.txt"
    apply_change install
    info "线路机安装完成，链接已保存到 $LIVE/relay_uri.txt"
    if [[ "$SHOW_SECRETS" == 1 ]]; then echo "$RELAY_URI"; fi
}
