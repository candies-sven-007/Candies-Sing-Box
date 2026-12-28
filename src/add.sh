# 添加新协议（不重装、不动已有节点；选协议后再选变体）
action_add_protocol() {
    begin_change
    read_config || return 1

    if ! command -v jq >/dev/null 2>&1; then
        err "缺少 jq,请先安装 jq"
        return 1
    fi

    info "=== 添加新协议 ==="
    echo "1) Shadowsocks (SS)   [ $([ "${ENABLE_SS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
    echo "2) Hysteria2 (HY2)   [ $([ "${ENABLE_HY2:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
    echo "3) TUIC              [ $([ "${ENABLE_TUIC:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
    echo "4) VLESS             [ Reality:$([ "${ENABLE_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") TLS:$([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
    echo "5) AnyTLS            [ Reality:$([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo "已安装" || echo "未安装") TLS:$([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
    echo "6) Trojan            [ TLS:$([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") Reality:$([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  经典 TLS 伪装"
    echo "7) VMess             [ WS+TLS:$([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo "已安装" || echo "未安装") Reality:$([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  WS 可套 CDN"
    echo "8) NaiveProxy        [ $([ "${ENABLE_NAIVE:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  HTTP/2 伪装，需域名+真证书"
    echo "9) ShadowTLS v3      [ $([ "${ENABLE_SHADOWTLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  套 SS 后端握手伪装"
    echo "10) SOCKS5           [ $([ "${ENABLE_SOCKS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  账号密码"
    echo "11) HTTP 代理        [ $([ "${ENABLE_HTTP:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  账号密码"
    echo "12) WireGuard        [ $([ "${ENABLE_WIREGUARD:-false}" = "true" ] && echo "已安装" || echo "未安装") ]  整机组网 VPN"
    echo ""
    echo "请输入要添加的协议编号(多个用空格分隔,如: 1 3,回车取消):"
    read -r add_input
    [ -z "${add_input:-}" ] && { info "已取消"; return 0; }

    # 变体键：ss / hy2 / tuic / vless-reality / vless-tls / anytls-reality / anytls-tls
    local to_add="" n v
    for n in $add_input; do
        case "$n" in
            1)
                [ "${ENABLE_SS:-false}" = "true" ] && warn "SS 已安装,跳过" || to_add="$to_add ss"
                ;;
            2)
                [ "${ENABLE_HY2:-false}" = "true" ] && warn "HY2 已安装,跳过" || to_add="$to_add hy2"
                ;;
            3)
                [ "${ENABLE_TUIC:-false}" = "true" ] && warn "TUIC 已安装,跳过" || to_add="$to_add tuic"
                ;;
            4)
                echo "--- VLESS 变体（多个用空格分隔）---"
                echo "1) Reality + Vision（推荐）  [ $([ "${ENABLE_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "2) TLS（自签证书）          [ $([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "请选择（回车跳过）:"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_REALITY:-false}" = "true" ] && warn "VLESS Reality 已安装,跳过" || to_add="$to_add vless-reality" ;;
                        2) [ "${ENABLE_VLESS_TLS:-false}" = "true" ] && warn "VLESS TLS 已安装,跳过" || to_add="$to_add vless-tls" ;;
                        *) warn "无效选项: $v" ;;
                    esac
                done
                ;;
            5)
                echo "--- AnyTLS 变体（多个用空格分隔）---"
                echo "1) Reality（推荐）  [ $([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "2) TLS（自签证书）  [ $([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "请选择（回车跳过）:"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_ANYTLS:-false}" = "true" ] && warn "AnyTLS Reality 已安装,跳过" || to_add="$to_add anytls-reality" ;;
                        2) [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && warn "AnyTLS TLS 已安装,跳过" || to_add="$to_add anytls-tls" ;;
                        *) warn "无效选项: $v" ;;
                    esac
                done
                ;;
            6)
                echo "--- Trojan 变体（多个用空格分隔）---"
                echo "1) TLS（自签证书，经典 Trojan）  [ $([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "2) Reality（抗主动探测）          [ $([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "请选择（回车跳过）:"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && warn "Trojan TLS 已安装,跳过" || to_add="$to_add trojan-tls" ;;
                        2) [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && warn "Trojan Reality 已安装,跳过" || to_add="$to_add trojan-reality" ;;
                        *) warn "无效选项: $v" ;;
                    esac
                done
                ;;
            7)
                echo "--- VMess 变体（多个用空格分隔）---"
                echo "1) WS + TLS（可套 CDN）  [ $([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "2) Reality（抗主动探测）  [ $([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo "已安装" || echo "未安装") ]"
                echo "请选择（回车跳过）:"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_VMESS_WS:-false}" = "true" ] && warn "VMess WS 已安装,跳过" || to_add="$to_add vmess-ws" ;;
                        2) [ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && warn "VMess Reality 已安装,跳过" || to_add="$to_add vmess-reality" ;;
                        *) warn "无效选项: $v" ;;
                    esac
                done
                ;;
            8) [ "${ENABLE_NAIVE:-false}" = "true" ] && warn "NaiveProxy 已安装,跳过" || to_add="$to_add naive" ;;
            9)
                if [ "${ENABLE_SHADOWTLS:-false}" = "true" ]; then
                    warn "ShadowTLS 已安装,跳过"
                else
                    to_add="$to_add shadowtls"
                    if [ "${ENABLE_SS:-false}" != "true" ]; then
                        case " $to_add " in *" ss "*) ;; *) warn "ShadowTLS 需要 SS 后端，已一并添加 SS"; to_add="ss $to_add" ;; esac
                    fi
                fi
                ;;
            10) [ "${ENABLE_SOCKS:-false}" = "true" ] && warn "SOCKS5 已安装,跳过" || to_add="$to_add socks" ;;
            11) [ "${ENABLE_HTTP:-false}" = "true" ] && warn "HTTP 代理已安装,跳过" || to_add="$to_add http" ;;
            12) [ "${ENABLE_WIREGUARD:-false}" = "true" ] && warn "WireGuard 已安装,跳过" || to_add="$to_add wireguard" ;;
            *) warn "无效选项: $n" ;;
        esac
    done
    [ -z "${to_add// /}" ] && { warn "没有可添加的协议"; return 1; }

    local need_cert=false need_reality=false k
    for k in $to_add; do
        case "$k" in
            hy2|tuic|vless-tls|anytls-tls|trojan-tls|vmess-ws) need_cert=true ;;
            vless-reality|anytls-reality|trojan-reality|vmess-reality) need_reality=true ;;
        esac
    done

    if $need_cert; then
        ensure_cert || return 1
    fi
    if $need_reality; then
        ensure_reality_keys || return 1
    fi

    local new_inbounds_file new_endpoints_file
    new_inbounds_file=$(mktemp "$TX"/singbox_new_inbounds.XXXXXX.json)
    new_endpoints_file=$(mktemp "$TX"/singbox_new_endpoints.XXXXXX.json)
    local one_file
    one_file=$(mktemp "$TX"/sb_new_one.XXXXXX.json)
    echo "[]" > "$new_inbounds_file"
    echo "[]" > "$new_endpoints_file"

    local port method psk uuid m obfs_psk cc xpath listen plugin up down mport zr hb flow transport wspath grpcsvc padding user domain certpath keypath email sni2
    for k in $to_add; do
        case "$k" in
            ss)
                port=$(ask_port "SS") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "SS 加密方式：1) 2022-blake3-aes-128-gcm(推荐) 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 [默认1]:"
                read -r m
                case "${m:-1}" in
                    1) method="2022-blake3-aes-128-gcm" ;;
                    2) method="2022-blake3-aes-256-gcm" ;;
                    3) method="aes-128-gcm" ;;
                    4) method="aes-256-gcm" ;;
                    5) method="chacha20-ietf-poly1305" ;;
                    *) method="2022-blake3-aes-128-gcm" ;;
                esac
                plugin="none"  # sing-box SS 入站不支持 SIP003 plugin 字段
                listen=$(ask_listen_addr)
                psk=$(ss_psk_for_method "$method")
                SS_PORT="$port"; SS_PSK="$psk"; SS_METHOD="$method"; SS_PLUGIN="$plugin"; SS_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg method "$method" --arg psk "$psk" \
                    '{type:"shadowsocks",listen:$listen,listen_port:$port,method:$method,password:$psk,tag:"ss-in"}' > "$one_file"
                ;;
            hy2)
                port=$(ask_port "HY2") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "HY2 混淆：1) 无混淆（推荐） 2) salamander（抗 UDP 指纹）[默认1]:"
                read -r m
                echo "HY2 上行带宽上限 Mbps（回车不限速；填了弱网 Brutal 发包更稳）:"
                read -r up; up="${up:-0}"; [[ "$up" =~ ^[0-9]+$ ]] || up=0
                echo "HY2 下行带宽上限 Mbps（回车不限速）:"
                read -r down; down="${down:-0}"; [[ "$down" =~ ^[0-9]+$ ]] || down=0
                echo "HY2 端口跳跃范围（如 20000-30000，UDP 被 QoS 时跳端口；回车不启用）:"
                read -r mport; mport="$(echo "${mport:-}" | tr -d '[:space:]')"
                if [ -n "$mport" ] && ! valid_port_range "$mport"; then warn "跳跃范围格式无效，不启用"; mport=""; fi
                listen=$(ask_listen_addr)
                psk=$(rand_pass)
                HY2_PORT="$port"; HY2_PSK="$psk"; HY2_UP_MBPS="$up"; HY2_DOWN_MBPS="$down"; HY2_MPORT="$mport"; HY2_LISTEN="$listen"
                if [ "${m:-1}" = "2" ]; then HY2_OBFS="salamander"; HY2_OBFS_PSK=$(rand_pass); else HY2_OBFS="none"; HY2_OBFS_PSK=""; fi
                jq -n --argjson port "$port" --arg listen "$listen" --arg psk "$psk" --arg obfs "$HY2_OBFS" --arg obfs_psk "$HY2_OBFS_PSK" \
                    --argjson up "$up" --argjson down "$down" \
                    '{type:"hysteria2",tag:"hy2-in",listen:$listen,listen_port:$port,users:[{password:$psk}]}
                     + (if $obfs=="salamander" then {obfs:{type:"salamander",password:$obfs_psk}} else {} end)
                     + (if $up>0 then {up_mbps:$up} else {} end)
                     + (if $down>0 then {down_mbps:$down} else {} end)
                     + {tls:{enabled:true,alpn:["h3"],certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            tuic)
                port=$(ask_port "TUIC") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "TUIC 拥塞控制：1) bbr（推荐） 2) cubic 3) new_reno [默认1]:"
                read -r m
                case "${m:-1}" in 1) cc="bbr" ;; 2) cc="cubic" ;; 3) cc="new_reno" ;; *) cc="bbr" ;; esac
                echo "TUIC 0-RTT：1) 关闭（推荐防重放） 2) 开启（首包更快）[默认1]:"
                read -r m; zr=false; [ "${m:-1}" = "2" ] && zr=true
                echo "TUIC 心跳间隔秒（回车默认 10，保活 NAT）:"
                read -r hb; hb="${hb:-10}"; [[ "$hb" =~ ^[0-9]+$ ]] || hb=10
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid); psk=$(rand_pass)
                TUIC_PORT="$port"; TUIC_UUID="$uuid"; TUIC_PSK="$psk"; TUIC_CC="$cc"; TUIC_ZERO_RTT="$zr"; TUIC_HEARTBEAT="$hb"; TUIC_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --arg psk "$psk" --arg cc "$cc" --argjson zr "$zr" --arg hb "${hb}s" \
                    '{type:"tuic",tag:"tuic-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,password:$psk}],congestion_control:$cc,zero_rtt_handshake:$zr,heartbeat:$hb,tls:{enabled:true,alpn:["h3"],certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            vless-reality)
                port=$(ask_port "VLESS Reality") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "VLESS flow：1) xtls-rprx-vision（推荐直连最快） 2) 无 flow（兼容老客户端）[默认1]:"
                read -r m; flow="xtls-rprx-vision"; [ "${m:-1}" = "2" ] && flow=""
                echo "VLESS 传输：1) TCP（推荐） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[默认1]:"
                read -r m; transport="tcp"; wspath="/vless"; grpcsvc="GunService"
                case "${m:-1}" in
                    2) transport="ws"; flow=""; echo "WS 路径（回车默认 /vless）:"; read -r wspath; wspath="${wspath:-/vless}" ;;
                    3) transport="grpc"; flow=""; echo "gRPC service_name（回车默认 GunService）:"; read -r grpcsvc; grpcsvc="${grpcsvc:-GunService}" ;;
                esac
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid)
                REALITY_PORT="$port"; REALITY_UUID="$uuid"; VLESS_FLOW="$flow"; VLESS_TRANSPORT="$transport"; VLESS_WS_PATH="$wspath"; VLESS_GRPC_SERVICE="$grpcsvc"; REALITY_LISTEN="$listen"
                tj='null'
                [ "$transport" = "ws" ] && tj=$(jq -n --arg path "$wspath" '{type:"ws",path:$path}')
                [ "$transport" = "grpc" ] && tj=$(jq -n --arg svc "$grpcsvc" '{type:"grpc",service_name:$svc}')
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --arg flow "$flow" --argjson transport "$tj" \
                    --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                    '{type:"vless",tag:"vless-in",listen:$listen,listen_port:$port,users:[({uuid:$uuid}+(if $flow!="" then {flow:$flow} else {} end))],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}
                     + (if $transport!=null then {transport:$transport} else {} end)' > "$one_file"
                ;;
            vless-tls)
                port=$(ask_port "VLESS TLS") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "VLESS 传输：1) TCP（推荐） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[默认1]:"
                read -r m; transport="tcp"; wspath="/vless"; grpcsvc="GunService"
                case "${m:-1}" in
                    2) transport="ws"; echo "WS 路径（回车默认 /vless）:"; read -r wspath; wspath="${wspath:-/vless}" ;;
                    3) transport="grpc"; echo "gRPC service_name（回车默认 GunService）:"; read -r grpcsvc; grpcsvc="${grpcsvc:-GunService}" ;;
                esac
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid)
                VLESS_TLS_PORT="$port"; VLESS_TLS_UUID="$uuid"; VLESS_TLS_LISTEN="$listen"
                tj='null'
                [ "$transport" = "ws" ] && tj=$(jq -n --arg path "$wspath" '{type:"ws",path:$path}')
                [ "$transport" = "grpc" ] && tj=$(jq -n --arg svc "$grpcsvc" '{type:"grpc",service_name:$svc}')
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --argjson transport "$tj" \
                    '{type:"vless",tag:"vless-tls-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid}],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}
                     + (if $transport!=null then {transport:$transport} else {} end)' > "$one_file"
                ;;
            anytls-reality)
                port=$(ask_port "AnyTLS Reality") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "AnyTLS padding：1) 关闭（默认省流量） 2) 开启填充方案（抗指纹）[默认1]:"
                read -r m; padding="off"; [ "${m:-1}" = "2" ] && padding="on"
                listen=$(ask_listen_addr)
                ANYTLS_PORT="$port"; ANYTLS_PADDING="$padding"; ANYTLS_LISTEN="$listen"
                ANYTLS_USER=$(openssl rand -hex 4)
                ANYTLS_PSK=$(rand_pass)
                pj='[]'; [ "$padding" = "on" ] && pj='["stop=8","0=30-30","1=100-400","2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000","3=9-9,500-1000"]'
                jq -n --argjson port "$port" --arg listen "$listen" --arg user "$ANYTLS_USER" --arg psk "$ANYTLS_PSK" --argjson padding "$pj" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                    '{type:"anytls",tag:"anytls-in",listen:$listen,listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:$padding,tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$one_file"
                ;;
            anytls-tls)
                port=$(ask_port "AnyTLS TLS") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "AnyTLS padding：1) 关闭（默认省流量） 2) 开启填充方案（抗指纹）[默认1]:"
                read -r m; padding="off"; [ "${m:-1}" = "2" ] && padding="on"
                listen=$(ask_listen_addr)
                ANYTLS_TLS_PORT="$port"; ANYTLS_TLS_LISTEN="$listen"
                ANYTLS_TLS_USER=$(openssl rand -hex 4)
                ANYTLS_TLS_PSK=$(rand_pass)
                pj='[]'; [ "$padding" = "on" ] && pj='["stop=8","0=30-30","1=100-400","2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000","3=9-9,500-1000"]'
                jq -n --argjson port "$port" --arg listen "$listen" --arg user "$ANYTLS_TLS_USER" --arg psk "$ANYTLS_TLS_PSK" --argjson padding "$pj" \
                    '{type:"anytls",tag:"anytls-tls-in",listen:$listen,listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:$padding,tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            trojan-tls)
                port=$(ask_port "Trojan TLS") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                echo "Trojan 传输：TCP（经典模式，WS/gRPC 请用 VLESS/VMess）"
                listen=$(ask_listen_addr)
                psk=$(rand_pass)
                TROJAN_TLS_PORT="$port"; TROJAN_TLS_PSK="$psk"; TROJAN_TLS_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg psk "$psk" \
                    '{type:"trojan",tag:"trojan-tls-in",listen:$listen,listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            trojan-reality)
                port=$(ask_port "Trojan Reality") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                listen=$(ask_listen_addr)
                psk=$(rand_pass)
                TROJAN_REALITY_PORT="$port"; TROJAN_REALITY_PSK="$psk"; TROJAN_REALITY_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg psk "$psk" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                    '{type:"trojan",tag:"trojan-reality-in",listen:$listen,listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$one_file"
                ;;
            vmess-ws)
                port=$(ask_port "VMess WS") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                echo "VMess WS 路径（回车默认 /vmess，套 CDN 时与回源一致）:"
                read -r wspath; wspath="${wspath:-/vmess}"
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid)
                VMESS_WS_PORT="$port"; VMESS_WS_UUID="$uuid"; VMESS_WS_PATH="$wspath"; VMESS_WS_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --arg path "$wspath" \
                    '{type:"vmess",tag:"vmess-ws-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,alterId:0}],transport:{type:"ws",path:$path},tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            vmess-reality)
                port=$(ask_port "VMess Reality") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid)
                VMESS_REALITY_PORT="$port"; VMESS_REALITY_UUID="$uuid"; VMESS_REALITY_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                    '{type:"vmess",tag:"vmess-reality-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,alterId:0}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}' > "$one_file"
                ;;
            naive)
                warn "NaiveProxy 必须用域名 + 真证书（自签客户端会拒绝），没有域名将跳过"
                echo "请输入已解析到本机的域名（回车跳过 NaiveProxy）:"
                read -r domain; domain="$(echo "${domain:-}" | tr -d '[:space:]')"
                if [ -z "$domain" ] || ! valid_domain "$domain"; then
                    warn "未提供有效域名，跳过 NaiveProxy（其他协议不受影响）"
                    echo "null" > "$one_file"
                    NAIVE_SKIPPED=true
                else
                    echo "证书方式：1) ACME 自动签发（需 80/443 可达） 2) 已有证书文件 [默认1]:"
                    read -r m; certpath=""; keypath=""; email=""
                    if [ "${m:-1}" = "2" ]; then
                        echo "证书 fullchain 路径:"; read -r certpath
                        echo "私钥 key 路径:"; read -r keypath
                    else
                        echo "ACME 邮箱（回车用 admin@$domain）:"; read -r email; email="${email:-admin@$domain}"
                    fi
                    if [ "${m:-1}" = "2" ] && ! verify_cert "$certpath" "$keypath" "$domain"; then
                        warn "证书或私钥无效，跳过 NaiveProxy"
                        echo "null" > "$one_file"; NAIVE_SKIPPED=true
                    else
                        port=$(ask_port "NaiveProxy") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                        listen=$(ask_listen_addr)
                        user="naive$(openssl rand -hex 3)"; psk=$(rand_pass)
                        NAIVE_PORT="$port"; NAIVE_USER="$user"; NAIVE_PSK="$psk"; NAIVE_DOMAIN="$domain"
                        NAIVE_CERT="$certpath"; NAIVE_KEY="$keypath"; NAIVE_ACME_EMAIL="$email"; NAIVE_LISTEN="$listen"; NAIVE_SKIPPED=false
                        if [ -n "$certpath" ]; then
                            jq -n --argjson port "$port" --arg listen "$listen" --arg user "$user" --arg psk "$psk" --arg domain "$domain" --arg cert "$certpath" --arg key "$keypath" \
                                '{type:"naive",tag:"naive-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}],tls:{enabled:true,server_name:$domain,certificate_path:$cert,key_path:$key}}' > "$one_file"
                        else
                            jq -n --argjson port "$port" --arg listen "$listen" --arg user "$user" --arg psk "$psk" --arg domain "$domain" --arg email "$email" \
                                '{type:"naive",tag:"naive-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}],tls:{enabled:true,server_name:$domain,certificate_provider:{type:"acme",domain:[$domain],email:$email}}}' > "$one_file"
                        fi
                    fi
                fi
                ;;
            shadowtls)
                port=$(ask_port "ShadowTLS") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                echo "ShadowTLS 握手伪装 SNI（回车默认 www.microsoft.com）:"
                read -r sni2; sni2="$(echo "${sni2:-www.microsoft.com}" | tr -d '[:space:]')"
                [[ "$sni2" =~ ^[A-Za-z0-9.-]+$ ]] || sni2="www.microsoft.com"
                listen=$(ask_listen_addr)
                psk=$(rand_pass)
                SHADOWTLS_PORT="$port"; SHADOWTLS_PSK="$psk"; SHADOWTLS_SNI="$sni2"; SHADOWTLS_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg psk "$psk" --arg sni "$sni2" \
                    '{type:"shadowtls",tag:"shadowtls-in",listen:$listen,listen_port:$port,version:3,users:[{name:"shadowtls",password:$psk}],handshake:{server:$sni,server_port:443},detour:"ss-in"}' > "$one_file"
                ;;
            socks)
                port=$(ask_port "SOCKS5") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                listen=$(ask_listen_addr)
                user="socks$(openssl rand -hex 3)"; psk=$(rand_pass)
                SOCKS_PORT="$port"; SOCKS_USER="$user"; SOCKS_PSK="$psk"; SOCKS_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg user "$user" --arg psk "$psk" \
                    '{type:"socks",tag:"socks-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}]}' > "$one_file"
                ;;
            http)
                port=$(ask_port "HTTP 代理") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                listen=$(ask_listen_addr)
                user="http$(openssl rand -hex 3)"; psk=$(rand_pass)
                HTTP_PORT="$port"; HTTP_USER="$user"; HTTP_PSK="$psk"; HTTP_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg user "$user" --arg psk "$psk" \
                    '{type:"http",tag:"http-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}]}' > "$one_file"
                ;;
            wireguard)
                port=$(ask_port "WireGuard") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                generate_wg_keys || { err "WireGuard 密钥生成失败"; rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                WIREGUARD_PORT="$port"
                jq -n --argjson port "$port" --arg pk "$WG_SERVER_PK" --arg peer_pub "$WG_PEER_PUB" \
                    '{type:"wireguard",tag:"wireguard-in",listen_port:$port,address:["10.66.66.1/24"],private_key:$pk,peers:[{public_key:$peer_pub,allowed_ips:["10.66.66.2/32"]}]}' > "$one_file"
                ;;
        esac
        # null 表示跳过（如 Naive 无域名）；wireguard 进 endpoints，其余进 inbounds
        if [ "$(cat "$one_file")" = "null" ]; then
            continue
        fi
        if [ "$k" = "wireguard" ]; then
            if ! jq --slurpfile one "$one_file" '. + $one' "$new_endpoints_file" > "${new_endpoints_file}.tmp"; then
                err "生成 endpoint 配置失败"
                rm -f "$new_inbounds_file" "$new_endpoints_file" "${new_endpoints_file}.tmp" "$one_file"
                return 1
            fi
            mv "${new_endpoints_file}.tmp" "$new_endpoints_file"
            continue
        fi
        if ! jq --slurpfile one "$one_file" '. + $one' "$new_inbounds_file" > "${new_inbounds_file}.tmp"; then
            err "生成入站配置失败"
            rm -f "$new_inbounds_file" "${new_inbounds_file}.tmp" "$one_file"
            return 1
        fi
        mv "${new_inbounds_file}.tmp" "$new_inbounds_file"
    done
    rm -f "$one_file"

    # 把新入站追加进配置（已有入站原样保留）
    # 注意：new_inbounds_file 本身已是 JSON 数组，不能用 --slurpfile（会再包一层数组），改用 -s
    if ! jq -s '.[0].inbounds += .[1] | .[0].endpoints = ((.[0].endpoints // []) + .[2]) | if (.[0].endpoints|length)==0 then del(.[0].endpoints) else . end | .[0]' "$CONFIG_PATH" "$new_inbounds_file" "$new_endpoints_file" > "${CONFIG_PATH}.tmp"; then
        err "写入配置失败,已恢复原配置"
        rm -f "$new_inbounds_file" "$new_endpoints_file" "${CONFIG_PATH}.tmp"
        return 1
    fi
    mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"

    # 更新协议开关（.protocols 与 .config_cache 都要改）
    for k in $to_add; do
        case "$k" in
            ss) ENABLE_SS=true ;;
            hy2) ENABLE_HY2=true ;;
            tuic) ENABLE_TUIC=true ;;
            vless-reality) ENABLE_REALITY=true ;;
            vless-tls) ENABLE_VLESS_TLS=true ;;
            anytls-reality) ENABLE_ANYTLS=true ;;
            anytls-tls) ENABLE_ANYTLS_TLS=true ;;
            trojan-tls) ENABLE_TROJAN_TLS=true ;;
            trojan-reality) ENABLE_TROJAN_REALITY=true ;;
            vmess-ws) ENABLE_VMESS_WS=true ;;
            vmess-reality) ENABLE_VMESS_REALITY=true ;;
            naive) [ "${NAIVE_SKIPPED:-false}" = "true" ] || ENABLE_NAIVE=true ;;
            shadowtls) ENABLE_SHADOWTLS=true ;;
            socks) ENABLE_SOCKS=true ;;
            http) ENABLE_HTTP=true ;;
            wireguard) ENABLE_WIREGUARD=true ;;
        esac
    done
    # 把新协议凭据追加进缓存（与安装脚本同一格式；链接实际以 config.json 为准）
    for k in $to_add; do
        case "$k" in
            ss) printf 'SS_PORT=%s\nSS_PSK=%s\nSS_METHOD=%s\nSS_PLUGIN=%s\nSS_LISTEN=%s\n' "$SS_PORT" "$SS_PSK" "$SS_METHOD" "${SS_PLUGIN:-none}" "${SS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            hy2) printf 'HY2_PORT=%s\nHY2_PSK=%s\nHY2_OBFS=%s\nHY2_OBFS_PSK=%s\nHY2_UP_MBPS=%s\nHY2_DOWN_MBPS=%s\nHY2_MPORT=%s\nHY2_LISTEN=%s\n' "$HY2_PORT" "$HY2_PSK" "$HY2_OBFS" "$HY2_OBFS_PSK" "${HY2_UP_MBPS:-0}" "${HY2_DOWN_MBPS:-0}" "${HY2_MPORT:-}" "${HY2_LISTEN:-::}" >> "$CACHE_FILE" ;;
            tuic) printf 'TUIC_PORT=%s\nTUIC_UUID=%s\nTUIC_PSK=%s\nTUIC_CC=%s\nTUIC_ZERO_RTT=%s\nTUIC_HEARTBEAT=%s\nTUIC_LISTEN=%s\n' "$TUIC_PORT" "$TUIC_UUID" "$TUIC_PSK" "$TUIC_CC" "${TUIC_ZERO_RTT:-false}" "${TUIC_HEARTBEAT:-10}" "${TUIC_LISTEN:-::}" >> "$CACHE_FILE" ;;
            vless-reality) printf 'REALITY_PORT=%s\nREALITY_UUID=%s\nREALITY_PK=%s\nREALITY_SID=%s\nREALITY_PUB=%s\nREALITY_SNI=%s\n' "$REALITY_PORT" "$REALITY_UUID" "$REALITY_PK" "$REALITY_SID" "$REALITY_PUB" "$REALITY_SNI" >> "$CACHE_FILE" ;;
            vless-tls) printf 'VLESS_TLS_PORT=%s\nVLESS_TLS_UUID=%s\n' "$VLESS_TLS_PORT" "$VLESS_TLS_UUID" >> "$CACHE_FILE" ;;
            anytls-reality) printf 'ANYTLS_PORT=%s\nANYTLS_USER=%s\nANYTLS_PSK=%s\n' "$ANYTLS_PORT" "$ANYTLS_USER" "$ANYTLS_PSK" >> "$CACHE_FILE" ;;
            anytls-tls) printf 'ANYTLS_TLS_PORT=%s\nANYTLS_TLS_USER=%s\nANYTLS_TLS_PSK=%s\nANYTLS_TLS_LISTEN=%s\n' "$ANYTLS_TLS_PORT" "$ANYTLS_TLS_USER" "$ANYTLS_TLS_PSK" "${ANYTLS_TLS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            trojan-tls) printf 'TROJAN_TLS_PORT=%s\nTROJAN_TLS_PSK=%s\nTROJAN_TLS_LISTEN=%s\n' "$TROJAN_TLS_PORT" "$TROJAN_TLS_PSK" "${TROJAN_TLS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            trojan-reality) printf 'TROJAN_REALITY_PORT=%s\nTROJAN_REALITY_PSK=%s\nTROJAN_REALITY_LISTEN=%s\nREALITY_PK=%s\nREALITY_SID=%s\nREALITY_PUB=%s\nREALITY_SNI=%s\n' "$TROJAN_REALITY_PORT" "$TROJAN_REALITY_PSK" "${TROJAN_REALITY_LISTEN:-::}" "$REALITY_PK" "$REALITY_SID" "$REALITY_PUB" "$REALITY_SNI" >> "$CACHE_FILE" ;;
            vmess-ws) printf 'VMESS_WS_PORT=%s\nVMESS_WS_UUID=%s\nVMESS_WS_PATH=%s\nVMESS_WS_LISTEN=%s\n' "$VMESS_WS_PORT" "$VMESS_WS_UUID" "${VMESS_WS_PATH:-/vmess}" "${VMESS_WS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            vmess-reality) printf 'VMESS_REALITY_PORT=%s\nVMESS_REALITY_UUID=%s\nVMESS_REALITY_LISTEN=%s\nREALITY_PK=%s\nREALITY_SID=%s\nREALITY_PUB=%s\nREALITY_SNI=%s\n' "$VMESS_REALITY_PORT" "$VMESS_REALITY_UUID" "${VMESS_REALITY_LISTEN:-::}" "$REALITY_PK" "$REALITY_SID" "$REALITY_PUB" "$REALITY_SNI" >> "$CACHE_FILE" ;;
            naive) [ "${NAIVE_SKIPPED:-false}" = "true" ] || printf 'NAIVE_PORT=%s\nNAIVE_USER=%s\nNAIVE_PSK=%s\nNAIVE_DOMAIN=%s\nNAIVE_CERT=%s\nNAIVE_KEY=%s\nNAIVE_ACME_EMAIL=%s\nNAIVE_LISTEN=%s\n' "$NAIVE_PORT" "$NAIVE_USER" "$NAIVE_PSK" "$NAIVE_DOMAIN" "${NAIVE_CERT:-}" "${NAIVE_KEY:-}" "${NAIVE_ACME_EMAIL:-}" "${NAIVE_LISTEN:-::}" >> "$CACHE_FILE" ;;
            shadowtls) printf 'SHADOWTLS_PORT=%s\nSHADOWTLS_PSK=%s\nSHADOWTLS_SNI=%s\nSHADOWTLS_LISTEN=%s\n' "$SHADOWTLS_PORT" "$SHADOWTLS_PSK" "${SHADOWTLS_SNI:-www.microsoft.com}" "${SHADOWTLS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            socks) printf 'SOCKS_PORT=%s\nSOCKS_USER=%s\nSOCKS_PSK=%s\nSOCKS_LISTEN=%s\n' "$SOCKS_PORT" "$SOCKS_USER" "$SOCKS_PSK" "${SOCKS_LISTEN:-::}" >> "$CACHE_FILE" ;;
            http) printf 'HTTP_PORT=%s\nHTTP_USER=%s\nHTTP_PSK=%s\nHTTP_LISTEN=%s\n' "$HTTP_PORT" "$HTTP_USER" "$HTTP_PSK" "${HTTP_LISTEN:-::}" >> "$CACHE_FILE" ;;
            wireguard) printf 'WIREGUARD_PORT=%s\nWG_SERVER_PK=%s\nWG_SERVER_PUB=%s\nWG_PEER_PK=%s\nWG_PEER_PUB=%s\n' "$WIREGUARD_PORT" "$WG_SERVER_PK" "$WG_SERVER_PUB" "$WG_PEER_PK" "$WG_PEER_PUB" >> "$CACHE_FILE" ;;
        esac
    done
    commit_panel
    info "新协议已添加"
}
