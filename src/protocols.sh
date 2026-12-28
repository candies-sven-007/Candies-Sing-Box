create_config() {
    info "生成配置文件: $CONFIG_PATH"
    mkdir -p "$(dirname "$CONFIG_PATH")"
    # 用 jq -n 逐个生成 inbound 后组装，避免 sed 占位符拼接的注入/转义脆弱性
    local INBOUNDS_FILE ENDPOINTS_FILE ONE_FILE
    INBOUNDS_FILE=$(mktemp "$TX"/singbox_inbounds.XXXXXX.json)
    ENDPOINTS_FILE=$(mktemp "$TX"/singbox_endpoints.XXXXXX.json)
    ONE_FILE=$(mktemp "$TX"/singbox_one.XXXXXX.json)
    echo "[]" > "$INBOUNDS_FILE"; echo "[]" > "$ENDPOINTS_FILE"
    add_inbound() { jq --slurpfile one "$ONE_FILE" '. + $one' "$INBOUNDS_FILE" > "${INBOUNDS_FILE}.tmp" && mv "${INBOUNDS_FILE}.tmp" "$INBOUNDS_FILE"; }
    add_endpoint() { jq --slurpfile one "$ONE_FILE" '. + $one' "$ENDPOINTS_FILE" > "${ENDPOINTS_FILE}.tmp" && mv "${ENDPOINTS_FILE}.tmp" "$ENDPOINTS_FILE"; }
    local CERT="/etc/sing-box/certs/fullchain.pem" KEY="/etc/sing-box/certs/privkey.pem"
    local PADDING_JSON='[]'
    [ "${ANYTLS_PADDING:-off}" = "on" ] && PADDING_JSON='["stop=8","0=30-30","1=100-400","2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000","3=9-9,500-1000"]'
    local TRANSPORT_JSON='null'
    case "${VLESS_TRANSPORT:-tcp}" in
        ws) TRANSPORT_JSON=$(jq -n --arg path "${VLESS_WS_PATH:-/vless}" '{type:"ws",path:$path}') ;;
        grpc) TRANSPORT_JSON=$(jq -n --arg svc "${VLESS_GRPC_SERVICE:-GunService}" '{type:"grpc",service_name:$svc}') ;;
    esac

    if $ENABLE_SS; then
        jq -n --argjson port "$PORT_SS" --arg listen "${LISTEN_SS:-::}" --arg method "$SS_METHOD" --arg psk "$PSK_SS" \
            '{type:"shadowsocks",listen:$listen,listen_port:$port,method:$method,password:$psk,tag:"ss-in"}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_HY2; then
        jq -n --argjson port "$PORT_HY2" --arg listen "${LISTEN_HY2:-::}" --arg psk "$PSK_HY2" \
            --arg obfs "${HY2_OBFS:-none}" --arg obfs_psk "${HY2_OBFS_PSK:-}" \
            --argjson up "${HY2_UP_MBPS:-0}" --argjson down "${HY2_DOWN_MBPS:-0}" \
            --arg cert "$CERT" --arg key "$KEY" \
            '{type:"hysteria2",tag:"hy2-in",listen:$listen,listen_port:$port,users:[{password:$psk}]}
             + (if $obfs=="salamander" then {obfs:{type:"salamander",password:$obfs_psk}} else {} end)
             + (if $up>0 then {up_mbps:$up} else {} end)
             + (if $down>0 then {down_mbps:$down} else {} end)
             + {tls:{enabled:true,alpn:["h3"],certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_TUIC; then
        jq -n --argjson port "$PORT_TUIC" --arg listen "${LISTEN_TUIC:-::}" --arg uuid "$UUID_TUIC" --arg psk "$PSK_TUIC" \
            --arg cc "${TUIC_CC:-bbr}" --argjson zr "${TUIC_ZERO_RTT:-false}" --arg hb "${TUIC_HEARTBEAT:-10}s" \
            --arg cert "$CERT" --arg key "$KEY" \
            '{type:"tuic",tag:"tuic-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,password:$psk}],congestion_control:$cc,zero_rtt_handshake:$zr,heartbeat:$hb,tls:{enabled:true,alpn:["h3"],certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_REALITY; then
        jq -n --argjson port "$PORT_REALITY" --arg listen "${LISTEN_REALITY:-::}" --arg uuid "$UUID" --arg flow "${VLESS_FLOW:-}" \
            --argjson transport "$TRANSPORT_JSON" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"vless",tag:"vless-in",listen:$listen,listen_port:$port,
              users:[({uuid:$uuid} + (if $flow!="" then {flow:$flow} else {} end))],
              tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}
             + (if $transport!=null then {transport:$transport} else {} end)' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_VLESS_TLS; then
        jq -n --argjson port "$PORT_VLESS_TLS" --arg listen "${LISTEN_VLESS_TLS:-::}" --arg uuid "$UUID_VLESS_TLS" \
            --argjson transport "$TRANSPORT_JSON" --arg cert "$CERT" --arg key "$KEY" \
            '{type:"vless",tag:"vless-tls-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid}],
              tls:{enabled:true,server_name:"www.bing.com",certificate_path:$cert,key_path:$key}}
             + (if $transport!=null then {transport:$transport} else {} end)' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_ANYTLS; then
        jq -n --argjson port "$PORT_ANYTLS" --arg listen "${LISTEN_ANYTLS:-::}" --arg user "$ANYTLS_USER" --arg psk "$ANYTLS_PSK" \
            --argjson padding "$PADDING_JSON" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"anytls",tag:"anytls-in",listen:$listen,listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:$padding,
              tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_ANYTLS_TLS; then
        jq -n --argjson port "$PORT_ANYTLS_TLS" --arg listen "${LISTEN_ANYTLS_TLS:-::}" --arg user "$ANYTLS_TLS_USER" --arg psk "$ANYTLS_TLS_PSK" \
            --argjson padding "$PADDING_JSON" --arg cert "$CERT" --arg key "$KEY" \
            '{type:"anytls",tag:"anytls-tls-in",listen:$listen,listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:$padding,
              tls:{enabled:true,server_name:"www.bing.com",certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_TROJAN_TLS; then
        jq -n --argjson port "$PORT_TROJAN_TLS" --arg listen "${LISTEN_TROJAN_TLS:-::}" --arg psk "$PSK_TROJAN_TLS" \
            --arg cert "$CERT" --arg key "$KEY" \
            '{type:"trojan",tag:"trojan-tls-in",listen:$listen,listen_port:$port,users:[{password:$psk}],
              tls:{enabled:true,server_name:"www.bing.com",certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_TROJAN_REALITY; then
        jq -n --argjson port "$PORT_TROJAN_REALITY" --arg listen "${LISTEN_TROJAN_REALITY:-::}" --arg psk "$PSK_TROJAN_REALITY" \
            --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"trojan",tag:"trojan-reality-in",listen:$listen,listen_port:$port,users:[{password:$psk}],
              tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_VMESS_WS; then
        jq -n --argjson port "$PORT_VMESS_WS" --arg listen "${LISTEN_VMESS_WS:-::}" --arg uuid "$UUID_VMESS_WS" \
            --arg path "${VMESS_WS_PATH:-/vmess}" --arg cert "$CERT" --arg key "$KEY" \
            '{type:"vmess",tag:"vmess-ws-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,alterId:0}],
              transport:{type:"ws",path:$path},
              tls:{enabled:true,server_name:"www.bing.com",certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_VMESS_REALITY; then
        jq -n --argjson port "$PORT_VMESS_REALITY" --arg listen "${LISTEN_VMESS_REALITY:-::}" --arg uuid "$UUID_VMESS_REALITY" \
            --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
            '{type:"vmess",tag:"vmess-reality-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,alterId:0}],
              tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_NAIVE; then
        if [ -n "${NAIVE_CERT:-}" ] && [ -n "${NAIVE_KEY:-}" ]; then
            jq -n --argjson port "$PORT_NAIVE" --arg listen "${LISTEN_NAIVE:-::}" --arg user "$NAIVE_USER" --arg psk "$NAIVE_PSK" \
                --arg domain "$NAIVE_DOMAIN" --arg cert "$NAIVE_CERT" --arg key "$NAIVE_KEY" \
                '{type:"naive",tag:"naive-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}],
                  tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}' > "$ONE_FILE"
        else
            jq -n --argjson port "$PORT_NAIVE" --arg listen "${LISTEN_NAIVE:-::}" --arg user "$NAIVE_USER" --arg psk "$NAIVE_PSK" \
                --arg domain "$NAIVE_DOMAIN" --arg email "${NAIVE_ACME_EMAIL:-}" \
                '{type:"naive",tag:"naive-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}],
                  tls:{enabled:true,server_name:$domain,certificate_provider:{type:"acme",domain:[$domain],email:$email}}}' > "$ONE_FILE"
        fi
        add_inbound
    fi

    if $ENABLE_SHADOWTLS; then
        jq -n --argjson port "$PORT_SHADOWTLS" --arg listen "${LISTEN_SHADOWTLS:-::}" --arg psk "$PSK_SHADOWTLS" \
            --arg sni "${SHADOWTLS_SNI:-www.microsoft.com}" \
            '{type:"shadowtls",tag:"shadowtls-in",listen:$listen,listen_port:$port,version:3,users:[{name:"shadowtls",password:$psk}],
              handshake:{server:$sni,server_port:443},detour:"ss-in"}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_SOCKS; then
        jq -n --argjson port "$PORT_SOCKS" --arg listen "${LISTEN_SOCKS:-::}" --arg user "$SOCKS_USER" --arg psk "$SOCKS_PSK" \
            '{type:"socks",tag:"socks-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}]}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_HTTP; then
        jq -n --argjson port "$PORT_HTTP" --arg listen "${LISTEN_HTTP:-::}" --arg user "$HTTP_USER" --arg psk "$HTTP_PSK" \
            '{type:"http",tag:"http-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}]}' > "$ONE_FILE"
        add_inbound
    fi

    if $ENABLE_WIREGUARD; then
        generate_wg_keys || { err "WireGuard 密钥生成失败"; exit 1; }
        jq -n --argjson port "$PORT_WIREGUARD" --arg pk "$WG_SERVER_PK" --arg peer_pub "$WG_PEER_PUB" \
            '{type:"wireguard",tag:"wireguard-in",listen_port:$port,address:["10.66.66.1/24"],private_key:$pk,
              peers:[{public_key:$peer_pub,allowed_ips:["10.66.66.2/32"]}]}' > "$ONE_FILE"
        add_endpoint
    fi

    jq -n --slurpfile inbounds "$INBOUNDS_FILE" --slurpfile endpoints "$ENDPOINTS_FILE" \
        '{log:{level:"info",timestamp:true},
          ntp:{enabled:true,server:"time.apple.com",server_port:123,interval:"30m"},
          inbounds:$inbounds[0]}
         + (if ($endpoints[0]|length)>0 then {endpoints:$endpoints[0]} else {} end)
         + {outbounds:[{type:"direct",tag:"direct-out"}]}' > "$CONFIG_PATH"
    rm -f "$INBOUNDS_FILE" "$ENDPOINTS_FILE" "$ONE_FILE"
    # 保存配置缓存（与 .protocols 同步开关 + 各协议凭据）
    cat > "$STATE/.config_cache" <<CACHEEOF
TLS_SNI=$TLS_SNI
ENABLE_SS=$ENABLE_SS
ENABLE_HY2=$ENABLE_HY2
ENABLE_TUIC=$ENABLE_TUIC
ENABLE_REALITY=$ENABLE_REALITY
ENABLE_ANYTLS=$ENABLE_ANYTLS
ENABLE_VLESS_TLS=$ENABLE_VLESS_TLS
ENABLE_ANYTLS_TLS=$ENABLE_ANYTLS_TLS
ENABLE_TROJAN_TLS=$ENABLE_TROJAN_TLS
ENABLE_TROJAN_REALITY=$ENABLE_TROJAN_REALITY
ENABLE_VMESS_WS=$ENABLE_VMESS_WS
ENABLE_VMESS_REALITY=$ENABLE_VMESS_REALITY
ENABLE_NAIVE=$ENABLE_NAIVE
ENABLE_SHADOWTLS=$ENABLE_SHADOWTLS
ENABLE_SOCKS=$ENABLE_SOCKS
ENABLE_HTTP=$ENABLE_HTTP
ENABLE_WIREGUARD=$ENABLE_WIREGUARD
CACHEEOF

    $ENABLE_SS && cat >> "$STATE/.config_cache" <<CACHEEOF
SS_PORT=$PORT_SS
SS_PSK=$PSK_SS
SS_METHOD=$SS_METHOD
SS_PLUGIN=${SS_PLUGIN:-none}
SS_LISTEN=${LISTEN_SS:-::}
CACHEEOF
    $ENABLE_HY2 && cat >> "$STATE/.config_cache" <<CACHEEOF
HY2_PORT=$PORT_HY2
HY2_PSK=$PSK_HY2
HY2_OBFS=$HY2_OBFS
HY2_OBFS_PSK=$HY2_OBFS_PSK
HY2_UP_MBPS=${HY2_UP_MBPS:-0}
HY2_DOWN_MBPS=${HY2_DOWN_MBPS:-0}
HY2_MPORT=${HY2_MPORT:-}
HY2_LISTEN=${LISTEN_HY2:-::}
CACHEEOF
    $ENABLE_TUIC && cat >> "$STATE/.config_cache" <<CACHEEOF
TUIC_PORT=$PORT_TUIC
TUIC_UUID=$UUID_TUIC
TUIC_PSK=$PSK_TUIC
TUIC_CC=$TUIC_CC
TUIC_ZERO_RTT=${TUIC_ZERO_RTT:-false}
TUIC_HEARTBEAT=${TUIC_HEARTBEAT:-10}
TUIC_LISTEN=${LISTEN_TUIC:-::}
CACHEEOF
    if $ENABLE_REALITY || $ENABLE_ANYTLS || $ENABLE_TROJAN_REALITY || $ENABLE_VMESS_REALITY; then
        cat >> "$STATE/.config_cache" <<CACHEEOF
REALITY_PK=$REALITY_PK
REALITY_SID=$REALITY_SID
REALITY_PUB=$REALITY_PUB
REALITY_SNI=$REALITY_SNI
CACHEEOF
    fi
    $ENABLE_REALITY && cat >> "$STATE/.config_cache" <<CACHEEOF
REALITY_PORT=$PORT_REALITY
REALITY_UUID=$UUID
VLESS_FLOW=${VLESS_FLOW:-}
VLESS_TRANSPORT=${VLESS_TRANSPORT:-tcp}
VLESS_WS_PATH=${VLESS_WS_PATH:-/vless}
VLESS_GRPC_SERVICE=${VLESS_GRPC_SERVICE:-GunService}
REALITY_LISTEN=${LISTEN_REALITY:-::}
CACHEEOF
    $ENABLE_VLESS_TLS && cat >> "$STATE/.config_cache" <<CACHEEOF
VLESS_TLS_PORT=$PORT_VLESS_TLS
VLESS_TLS_UUID=$UUID_VLESS_TLS
VLESS_TLS_LISTEN=${LISTEN_VLESS_TLS:-::}
CACHEEOF
    $ENABLE_ANYTLS && cat >> "$STATE/.config_cache" <<CACHEEOF
ANYTLS_PORT=$PORT_ANYTLS
ANYTLS_USER=$ANYTLS_USER
ANYTLS_PSK=$ANYTLS_PSK
ANYTLS_PADDING=${ANYTLS_PADDING:-off}
ANYTLS_LISTEN=${LISTEN_ANYTLS:-::}
CACHEEOF
    $ENABLE_ANYTLS_TLS && cat >> "$STATE/.config_cache" <<CACHEEOF
ANYTLS_TLS_PORT=$PORT_ANYTLS_TLS
ANYTLS_TLS_USER=$ANYTLS_TLS_USER
ANYTLS_TLS_PSK=$ANYTLS_TLS_PSK
ANYTLS_TLS_LISTEN=${LISTEN_ANYTLS_TLS:-::}
CACHEEOF
    $ENABLE_TROJAN_TLS && cat >> "$STATE/.config_cache" <<CACHEEOF
TROJAN_TLS_PORT=$PORT_TROJAN_TLS
TROJAN_TLS_PSK=$PSK_TROJAN_TLS
TROJAN_TLS_LISTEN=${LISTEN_TROJAN_TLS:-::}
CACHEEOF
    $ENABLE_TROJAN_REALITY && cat >> "$STATE/.config_cache" <<CACHEEOF
TROJAN_REALITY_PORT=$PORT_TROJAN_REALITY
TROJAN_REALITY_PSK=$PSK_TROJAN_REALITY
TROJAN_REALITY_LISTEN=${LISTEN_TROJAN_REALITY:-::}
CACHEEOF
    $ENABLE_VMESS_WS && cat >> "$STATE/.config_cache" <<CACHEEOF
VMESS_WS_PORT=$PORT_VMESS_WS
VMESS_WS_UUID=$UUID_VMESS_WS
VMESS_WS_PATH=${VMESS_WS_PATH:-/vmess}
VMESS_WS_LISTEN=${LISTEN_VMESS_WS:-::}
CACHEEOF
    $ENABLE_VMESS_REALITY && cat >> "$STATE/.config_cache" <<CACHEEOF
VMESS_REALITY_PORT=$PORT_VMESS_REALITY
VMESS_REALITY_UUID=$UUID_VMESS_REALITY
VMESS_REALITY_LISTEN=${LISTEN_VMESS_REALITY:-::}
CACHEEOF
    $ENABLE_NAIVE && cat >> "$STATE/.config_cache" <<CACHEEOF
NAIVE_PORT=$PORT_NAIVE
NAIVE_USER=$NAIVE_USER
NAIVE_PSK=$NAIVE_PSK
NAIVE_DOMAIN=$NAIVE_DOMAIN
NAIVE_CERT=${NAIVE_CERT:-}
NAIVE_KEY=${NAIVE_KEY:-}
NAIVE_ACME_EMAIL=${NAIVE_ACME_EMAIL:-}
NAIVE_LISTEN=${LISTEN_NAIVE:-::}
CACHEEOF
    $ENABLE_SHADOWTLS && cat >> "$STATE/.config_cache" <<CACHEEOF
SHADOWTLS_PORT=$PORT_SHADOWTLS
SHADOWTLS_PSK=$PSK_SHADOWTLS
SHADOWTLS_SNI=${SHADOWTLS_SNI:-www.microsoft.com}
SHADOWTLS_LISTEN=${LISTEN_SHADOWTLS:-::}
CACHEEOF
    $ENABLE_SOCKS && cat >> "$STATE/.config_cache" <<CACHEEOF
SOCKS_PORT=$PORT_SOCKS
SOCKS_USER=$SOCKS_USER
SOCKS_PSK=$SOCKS_PSK
SOCKS_LISTEN=${LISTEN_SOCKS:-::}
CACHEEOF
    $ENABLE_HTTP && cat >> "$STATE/.config_cache" <<CACHEEOF
HTTP_PORT=$PORT_HTTP
HTTP_USER=$HTTP_USER
HTTP_PSK=$HTTP_PSK
HTTP_LISTEN=${LISTEN_HTTP:-::}
CACHEEOF
    $ENABLE_WIREGUARD && cat >> "$STATE/.config_cache" <<CACHEEOF
WIREGUARD_PORT=$PORT_WIREGUARD
WG_SERVER_PK=$WG_SERVER_PK
WG_SERVER_PUB=$WG_SERVER_PUB
WG_PEER_PK=$WG_PEER_PK
WG_PEER_PUB=$WG_PEER_PUB
CACHEEOF

    echo "CUSTOM_IP=$CUSTOM_IP" >> "$STATE/.config_cache"
    info "配置缓存已保存到 $STATE/.config_cache"
}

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
    [ -n "$WG_SERVER_PK" ] && [ -n "$WG_PEER_PK" ] || return 1
    export WG_SERVER_PK WG_SERVER_PUB WG_PEER_PK WG_PEER_PUB
}
