generate_uris() {
    read_config || return 1
    local PUB_IP suffix out
    PUB_IP="${CUSTOM_IP:-$(get_public_ip)}"
    suffix=$(cat "$STATE/.node_names" 2>/dev/null || cat /root/node_names.txt 2>/dev/null || true)
    local UUID="${REALITY_UUID:-}"
    local PORT_ANYTLS="${ANYTLS_PORT:-}"
    local PORT_ANYTLS_TLS="${ANYTLS_TLS_PORT:-}"
    local PORT_HTTP="${HTTP_PORT:-}"
    local PORT_HY2="${HY2_PORT:-}"
    local PORT_NAIVE="${NAIVE_PORT:-}"
    local PORT_REALITY="${REALITY_PORT:-}"
    local PORT_SHADOWTLS="${SHADOWTLS_PORT:-}"
    local PORT_SOCKS="${SOCKS_PORT:-}"
    local PORT_SS="${SS_PORT:-}"
    local PORT_TROJAN_REALITY="${TROJAN_REALITY_PORT:-}"
    local PORT_TROJAN_TLS="${TROJAN_TLS_PORT:-}"
    local PORT_TUIC="${TUIC_PORT:-}"
    local PORT_VLESS_TLS="${VLESS_TLS_PORT:-}"
    local PORT_VMESS_REALITY="${VMESS_REALITY_PORT:-}"
    local PORT_VMESS_WS="${VMESS_WS_PORT:-}"
    local PSK_HY2="${HY2_PSK:-}"
    local PSK_SHADOWTLS="${SHADOWTLS_PSK:-}"
    local PSK_SS="${SS_PSK:-}"
    local PSK_TROJAN_REALITY="${TROJAN_REALITY_PSK:-}"
    local PSK_TROJAN_TLS="${TROJAN_TLS_PSK:-}"
    local PSK_TUIC="${TUIC_PSK:-}"
    local UUID_TUIC="${TUIC_UUID:-}"
    local UUID_VLESS_TLS="${VLESS_TLS_UUID:-}"
    local UUID_VMESS_REALITY="${VMESS_REALITY_UUID:-}"
    local UUID_VMESS_WS="${VMESS_WS_UUID:-}"

    local VLESS_FLOW VLESS_TRANSPORT VLESS_WS_PATH VLESS_GRPC_SERVICE
    local transport
    transport=$(jq -c '[.inbounds[]? | select(.tag=="vless-in" or .tag=="vless-tls-in")][0] // {}' "$CONFIG_PATH")
    VLESS_FLOW=$(jq -r '.users[0].flow // empty' <<< "$transport")
    VLESS_TRANSPORT=$(jq -r '.transport.type // "tcp"' <<< "$transport")
    VLESS_WS_PATH=$(jq -r '.transport.path // "/vless"' <<< "$transport")
    VLESS_GRPC_SERVICE=$(jq -r '.transport.service_name // "GunService"' <<< "$transport")
    out=$(mktemp "$STATE/.uris.XXXXXXXX") || return 1
    render_links > "$out" && chmod 600 "$out" && mv -f "$out" "$STATE/uris.txt"
}
