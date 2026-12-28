# WireGuard 密钥对（服务端 + 预置 peer），客户端配置写 $STATE/wireguard-client.conf
generate_wg_keys() {
    local out
    if command -v sing-box >/dev/null 2>&1 && out=$(sing-box generate wg-keypair 2>/dev/null) && [ -n "$out" ]; then
        WG_SERVER_PK=$(echo "$out" | grep -i private | awk '{print $NF}' | tr -d '\r')
        WG_SERVER_PUB=$(echo "$out" | grep -i public | awk '{print $NF}' | tr -d '\r')
        out=$(sing-box generate wg-keypair 2>/dev/null)
        WG_PEER_PK=$(echo "$out" | grep -i private | awk '{print $NF}' | tr -d '\r')
        WG_PEER_PUB=$(echo "$out" | grep -i public | awk '{print $NF}' | tr -d '\r')
    elif command -v wg >/dev/null 2>&1; then
        WG_SERVER_PK=$(wg genkey); WG_SERVER_PUB=$(echo "$WG_SERVER_PK" | wg pubkey)
        WG_PEER_PK=$(wg genkey); WG_PEER_PUB=$(echo "$WG_PEER_PK" | wg pubkey)
    else
        err "无 sing-box/wg，无法生成 WireGuard 密钥"
        return 1
    fi
    [[ -n "$WG_SERVER_PK" && -n "$WG_PEER_PK" && -n "$WG_SERVER_PUB" && -n "$WG_PEER_PUB" ]] || return 1
    export WG_SERVER_PK WG_SERVER_PUB WG_PEER_PK WG_PEER_PUB
}
