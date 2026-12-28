#!/usr/bin/env bash
set -euo pipefail
umask 077
# include: common
# include: address
[ "$(id -u)" != "0" ] && err "必须以 root 运行" && exit 1
# 重跑守卫：已有配置时警告凭据重置，输入 yes 才继续（FORCE_REINSTALL=1 跳过）
guard_reinstall() {
    if [ -s /etc/sing-box/config.json ] && [ "${FORCE_REINSTALL:-0}" != "1" ]; then
        warn "检测到已有配置 /etc/sing-box/config.json"
        warn "重跑安装会重置全部密码/UUID/密钥，现有节点链接将全部作废！"
        warn "只想加协议请用 candies-sb 面板的「添加新协议」，不要重跑安装器。"
        local confirm=""
        if [ "$NONINTERACTIVE" = "1" ]; then
            err "非交互模式下拒绝覆盖已有配置（确需重装请设 FORCE_REINSTALL=1）"
            exit 1
        fi
        read -p "确认重装并作废现有链接？输入 yes 继续: " confirm
        if [ "$confirm" != "yes" ]; then
            info "已取消，未做任何修改"
            exit 0
        fi
    fi
}

install_relay() {
    local data
    data=$(printf '%s' "$1" | base64 -d)
    detect_os
    acquire_lock
    guard_reinstall
    install_deps_by_pkg
    begin_change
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
