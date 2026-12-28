read_config() {
    if [ ! -f "$CONFIG_PATH" ]; then
        err "未找到配置文件: $CONFIG_PATH"
        return 1
    fi

    # 加载 .protocols / .config_cache：逐行解析白名单键，绝不 source 执行文件内容
    PROTOCOL_FILE="$STATE/.protocols"
    load_kv_file() {
        local file="$1" line k v
        [ -f "$file" ] || return 0
        while IFS= read -r line || [ -n "$line" ]; do
            k="${line%%=*}"; v="${line#*=}"
            [ "$k" = "$line" ] && continue
            case "$k" in
                ENABLE_SS|ENABLE_HY2|ENABLE_TUIC|ENABLE_REALITY|ENABLE_ANYTLS|ENABLE_VLESS_TLS|ENABLE_ANYTLS_TLS|\
                ENABLE_TROJAN_TLS|ENABLE_TROJAN_REALITY|ENABLE_VMESS_WS|ENABLE_VMESS_REALITY|\
                ENABLE_NAIVE|ENABLE_SHADOWTLS|ENABLE_SOCKS|ENABLE_HTTP|ENABLE_WIREGUARD|\
                SS_PORT|SS_PSK|SS_METHOD|SS_PLUGIN|SS_LISTEN|HY2_PORT|HY2_PSK|HY2_OBFS|HY2_OBFS_PSK|\
                HY2_UP_MBPS|HY2_DOWN_MBPS|HY2_MPORT|HY2_LISTEN|\
                TUIC_PORT|TUIC_UUID|TUIC_PSK|TUIC_CC|TUIC_ZERO_RTT|TUIC_HEARTBEAT|TUIC_LISTEN|\
                REALITY_PORT|REALITY_UUID|REALITY_PK|REALITY_SID|REALITY_PUB|REALITY_SNI|REALITY_LISTEN|\
                VLESS_FLOW|VLESS_TRANSPORT|VLESS_WS_PATH|VLESS_GRPC_SERVICE|\
                VLESS_TLS_PORT|VLESS_TLS_UUID|VLESS_TLS_LISTEN|ANYTLS_PORT|ANYTLS_USER|ANYTLS_PSK|ANYTLS_PADDING|ANYTLS_LISTEN|\
                ANYTLS_TLS_PORT|ANYTLS_TLS_USER|ANYTLS_TLS_PSK|ANYTLS_TLS_LISTEN|\
                TROJAN_TLS_PORT|TROJAN_TLS_PSK|TROJAN_TLS_LISTEN|TROJAN_REALITY_PORT|TROJAN_REALITY_PSK|TROJAN_REALITY_LISTEN|\
                VMESS_WS_PORT|VMESS_WS_UUID|VMESS_WS_PATH|VMESS_WS_LISTEN|VMESS_REALITY_PORT|VMESS_REALITY_UUID|VMESS_REALITY_LISTEN|\
                NAIVE_PORT|NAIVE_USER|NAIVE_PSK|NAIVE_DOMAIN|NAIVE_CERT|NAIVE_KEY|NAIVE_ACME_EMAIL|NAIVE_LISTEN|\
                SHADOWTLS_PORT|SHADOWTLS_PSK|SHADOWTLS_SNI|SHADOWTLS_LISTEN|\
                SOCKS_PORT|SOCKS_USER|SOCKS_PSK|SOCKS_LISTEN|HTTP_PORT|HTTP_USER|HTTP_PSK|HTTP_LISTEN|\
                WIREGUARD_PORT|WG_SERVER_PK|WG_SERVER_PUB|WG_PEER_PK|WG_PEER_PUB|TLS_SNI|CUSTOM_IP)
                    printf -v "$k" '%s' "$v" ;;
            esac
        done < "$file"
    }
    load_kv_file "$PROTOCOL_FILE"
    load_kv_file "$CACHE_FILE"

    local tags
    tags=$(jq -r '(.inbounds[]?,.endpoints[]?) | .tag // empty' "$CONFIG_PATH") || return 1
    ENABLE_SS=false; [[ $'\n'"$tags"$'\n' == *$'\nss-in\n'* ]] && ENABLE_SS=true
    ENABLE_HY2=false; [[ $'\n'"$tags"$'\n' == *$'\nhy2-in\n'* ]] && ENABLE_HY2=true
    ENABLE_TUIC=false; [[ $'\n'"$tags"$'\n' == *$'\ntuic-in\n'* ]] && ENABLE_TUIC=true
    ENABLE_REALITY=false; [[ $'\n'"$tags"$'\n' == *$'\nvless-in\n'* ]] && ENABLE_REALITY=true
    ENABLE_VLESS_TLS=false; [[ $'\n'"$tags"$'\n' == *$'\nvless-tls-in\n'* ]] && ENABLE_VLESS_TLS=true
    ENABLE_ANYTLS=false; [[ $'\n'"$tags"$'\n' == *$'\nanytls-in\n'* ]] && ENABLE_ANYTLS=true
    ENABLE_ANYTLS_TLS=false; [[ $'\n'"$tags"$'\n' == *$'\nanytls-tls-in\n'* ]] && ENABLE_ANYTLS_TLS=true
    ENABLE_TROJAN_TLS=false; [[ $'\n'"$tags"$'\n' == *$'\ntrojan-tls-in\n'* ]] && ENABLE_TROJAN_TLS=true
    ENABLE_TROJAN_REALITY=false; [[ $'\n'"$tags"$'\n' == *$'\ntrojan-reality-in\n'* ]] && ENABLE_TROJAN_REALITY=true
    ENABLE_VMESS_WS=false; [[ $'\n'"$tags"$'\n' == *$'\nvmess-ws-in\n'* ]] && ENABLE_VMESS_WS=true
    ENABLE_VMESS_REALITY=false; [[ $'\n'"$tags"$'\n' == *$'\nvmess-reality-in\n'* ]] && ENABLE_VMESS_REALITY=true
    ENABLE_NAIVE=false; [[ $'\n'"$tags"$'\n' == *$'\nnaive-in\n'* ]] && ENABLE_NAIVE=true
    ENABLE_SHADOWTLS=false; [[ $'\n'"$tags"$'\n' == *$'\nshadowtls-in\n'* ]] && ENABLE_SHADOWTLS=true
    ENABLE_SOCKS=false; [[ $'\n'"$tags"$'\n' == *$'\nsocks-in\n'* ]] && ENABLE_SOCKS=true
    ENABLE_HTTP=false; [[ $'\n'"$tags"$'\n' == *$'\nhttp-in\n'* ]] && ENABLE_HTTP=true
    ENABLE_WIREGUARD=false; [[ $'\n'"$tags"$'\n' == *$'\nwireguard-in\n'* ]] && ENABLE_WIREGUARD=true
    # 确保有默认值（新变体开关默认 false，保持旧配置兼容）
    REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
    ENABLE_ANYTLS="${ENABLE_ANYTLS:-false}"
    ENABLE_VLESS_TLS="${ENABLE_VLESS_TLS:-false}"
    ENABLE_ANYTLS_TLS="${ENABLE_ANYTLS_TLS:-false}"
    CUSTOM_IP="${CUSTOM_IP:-}"
    HY2_OBFS="${HY2_OBFS:-none}"
    TUIC_CC="${TUIC_CC:-bbr}"
    for _f in ENABLE_TROJAN_TLS ENABLE_TROJAN_REALITY ENABLE_VMESS_WS ENABLE_VMESS_REALITY ENABLE_NAIVE ENABLE_SHADOWTLS ENABLE_SOCKS ENABLE_HTTP ENABLE_WIREGUARD; do
        [ -n "${!_f:-}" ] || printf -v "$_f" '%s' false
    done

    # 读取各协议配置（按 tag 读，同一类型多个变体时互不干扰）
    if [ "${ENABLE_SS:-false}" = "true" ]; then
        SS_PORT=$(jq -r '.inbounds[] | select(.tag=="ss-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        SS_PSK=$(jq -r '.inbounds[] | select(.tag=="ss-in") | .password // empty' "$CONFIG_PATH" | head -n1)
        SS_METHOD=$(jq -r '.inbounds[] | select(.tag=="ss-in") | .method // empty' "$CONFIG_PATH" | head -n1)
    fi

    if [ "${ENABLE_HY2:-false}" = "true" ]; then
        HY2_PORT=$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        HY2_PSK=$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
        HY2_OBFS=$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .obfs.type // "none"' "$CONFIG_PATH" | head -n1)
        HY2_OBFS_PSK=$(jq -r '.inbounds[] | select(.tag=="hy2-in") | .obfs.password // empty' "$CONFIG_PATH" | head -n1)
    fi

    if [ "${ENABLE_TUIC:-false}" = "true" ]; then
        TUIC_PORT=$(jq -r '.inbounds[] | select(.tag=="tuic-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
        TUIC_UUID=$(jq -r '.inbounds[] | select(.tag=="tuic-in") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
        TUIC_PSK=$(jq -r '.inbounds[] | select(.tag=="tuic-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
        TUIC_CC=$(jq -r '.inbounds[] | select(.tag=="tuic-in") | .congestion_control // "bbr"' "$CONFIG_PATH" | head -n1)
    fi

# Reality 公共参数（Reality / AnyTLS 共用）
if [ "${ENABLE_REALITY:-false}" = "true" ] || [ "${ENABLE_ANYTLS:-false}" = "true" ] || [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] || [ "${ENABLE_VMESS_REALITY:-false}" = "true" ]; then
    REALITY_SNI=$(jq -r '[.inbounds[] | select(.tls.reality.enabled==true) | .tls.server_name][0] // "addons.mozilla.org"' "$CONFIG_PATH")
    REALITY_SID=$(jq -r '
        .inbounds[]
        | select(.tls.reality.enabled == true)
        | .tls.reality.short_id[0] // empty
    ' "$CONFIG_PATH" | head -n1)

    [ -f "$STATE/.reality_pub" ] && REALITY_PUB=$(cat "$STATE/.reality_pub")
fi

# VLESS Reality 专属参数
if [ "${ENABLE_REALITY:-false}" = "true" ]; then
    REALITY_PORT=$(jq -r '.inbounds[] | select(.tag=="vless-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    REALITY_UUID=$(jq -r '.inbounds[] | select(.tag=="vless-in") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
    REALITY_PK=$(jq -r '.inbounds[] | select(.tag=="vless-in") | .tls.reality.private_key // empty' "$CONFIG_PATH" | head -n1)
fi

# VLESS TLS 专属参数
if [ "${ENABLE_VLESS_TLS:-false}" = "true" ]; then
    VLESS_TLS_PORT=$(jq -r '.inbounds[] | select(.tag=="vless-tls-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    VLESS_TLS_UUID=$(jq -r '.inbounds[] | select(.tag=="vless-tls-in") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
fi


if [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
    ANYTLS_PORT=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    ANYTLS_USER=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].name // empty' "$CONFIG_PATH" | head -n1)
    ANYTLS_PSK=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi

# AnyTLS TLS 专属参数
if [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ]; then
    ANYTLS_TLS_PORT=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    ANYTLS_TLS_USER=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].name // empty' "$CONFIG_PATH" | head -n1)
    ANYTLS_TLS_PSK=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi

# 新协议参数（按 tag 回退解析，缓存缺失也能读）
if [ "${ENABLE_TROJAN_TLS:-false}" = "true" ]; then
    TROJAN_TLS_PORT=$(jq -r '.inbounds[] | select(.tag=="trojan-tls-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    TROJAN_TLS_PSK=$(jq -r '.inbounds[] | select(.tag=="trojan-tls-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ]; then
    TROJAN_REALITY_PORT=$(jq -r '.inbounds[] | select(.tag=="trojan-reality-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    TROJAN_REALITY_PSK=$(jq -r '.inbounds[] | select(.tag=="trojan-reality-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_VMESS_WS:-false}" = "true" ]; then
    VMESS_WS_PORT=$(jq -r '.inbounds[] | select(.tag=="vmess-ws-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    VMESS_WS_UUID=$(jq -r '.inbounds[] | select(.tag=="vmess-ws-in") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
    VMESS_WS_PATH=$(jq -r '.inbounds[] | select(.tag=="vmess-ws-in") | .transport.path // "/vmess"' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_VMESS_REALITY:-false}" = "true" ]; then
    VMESS_REALITY_PORT=$(jq -r '.inbounds[] | select(.tag=="vmess-reality-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    VMESS_REALITY_UUID=$(jq -r '.inbounds[] | select(.tag=="vmess-reality-in") | .users[0].uuid // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_NAIVE:-false}" = "true" ]; then
    NAIVE_PORT=$(jq -r '.inbounds[] | select(.tag=="naive-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    NAIVE_USER=$(jq -r '.inbounds[] | select(.tag=="naive-in") | .users[0].username // empty' "$CONFIG_PATH" | head -n1)
    NAIVE_PSK=$(jq -r '.inbounds[] | select(.tag=="naive-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
    NAIVE_DOMAIN=$(jq -r '.inbounds[] | select(.tag=="naive-in") | .tls.server_name // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_SHADOWTLS:-false}" = "true" ]; then
    SHADOWTLS_PORT=$(jq -r '.inbounds[] | select(.tag=="shadowtls-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    SHADOWTLS_PSK=$(jq -r '.inbounds[] | select(.tag=="shadowtls-in") | (.users[0].password // .password // empty)' "$CONFIG_PATH" | head -n1)
    SHADOWTLS_SNI=$(jq -r '.inbounds[] | select(.tag=="shadowtls-in") | .handshake.server // "www.microsoft.com"' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_SOCKS:-false}" = "true" ]; then
    SOCKS_PORT=$(jq -r '.inbounds[] | select(.tag=="socks-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    SOCKS_USER=$(jq -r '.inbounds[] | select(.tag=="socks-in") | .users[0].username // empty' "$CONFIG_PATH" | head -n1)
    SOCKS_PSK=$(jq -r '.inbounds[] | select(.tag=="socks-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_HTTP:-false}" = "true" ]; then
    HTTP_PORT=$(jq -r '.inbounds[] | select(.tag=="http-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
    HTTP_USER=$(jq -r '.inbounds[] | select(.tag=="http-in") | .users[0].username // empty' "$CONFIG_PATH" | head -n1)
    HTTP_PSK=$(jq -r '.inbounds[] | select(.tag=="http-in") | .users[0].password // empty' "$CONFIG_PATH" | head -n1)
fi
if [ "${ENABLE_WIREGUARD:-false}" = "true" ]; then
    WIREGUARD_PORT=$(jq -r '(.endpoints // [])[] | select(.tag=="wireguard-in") | .listen_port // empty' "$CONFIG_PATH" | head -n1)
fi
}
