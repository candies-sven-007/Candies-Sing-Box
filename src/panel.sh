#!/usr/bin/env bash
set -euo pipefail
umask 077

# include: common
NONINTERACTIVE=0
detect_os
# include: address
# include: links
# include: reader
# include: adapter
# include: maintenance
# 服务控制（按 init 分发）
service_start() { svc_ctl start && wait_healthy; }
service_stop() { svc_ctl stop; }
service_restart() { svc_ctl restart && wait_healthy; }
service_status() { svc_ctl status; }
# 查看URI
action_view_uri() {
    info "正在生成并显示 URI..."
    generate_uris || { err "生成 URI 失败"; return 1; }
    echo ""
    cat /etc/sing-box/uris.txt
    if command -v qrencode >/dev/null 2>&1; then
        local line
        { grep -E '^(ss|hy2|tuic|vless|anytls|trojan|vmess|naive\+https|shadowtls|socks5|http)://' /etc/sing-box/uris.txt || true; } | while IFS= read -r line; do
            echo "二维码: $line"
            qrencode -t ANSIUTF8 "$line" || true
        done
    else
        info "提示: 安装 qrencode 后可在此显示链接二维码（apt/apk/yum install qrencode）"
    fi
}

# 查看配置文件路径
action_view_config() {
    echo "$CONFIG_PATH"
}

# WireGuard 密钥对（服务端 + 预置 peer）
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
    [ -n "$WG_SERVER_PK" ] && [ -n "$WG_PEER_PK" ]
}

# Reality 密钥对（已有就复用，没有就生成）
ensure_reality_keys() {
    local existing_pk existing_sid sni_input keys
    existing_pk=$(jq -r '.inbounds[] | select(.tls.reality.enabled == true) | .tls.reality.private_key // empty' "$CONFIG_PATH" | head -n1)
    if [ -n "$existing_pk" ]; then
        REALITY_PK="$existing_pk"
        REALITY_SID=$(jq -r '.inbounds[] | select(.tls.reality.enabled == true) | .tls.reality.short_id[0] // empty' "$CONFIG_PATH" | head -n1)
        [ -f "$STATE/.reality_pub" ] && REALITY_PUB=$(cat "$STATE/.reality_pub")
        REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
        info "复用已有 Reality 密钥对"
        return 0
    fi
    # 配置里没有，再看缓存里是否留有上次的密钥对（卸载/切换后保留，复用可保持订阅链接不变）
    if [ -n "${REALITY_PK:-}" ] && [ -n "${REALITY_PUB:-}" ] && [ -n "${REALITY_SID:-}" ]; then
        REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
        info "复用缓存里的 Reality 密钥对"
        return 0
    fi
    if ! command -v sing-box >/dev/null 2>&1; then
        err "sing-box 未安装,无法生成 Reality 密钥"
        return 1
    fi
    info "生成 Reality 密钥对..."
    keys=$(sing-box generate reality-keypair) || { err "生成 Reality 密钥失败"; return 1; }
    REALITY_PK=$(echo "$keys" | grep "PrivateKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_PUB=$(echo "$keys" | grep "PublicKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_SID=$(sing-box generate rand 8 --hex) || { err "生成 Reality ShortID 失败"; return 1; }
    if [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "Reality 密钥生成结果为空"
        return 1
    fi
    read -p "请输入 Reality 的 SNI(留空默认 addons.mozilla.org): " sni_input
    sni_input="$(echo "$sni_input" | tr -d '[:space:]')"
    if [[ -n "$sni_input" ]] && ! valid_domain "$sni_input"; then
        err "SNI 格式无效: $sni_input"
        return 1
    fi
    REALITY_SNI="$(echo "${sni_input:-addons.mozilla.org}" | tr -d '[:space:]')"
    mkdir -p "$STATE"
    echo -n "$REALITY_PUB" > "$STATE/.reality_pub"
    echo -n "$REALITY_SID" > "$STATE/.reality_sid"
    info "Reality 密钥已生成"
}

# 更新 .config_cache 里的协议开关（read_config 先读 .protocols 再读缓存，两个都要改）
# 写 .protocols（全部开关）
write_protocols() {
    local key
    : > "$STATE/.protocols"
    for key in ENABLE_SS ENABLE_HY2 ENABLE_TUIC ENABLE_REALITY ENABLE_ANYTLS ENABLE_VLESS_TLS ENABLE_ANYTLS_TLS \
        ENABLE_TROJAN_TLS ENABLE_TROJAN_REALITY ENABLE_VMESS_WS ENABLE_VMESS_REALITY \
        ENABLE_NAIVE ENABLE_SHADOWTLS ENABLE_SOCKS ENABLE_HTTP ENABLE_WIREGUARD; do
        echo "${key}=${!key:-false}" >> "$STATE/.protocols"
    done
}

update_cache_flags() {
    local key val
    for key in ENABLE_SS ENABLE_HY2 ENABLE_TUIC ENABLE_REALITY ENABLE_ANYTLS ENABLE_VLESS_TLS ENABLE_ANYTLS_TLS \
        ENABLE_TROJAN_TLS ENABLE_TROJAN_REALITY ENABLE_VMESS_WS ENABLE_VMESS_REALITY \
        ENABLE_NAIVE ENABLE_SHADOWTLS ENABLE_SOCKS ENABLE_HTTP ENABLE_WIREGUARD; do
        val="${!key:-false}"
        if grep -q "^${key}=" "$CACHE_FILE" 2>/dev/null; then
            sed -i "s|^${key}=.*|${key}=${val}|" "$CACHE_FILE"
        else
            echo "${key}=${val}" >> "$CACHE_FILE"
        fi
    done
}


# include: add
# include: manage
# include: export
# 查看实时连接：按协议端口汇总连接数与来源 IP
action_connections() {
    read_config || return 1
    if ! command -v ss >/dev/null 2>&1; then
        err "缺少 ss 命令（iproute2）"
        return 1
    fi
    info "=== 实时连接（sing-box 各协议端口）==="
    local tag port name lines count
    for tag in $(installed_tags); do
        port=$(tag_port "$tag"); name=$(tag_to_name "$tag")
        [ -n "$port" ] || continue
        lines=$( { ss -tnp 2>/dev/null; ss -unp 2>/dev/null; } | grep -E ":${port}[[:space:]]" | grep -v LISTEN || true)
        count=$(printf "%s" "$lines" | grep -c . || true)
        [ -z "$lines" ] && count=0
        echo "$name 端口 $port：连接 $count"
        if [ "$count" -gt 0 ]; then
            printf "%s\n" "$lines" | awk '{print $5}' | sed 's/:[0-9]*$//; s/^\[//; s/\]$//' | sort | uniq -c | sort -rn | head -10 | sed 's/^/    来源 /'
        fi
    done
    echo ""
    info "sing-box 进程连接明细（前 30 条）:"
    { ss -tnp 2>/dev/null; ss -unp 2>/dev/null; } | grep -i sing-box | head -30 || echo "（无）"
}

acquire_lock

show_menu() {
    read_config 2>/dev/null || true

    cat <<'MENU'

==========================
 Candies Sing-box 管理面板 (快捷指令candies-sb)
==========================
1) 查看协议链接
2) 查看配置文件路径
3) 编辑配置文件
MENU

    # 构建协议重置选项映射
    declare -g -A MENU_MAP=()
    local option=4

    # 添加新协议（固定选项）
    MENU_MAP[$option]="add_protocol"
    echo "$option) 添加新协议"
    option=$((option + 1))

    # 卸载协议（固定选项）
    MENU_MAP[$option]="uninstall_protocol"
    echo "$option) 卸载协议（备份凭据，可恢复）"
    option=$((option + 1))

    # 恢复已卸载协议（有备份时才显示）
    if [ -n "$(ls /etc/sing-box/.removed/*.json 2>/dev/null)" ]; then
        MENU_MAP[$option]="restore_protocol"
        echo "$option) 恢复已卸载协议（凭据不变）"
        option=$((option + 1))
    fi

    # 切换协议变体（固定选项）
    MENU_MAP[$option]="switch_variant"
    echo "$option) 切换协议变体（保留端口凭据）"
    option=$((option + 1))

    local tag
    for tag in $(installed_tags); do
        MENU_MAP[$option]="reset_$tag"
        echo "$option) 重置 $(tag_to_name "$tag") 端口"
        option=$((option+1))
    done
    # 固定功能选项
    MENU_MAP[$option]="start"
    echo "$option) 启动服务"
    option=$((option + 1))

    MENU_MAP[$option]="stop"
    echo "$((option))) 停止服务"
    option=$((option + 1))

    MENU_MAP[$option]="restart"
    echo "$((option))) 重启服务"
    option=$((option + 1))

    MENU_MAP[$option]="status"
    echo "$((option))) 查看状态"
    option=$((option + 1))

    MENU_MAP[$option]="update"
    echo "$((option))) 更新 sing-box"
    option=$((option + 1))

    MENU_MAP[$option]="relay"
    echo "$((option))) 生成线路机脚本(出口为本机ss协议)"
    option=$((option + 1))

    MENU_MAP[$option]="uninstall"
    echo "$((option))) 卸载 sing-box"
    option=$((option + 1))

    MENU_MAP[$option]="connections"
    echo "$((option))) 查看实时连接"
    option=$((option+1))
    MENU_MAP[$option]="backup"
    echo "$option) 完整备份、校验、恢复、加密导出"

    cat <<MENU2
0) 退出
==========================
MENU2
}

# 主循环
while true; do
    show_menu
    read -r -p "请输入选项: " opt || break
    [[ "$opt" =~ ^[0-9]+$ ]] || continue
    if [[ "$opt" == 0 ]]; then break; fi
    # Do not use "if ( ... )" here: Bash would suppress errexit inside every action.
    set +e
    (
    set -e
    # 处理固定选项
    case "$opt" in
        1) action_view_uri ;;
        2) action_view_config ;;
        3) action_edit_config ;;
        *)
            # 处理动态选项
            action="${MENU_MAP[$opt]:-}"
            case "$action" in
                add_protocol) action_add_protocol ;;
                uninstall_protocol) action_uninstall_protocol ;;
                restore_protocol) action_restore_protocol ;;
                switch_variant) action_switch_variant ;;
                reset_*) reset_port "${action#reset_}" ;;
                backup) backup_menu ;;
                start) service_start && info "已启动" ;;
                stop) service_stop && info "已停止" ;;
                restart) service_restart && info "已重启" ;;
                status) service_status ;;
                update) action_update ;;
                relay) action_generate_relay ;;
                uninstall) action_uninstall; exit 0 ;;
                connections) action_connections ;;
                *) warn "无效选项: $opt" ;;
            esac
            ;;
    esac

    )
    rc=$?
    set -e
    if [[ "$rc" != 0 ]]; then warn "操作未完成"; fi
    [[ -x /usr/local/bin/candies-sb ]] || break
done
