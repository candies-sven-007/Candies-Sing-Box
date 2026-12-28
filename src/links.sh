render_links() {
    local host="$PUB_IP" insecure="" skip_verify=""
    if [[ "$ALLOW_INSECURE" == 1 ]]; then insecure="&insecure=1"; skip_verify="&allowInsecure=1"; fi
    [[ "$host" == *:* && "$host" != \[* ]] && host="[$host]"

    if $ENABLE_SS; then
        local ss_userinfo="${SS_METHOD}:${PSK_SS}"
        ss_encoded=$(url_encode "$ss_userinfo")
        ss_b64=$(printf "%s" "$ss_userinfo" | base64 -w0 2>/dev/null || printf "%s" "$ss_userinfo" | base64 | tr -d '\n')
        echo "=== Shadowsocks (SS) ==="
        echo "ss://${ss_encoded}@${host}:${PORT_SS}#ss${suffix}"
        echo "ss://${ss_b64}@${host}:${PORT_SS}#ss${suffix}"
        echo ""
    fi

    if $ENABLE_HY2; then
        hy2_encoded=$(url_encode "$PSK_HY2")
        local hy2_q="sni=$TLS_SNI&alpn=h3${insecure}"
        [ "${HY2_OBFS:-none}" = "salamander" ] && hy2_q="$hy2_q&obfs=salamander&obfs-password=$(url_encode "$HY2_OBFS_PSK")"
        [ -n "${HY2_MPORT:-}" ] && hy2_q="$hy2_q&mport=${HY2_MPORT}"
        echo "=== Hysteria2 (HY2) ==="
        echo "hy2://${hy2_encoded}@${host}:${PORT_HY2}/?${hy2_q}#hy2${suffix}"
        if [ -n "${HY2_MPORT:-}" ]; then
            echo "（端口跳跃 ${HY2_MPORT}：需在防火墙/安全组放行该 UDP 范围，并把范围端口转发到 ${PORT_HY2}，例如："
            echo "  iptables -t nat -A PREROUTING -p udp --dport ${HY2_MPORT/-/:/} -j REDIRECT --to-ports ${PORT_HY2}"
            echo "  或 nft add rule inet nat prerouting udp dport ${HY2_MPORT} redirect to :${PORT_HY2} ）"
        fi
        echo ""
    fi

    if $ENABLE_TUIC; then
        tuic_encoded=$(url_encode "$PSK_TUIC")
        echo "=== TUIC ==="
        echo "tuic://${UUID_TUIC}:${tuic_encoded}@${host}:${PORT_TUIC}/?congestion_control=${TUIC_CC:-bbr}&alpn=h3&sni=$TLS_SNI${insecure}#tuic${suffix}"
        echo ""
    fi

    if $ENABLE_REALITY; then
        echo "=== VLESS Reality ==="
        local vq="encryption=none&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}"
        [ -n "${VLESS_FLOW:-}" ] && vq="encryption=none&flow=${VLESS_FLOW}&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}"
        case "${VLESS_TRANSPORT:-tcp}" in
            ws) vq="$vq&type=ws&path=$(url_encode "${VLESS_WS_PATH:-/vless}")" ;;
            grpc) vq="$vq&type=grpc&serviceName=$(url_encode "${VLESS_GRPC_SERVICE:-GunService}")" ;;
            *) vq="$vq&type=tcp" ;;
        esac
        echo "vless://${UUID}@${host}:${PORT_REALITY}?${vq}#reality${suffix}"
        echo ""
    fi

    if $ENABLE_VLESS_TLS; then
        echo "=== VLESS TLS ==="
        local vq2="encryption=none&security=tls&sni=$TLS_SNI&fp=chrome${skip_verify}"
        case "${VLESS_TRANSPORT:-tcp}" in
            ws) vq2="$vq2&type=ws&path=$(url_encode "${VLESS_WS_PATH:-/vless}")" ;;
            grpc) vq2="$vq2&type=grpc&serviceName=$(url_encode "${VLESS_GRPC_SERVICE:-GunService}")" ;;
            *) vq2="$vq2&type=tcp" ;;
        esac
        echo "vless://${UUID_VLESS_TLS}@${host}:${PORT_VLESS_TLS}?${vq2}#vless-tls${suffix}"
        echo ""
    fi

    if $ENABLE_ANYTLS; then
        anytls_pass_encoded=$(url_encode "$ANYTLS_PSK")
        echo "=== AnyTLS Reality ==="
        echo "anytls://${anytls_pass_encoded}@${host}:${PORT_ANYTLS}/?security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}#anytls${suffix}"
        echo ""
    fi

    if $ENABLE_ANYTLS_TLS; then
        echo "=== AnyTLS TLS ==="
        echo "anytls://$(url_encode "$ANYTLS_TLS_USER"):$(url_encode "$ANYTLS_TLS_PSK")@${host}:${PORT_ANYTLS_TLS}/?security=tls&sni=$TLS_SNI&fp=chrome${skip_verify}#anytls-tls${suffix}"
        echo ""
    fi

    if $ENABLE_TROJAN_TLS; then
        echo "=== Trojan TLS ==="
        echo "trojan://$(url_encode "$PSK_TROJAN_TLS")@${host}:${PORT_TROJAN_TLS}?security=tls&sni=$TLS_SNI&fp=chrome${skip_verify}&type=tcp#trojan-tls${suffix}"
        echo ""
    fi

    if $ENABLE_TROJAN_REALITY; then
        echo "=== Trojan Reality ==="
        echo "trojan://$(url_encode "$PSK_TROJAN_REALITY")@${host}:${PORT_TROJAN_REALITY}?security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#trojan-reality${suffix}"
        echo ""
    fi

    if $ENABLE_VMESS_WS; then
        echo "=== VMess WS+TLS ==="
        local vmess_json
        vmess_json=$(jq -cn --arg tls_sni "$TLS_SNI" --arg ps "vmess-ws${suffix}" --arg add "${PUB_IP}" --arg port "$PORT_VMESS_WS" --arg id "$UUID_VMESS_WS" --arg path "${VMESS_WS_PATH:-/vmess}" \
            '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$tls_sni,path:$path,tls:"tls",sni:$tls_sni,alpn:"",fp:"chrome"}')
        echo "vmess://$(printf "%s" "$vmess_json" | base64 -w0 2>/dev/null || printf "%s" "$vmess_json" | base64 | tr -d '\n')"
        echo ""
    fi

    if $ENABLE_VMESS_REALITY; then
        echo "=== VMess Reality ==="
        echo "vmess://${UUID_VMESS_REALITY}@${host}:${PORT_VMESS_REALITY}?encryption=none&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#vmess-reality${suffix}"
        echo ""
    fi

    if $ENABLE_NAIVE; then
        echo "=== NaiveProxy ==="
        echo "naive+https://$(url_encode "$NAIVE_USER"):$(url_encode "$NAIVE_PSK")@${NAIVE_DOMAIN}:${PORT_NAIVE}#naive${suffix}"
        echo ""
    fi

    if $ENABLE_SHADOWTLS; then
        echo "=== ShadowTLS v3（后端 SS）==="
        echo "shadowtls://$(url_encode "$PSK_SHADOWTLS")@${host}:${PORT_SHADOWTLS}?sni=${SHADOWTLS_SNI:-www.microsoft.com}&version=3#shadowtls${suffix}"
        echo "（客户端需把 SS 节点套在 ShadowTLS 上：SS 端口 ${PORT_SS:-}，方法 ${SS_METHOD}，密码见上方 SS 链接）"
        echo ""
    fi

    if $ENABLE_SOCKS; then
        echo "=== SOCKS5 ==="
        echo "socks5://$(url_encode "$SOCKS_USER"):$(url_encode "$SOCKS_PSK")@${host}:${PORT_SOCKS}#socks${suffix}"
        echo ""
    fi

    if $ENABLE_HTTP; then
        echo "=== HTTP 代理 ==="
        echo "http://$(url_encode "$HTTP_USER"):$(url_encode "$HTTP_PSK")@${host}:${PORT_HTTP}#http${suffix}"
        echo ""
    fi

    if $ENABLE_WIREGUARD; then
        echo "=== WireGuard ==="
        echo "客户端配置: /etc/sing-box/wireguard-client.conf（导入 WireGuard App 即可）"
        echo ""
    fi
}
