#!/usr/bin/env bash
# =============================================================
# Candies Sing-box 多协议部署脚本
# Author  : Candies-Sven
# Repo    : https://github.com/candies-sven-007/Candies-Sing-Box
# Generated from src/ by python3 build.py. Do not edit the build artifact.
# Linux release assets are pinned by default and checked against GitHub SHA-256.
# =============================================================
set -euo pipefail
umask 077
# include: common
# include: guard

# 装前时间检查：与 HTTPS Date 头对比，偏差大时 Reality/TUIC 握手会失败
check_system_time() {
    local remote_epoch local_epoch diff
    remote_epoch=$(curl -sI --max-time 5 https://www.google.com 2>/dev/null | grep -i '^date:' | cut -d' ' -f2- | tr -d '\r' | xargs -I{} date -d '{}' +%s 2>/dev/null || true)
    [ -n "$remote_epoch" ] || return 0
    local_epoch=$(date +%s)
    diff=$((local_epoch - remote_epoch)); [ "$diff" -lt 0 ] && diff=$((-diff))
    if [ "$diff" -gt 120 ]; then
        warn "系统时间与网络时间偏差 ${diff} 秒，Reality/TUIC 等协议可能握手失败"
        warn "请先同步时间：chronyc makestep 或 systemctl restart systemd-timesyncd（Alpine: rc-service chronyd restart）"
    else
        info "系统时间正常（偏差 ${diff} 秒）"
    fi
}

# BBR 调优（询问或 ENABLE_BBR=1）
setup_bbr() {
    local want="${ENABLE_BBR:-}"
    if [ -z "$want" ]; then
        if [ "$NONINTERACTIVE" = "1" ]; then want=0; else
            local ans=""; prompt -p "启用 BBR + fq 网络调优？提升 HY2/TUIC/TCP 吞吐 [y/N]: " ans
            case "$ans" in [Yy]*) want=1 ;; *) want=0 ;; esac
        fi
    fi
    [ "$want" = "1" ] || return 0
    mkdir -p /etc/sysctl.d
    if [[ -e /etc/sysctl.d/99-candies-sb.conf ]]; then
        warn "已有 BBR 配置，保留原文件"
        return 0
    fi
    cat > /etc/sysctl.d/99-candies-sb.conf <<'SYSCTL'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
    sha256sum /etc/sysctl.d/99-candies-sb.conf > "$LIVE/.managed-bbr"
    if sysctl --system >/dev/null 2>&1; then
        info "BBR 调优已生效: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo bbr)"
    else
        warn "sysctl 生效失败（容器/权限限制？），配置已写入 /etc/sysctl.d/99-candies-sb.conf，重启后生效"
    fi
}

# Alpine 日志轮转
setup_logrotate() {
    case "$INIT_SYS" in openrc|sysv|runit) ;; *) return 0 ;; esac
    if command -v logrotate >/dev/null 2>&1 || [ -d /etc/logrotate.d ]; then
        mkdir -p /etc/logrotate.d
        [[ ! -e /etc/logrotate.d/sing-box ]] || return 0
        cat > /etc/logrotate.d/sing-box <<'LOGROTATE'
/var/log/sing-box.log /var/log/sing-box.err {
    daily
    rotate 7
    compress
    missingok
    notifempty
    copytruncate
}
LOGROTATE
        sha256sum /etc/logrotate.d/sing-box > "$LIVE/.managed-logrotate"
        info "日志轮转已配置: /etc/logrotate.d/sing-box（daily，保留 7 份）"
    else
        warn "未检测到 logrotate，日志 /var/log/sing-box.log 不会自动轮转，建议用包管理器安装 logrotate"
    fi
}

# -----------------------
# 检查 root 权限
check_root() {
    if [ "$(id -u)" != "0" ]; then
        err "此脚本需要 root 权限"
        err "请使用: sudo bash -c \"\$(curl -fsSL ...)\" 或切换到 root 用户"
        exit 1
    fi
}

install_panel() {
# 创建 sb 管理脚本
SB_PATH="/usr/local/bin/candies-sb"
info "正在创建 candies-sb 管理面板: $SB_PATH"

mkdir -p /usr/local/bin
panel_tmp=$(mktemp "$SB_PATH.new.XXXXXXXX")
trap 'rm -f "$panel_tmp"' EXIT
cat > "$panel_tmp" <<'SB_SCRIPT'
# include: panel
SB_SCRIPT
bash -n "$panel_tmp"
chmod 700 "$panel_tmp"
mv -f "$panel_tmp" "$SB_PATH"
trap - EXIT
ln -sf /usr/local/bin/candies-sb /usr/bin/candies-sb || warn "可直接使用 $SB_PATH"
info "✅ 管理面板已创建,可输入 candies-sb 打开管理面板"
}

check_root
detect_os
info "检测到系统: $(os_summary)"
acquire_lock
if [[ "${1:-}" == --panel-only ]]; then
    [[ -s "$CONFIG_PATH" ]] || { err "没有现有配置"; exit 1; }
    for dep in sing-box jq openssl ss; do
        command -v "$dep" >/dev/null || { err "缺少依赖 $dep"; exit 1; }
    done
    install_panel
    exit 0
fi
guard_reinstall
check_system_time

# -----------------------
# 安装依赖
install_deps() {
    info "安装系统依赖（包管理器: $PKG_MGR）..."
    if ! install_deps_by_pkg; then
        err "依赖安装失败"
        exit 1
    fi
    info "依赖安装完成"
}

install_deps

for dep in jq curl openssl ss sha256sum tar; do
    command -v "$dep" >/dev/null || { err "缺少依赖 $dep"; exit 1; }
done
begin_change
# Reinstall starts with fresh protocol metadata, preserving managed certificates.
rm -f "$CONFIG_PATH" "$CACHE_FILE" "$STATE/wireguard-client.conf" "$STATE/uris.txt" \
    "$STATE/.reality_pub" "$STATE/.reality_sid" "$STATE/relay_uri.txt"
: > "$STATE/.node_names"
# -----------------------
# 配置节点名称后缀
echo "请输入节点名称(留空则默认议名):"
user_name="${NODE_NAME:-}"
[ -n "$user_name" ] || prompt user_name
if [[ -n "$user_name" && ! "$user_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    err "节点名称只能包含字母、数字、点、下划线和连字符"
    exit 1
fi
if [[ -n "$user_name" ]]; then
    suffix="-${user_name}"
    echo "$suffix" > "$STATE/.node_names"
else
    suffix=""
fi

# -----------------------
# 选择要部署的协议
select_protocols() {
    # 全部开关默认关
    ENABLE_SS=false; ENABLE_HY2=false; ENABLE_TUIC=false
    ENABLE_REALITY=false; ENABLE_ANYTLS=false
    ENABLE_VLESS_TLS=false; ENABLE_ANYTLS_TLS=false
    ENABLE_TROJAN_TLS=false; ENABLE_TROJAN_REALITY=false
    ENABLE_VMESS_WS=false; ENABLE_VMESS_REALITY=false
    ENABLE_NAIVE=false; ENABLE_SHADOWTLS=false
    ENABLE_SOCKS=false; ENABLE_HTTP=false; ENABLE_WIREGUARD=false

    local protocol_input=""
    if [ -n "${PROTOCOLS:-}" ]; then
        # 非交互/环境变量指定：PROTOCOLS="ss hy2 tuic vless-reality vless-tls anytls-reality anytls-tls trojan-tls trojan-reality vmess-ws vmess-reality naive shadowtls socks http wireguard"
        info "按 PROTOCOLS 环境变量选择协议: $PROTOCOLS"
        local tok
        for tok in $PROTOCOLS; do
            case "$tok" in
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
                naive) ENABLE_NAIVE=true ;;
                shadowtls) ENABLE_SHADOWTLS=true ;;
                socks) ENABLE_SOCKS=true ;;
                http) ENABLE_HTTP=true ;;
                wireguard) ENABLE_WIREGUARD=true ;;
                *) warn "PROTOCOLS 里未知协议: $tok" ;;
            esac
        done
    else
        info "=== 选择要部署的协议 ==="
        echo "1) Shadowsocks (SS)        轻量老牌，UDP 支持好"
        echo "2) Hysteria2 (HY2)         UDP/QUIC，抗丢包，晚高峰稳"
        echo "3) TUIC                    UDP/QUIC，0-RTT 低延迟"
        echo "4) VLESS                   Reality/TLS 变体，抗检测主力"
        echo "5) AnyTLS                  Reality/TLS 变体，填充抗指纹"
        echo "6) Trojan                  TLS/Reality 变体，客户端全支持"
        echo "7) VMess                   WS+TLS(可套CDN)/Reality 变体"
        echo "8) NaiveProxy              HTTP/2 伪装，需域名+真证书"
        echo "9) ShadowTLS v3            套 SS 后端做 TLS 握手伪装"
        echo "10) SOCKS5                 账号密码，给特定软件用"
        echo "11) HTTP 代理              账号密码，浏览器/软件直填"
        echo "12) WireGuard              整机组网 VPN，生成客户端配置"
        echo ""
        echo "请输入要部署的协议编号(多个用空格分隔,如: 1 2 4):"
        prompt protocol_input
        local num v
        for num in $protocol_input; do
            case "$num" in
                1) ENABLE_SS=true ;;
                2) ENABLE_HY2=true ;;
                3) ENABLE_TUIC=true ;;
                4)
                    echo "--- VLESS 变体（多个用空格分隔）---"
                    echo "1) Reality + Vision（推荐，抗主动探测）"
                    echo "2) TLS（自签证书，简单直连）"
                    echo "请选择（默认 1）:"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_REALITY=true ;;
                        2) ENABLE_VLESS_TLS=true ;;
                        *) warn "无效选项: $v" ;;
                    esac; done
                    ;;
                5)
                    echo "--- AnyTLS 变体（多个用空格分隔）---"
                    echo "1) Reality（推荐）"
                    echo "2) TLS（自签证书）"
                    echo "请选择（默认 1）:"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_ANYTLS=true ;;
                        2) ENABLE_ANYTLS_TLS=true ;;
                        *) warn "无效选项: $v" ;;
                    esac; done
                    ;;
                6)
                    echo "--- Trojan 变体（多个用空格分隔）---"
                    echo "1) TLS（自签证书，经典 Trojan）"
                    echo "2) Reality（抗主动探测）"
                    echo "请选择（默认 1）:"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_TROJAN_TLS=true ;;
                        2) ENABLE_TROJAN_REALITY=true ;;
                        *) warn "无效选项: $v" ;;
                    esac; done
                    ;;
                7)
                    echo "--- VMess 变体（多个用空格分隔）---"
                    echo "1) WS + TLS（可套 CDN，自签证书）"
                    echo "2) Reality（抗主动探测）"
                    echo "请选择（默认 1）:"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_VMESS_WS=true ;;
                        2) ENABLE_VMESS_REALITY=true ;;
                        *) warn "无效选项: $v" ;;
                    esac; done
                    ;;
                8) ENABLE_NAIVE=true ;;
                9) ENABLE_SHADOWTLS=true ;;
                10) ENABLE_SOCKS=true ;;
                11) ENABLE_HTTP=true ;;
                12) ENABLE_WIREGUARD=true ;;
                *) warn "无效选项: $num" ;;
            esac
        done
    fi

    # ShadowTLS 需要 SS 后端：没选 SS 时自动一并添加
    if $ENABLE_SHADOWTLS && ! $ENABLE_SS; then
        warn "ShadowTLS 需要 SS 作为后端，已自动一并添加 Shadowsocks"
        ENABLE_SS=true
    fi

    if ! $ENABLE_SS && ! $ENABLE_HY2 && ! $ENABLE_TUIC && ! $ENABLE_REALITY && ! $ENABLE_VLESS_TLS \
       && ! $ENABLE_ANYTLS && ! $ENABLE_ANYTLS_TLS && ! $ENABLE_TROJAN_TLS && ! $ENABLE_TROJAN_REALITY \
       && ! $ENABLE_VMESS_WS && ! $ENABLE_VMESS_REALITY && ! $ENABLE_NAIVE && ! $ENABLE_SHADOWTLS \
       && ! $ENABLE_SOCKS && ! $ENABLE_HTTP && ! $ENABLE_WIREGUARD; then
        err "未选择任何协议,退出安装"
        exit 1
    fi

    mkdir -p "$STATE"
    cat > "$STATE/.protocols" <<EOF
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
EOF

    info "已选择协议:"
    $ENABLE_SS && echo "  - Shadowsocks"
    $ENABLE_HY2 && echo "  - Hysteria2"
    $ENABLE_TUIC && echo "  - TUIC"
    $ENABLE_REALITY && echo "  - VLESS Reality"
    $ENABLE_VLESS_TLS && echo "  - VLESS TLS"
    $ENABLE_ANYTLS && echo "  - AnyTLS Reality"
    $ENABLE_ANYTLS_TLS && echo "  - AnyTLS TLS"
    $ENABLE_TROJAN_TLS && echo "  - Trojan TLS"
    $ENABLE_TROJAN_REALITY && echo "  - Trojan Reality"
    $ENABLE_VMESS_WS && echo "  - VMess WS+TLS"
    $ENABLE_VMESS_REALITY && echo "  - VMess Reality"
    $ENABLE_NAIVE && echo "  - NaiveProxy"
    $ENABLE_SHADOWTLS && echo "  - ShadowTLS v3"
    $ENABLE_SOCKS && echo "  - SOCKS5"
    $ENABLE_HTTP && echo "  - HTTP 代理"
    $ENABLE_WIREGUARD && echo "  - WireGuard"

    export ENABLE_SS ENABLE_HY2 ENABLE_TUIC ENABLE_REALITY ENABLE_ANYTLS \
        ENABLE_VLESS_TLS ENABLE_ANYTLS_TLS ENABLE_TROJAN_TLS ENABLE_TROJAN_REALITY \
        ENABLE_VMESS_WS ENABLE_VMESS_REALITY ENABLE_NAIVE ENABLE_SHADOWTLS \
        ENABLE_SOCKS ENABLE_HTTP ENABLE_WIREGUARD
}

# 创建配置目录
mkdir -p "$STATE"
select_protocols

# -----------------------
# 选择SS加密方式（新增）
select_ss_method() {
    SS_PLUGIN="none"
    if ! $ENABLE_SS; then
        SS_METHOD="2022-blake3-aes-128-gcm"
        return 0
    fi

    info "=== 选择 Shadowsocks 加密方式 ==="
    echo "1) 2022-blake3-aes-128-gcm (推荐)"
    echo "2) 2022-blake3-aes-256-gcm"
    echo "3) aes-128-gcm"
    echo "4) aes-256-gcm"
    echo "5) chacha20-ietf-poly1305"
    echo ""
    echo "请输入选择(默认为 1):"
    prompt ss_method_choice

    case "${ss_method_choice:-1}" in
        1) SS_METHOD="2022-blake3-aes-128-gcm" ;;
        2) SS_METHOD="2022-blake3-aes-256-gcm" ;;
        3) SS_METHOD="aes-128-gcm" ;;
        4) SS_METHOD="aes-256-gcm" ;;
        5) SS_METHOD="chacha20-ietf-poly1305" ;;
        *)
            warn "无效选择，使用默认方式: 2022-blake3-aes-128-gcm"
            SS_METHOD="2022-blake3-aes-128-gcm"
            ;;
    esac

    info "已选择加密方式: $SS_METHOD"
    SS_PLUGIN="none"  # sing-box SS 入站不支持 SIP003 plugin 字段，obfs 选项已移除
    export SS_METHOD SS_PLUGIN
}

select_ss_method

# -----------------------
# 选择 HY2 混淆（新增）
select_hy2_obfs() {
    HY2_OBFS="none"; HY2_OBFS_PSK=""; HY2_UP_MBPS=0; HY2_DOWN_MBPS=0; HY2_MPORT=""
    if ! $ENABLE_HY2; then
        return 0
    fi
    info "=== 选择 Hysteria2 混淆 ==="
    echo "1) 无混淆（推荐，兼容性最好）"
    echo "2) salamander 混淆"
    echo ""
    echo "请输入选择(默认为 1):"
    prompt hy2_obfs_choice
    case "${hy2_obfs_choice:-1}" in
        2)
            HY2_OBFS="salamander"
            HY2_OBFS_PSK=$(rand_pass)
            info "已选择 salamander 混淆"
            ;;
        *) HY2_OBFS="none" ;;
    esac
    echo "HY2 上行带宽上限 Mbps（回车不限速；填了客户端会按此 Brutal 发包，弱网更稳）:"
    prompt HY2_UP_MBPS; HY2_UP_MBPS="${HY2_UP_MBPS:-0}"
    echo "HY2 下行带宽上限 Mbps（回车不限速）:"
    prompt HY2_DOWN_MBPS; HY2_DOWN_MBPS="${HY2_DOWN_MBPS:-0}"
    [[ "$HY2_UP_MBPS" =~ ^[0-9]+$ ]] || HY2_UP_MBPS=0
    [[ "$HY2_DOWN_MBPS" =~ ^[0-9]+$ ]] || HY2_DOWN_MBPS=0
    echo "HY2 端口跳跃范围（如 20000-30000，UDP 被 QoS 时客户端在范围内跳端口；回车不启用）:"
    prompt HY2_MPORT; HY2_MPORT="$(echo "${HY2_MPORT:-}" | tr -d '[:space:]')"
    if [ -n "$HY2_MPORT" ] && ! [[ "$HY2_MPORT" =~ ^[0-9]+-[0-9]+$ ]]; then
        warn "端口跳跃范围格式无效，已不启用"; HY2_MPORT=""
    fi
    export HY2_OBFS HY2_OBFS_PSK HY2_UP_MBPS HY2_DOWN_MBPS HY2_MPORT
}

select_hy2_obfs

# -----------------------
# 选择 TUIC 拥塞控制（新增）
select_tuic_cc() {
    TUIC_CC="bbr"; TUIC_ZERO_RTT=false; TUIC_HEARTBEAT=10
    if ! $ENABLE_TUIC; then
        return 0
    fi
    info "=== 选择 TUIC 拥塞控制 ==="
    echo "1) bbr（推荐）"
    echo "2) cubic"
    echo "3) new_reno"
    echo ""
    echo "请输入选择(默认为 1):"
    prompt tuic_cc_choice
    case "${tuic_cc_choice:-1}" in
        1) TUIC_CC="bbr" ;;
        2) TUIC_CC="cubic" ;;
        3) TUIC_CC="new_reno" ;;
        *)
            warn "无效选择，使用默认: bbr"
            TUIC_CC="bbr"
            ;;
    esac
    info "已选择拥塞控制: $TUIC_CC"
    echo "TUIC 0-RTT 握手：1) 关闭（推荐，防重放） 2) 开启（首包更快，有重放风险）[默认1]:"
    prompt tuic_0rtt_choice
    TUIC_ZERO_RTT=false; [ "${tuic_0rtt_choice:-1}" = "2" ] && TUIC_ZERO_RTT=true
    echo "TUIC 心跳间隔秒（回车默认 10，保活 NAT 映射）:"
    prompt TUIC_HEARTBEAT; TUIC_HEARTBEAT="${TUIC_HEARTBEAT:-10}"
    [[ "$TUIC_HEARTBEAT" =~ ^[0-9]+$ ]] || TUIC_HEARTBEAT=10
    export TUIC_CC TUIC_ZERO_RTT TUIC_HEARTBEAT
}

select_tuic_cc

# VLESS flow / 传输子菜单
VLESS_FLOW="xtls-rprx-vision"; VLESS_TRANSPORT="tcp"; VLESS_WS_PATH="/vless"; VLESS_GRPC_SERVICE="GunService"
if $ENABLE_REALITY || $ENABLE_VLESS_TLS; then
    info "=== VLESS 参数 ==="
    echo "flow：1) xtls-rprx-vision（推荐，Reality 直连最快） 2) 无 flow（兼容老客户端/套传输时）[默认1]:"
    prompt _c; [ "${_c:-1}" = "2" ] && VLESS_FLOW=""
    echo "传输：1) TCP（推荐直连） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[默认1]:"
    prompt _c
    case "${_c:-1}" in
        2) VLESS_TRANSPORT="ws"; VLESS_FLOW=""
           echo "WS 路径（回车默认 /vless）:"; prompt _p; VLESS_WS_PATH="${_p:-/vless}" ;;
        3) VLESS_TRANSPORT="grpc"; VLESS_FLOW=""
           echo "gRPC service_name（回车默认 GunService）:"; prompt _p; VLESS_GRPC_SERVICE="${_p:-GunService}" ;;
        *) VLESS_TRANSPORT="tcp" ;;
    esac
fi

# AnyTLS padding 子菜单
ANYTLS_PADDING="off"
if $ENABLE_ANYTLS || $ENABLE_ANYTLS_TLS; then
    info "=== AnyTLS 参数 ==="
    echo "padding 填充：1) 关闭（默认，流量最小） 2) 开启示例填充方案（抗流量指纹，费流量）[默认1]:"
    prompt _c; [ "${_c:-1}" = "2" ] && ANYTLS_PADDING="on"
fi

# VMess WS 路径
VMESS_WS_PATH="${VMESS_WS_PATH:-/vmess}"
if $ENABLE_VMESS_WS; then
    echo "VMess WS 路径（回车默认 /vmess，套 CDN 时与回源路径一致）:"
    prompt _p; VMESS_WS_PATH="${_p:-$VMESS_WS_PATH}"
fi

# NaiveProxy：需域名+真证书
NAIVE_DOMAIN="${NAIVE_DOMAIN:-}"; NAIVE_CERT=""; NAIVE_KEY=""; NAIVE_ACME_EMAIL="${NAIVE_ACME_EMAIL:-}"
if $ENABLE_NAIVE; then
    info "=== NaiveProxy 参数 ==="
    warn "NaiveProxy 必须用域名 + 真证书（自签证书客户端会拒绝），没有域名请跳过"
    if [ -z "$NAIVE_DOMAIN" ]; then
        echo "请输入已解析到本机的域名（回车跳过 NaiveProxy）:"
        prompt NAIVE_DOMAIN; NAIVE_DOMAIN="$(echo "${NAIVE_DOMAIN:-}" | tr -d '[:space:]')"
    fi
    if [ -z "$NAIVE_DOMAIN" ]; then
        warn "未提供域名，跳过 NaiveProxy（其他协议不受影响）"
        ENABLE_NAIVE=false
    elif ! valid_domain "$NAIVE_DOMAIN"; then
        warn "域名格式无效，跳过 NaiveProxy"; ENABLE_NAIVE=false; NAIVE_DOMAIN=""
    else
        echo "证书方式：1) ACME 自动签发（sing-box 内置，需 80/443 可达） 2) 已有证书文件路径 [默认1]:"
        prompt _c
        if [ "${_c:-1}" = "2" ]; then
            echo "证书 fullchain 路径:"; prompt NAIVE_CERT
            echo "私钥 key 路径:"; prompt NAIVE_KEY
            if ! verify_cert "$NAIVE_CERT" "$NAIVE_KEY" "$NAIVE_DOMAIN"; then
                warn "证书或私钥无效，跳过 NaiveProxy"; ENABLE_NAIVE=false
            fi
        else
            if [ -z "$NAIVE_ACME_EMAIL" ]; then
                echo "ACME 邮箱（回车用 admin@$NAIVE_DOMAIN）:"
                prompt NAIVE_ACME_EMAIL; NAIVE_ACME_EMAIL="${NAIVE_ACME_EMAIL:-admin@$NAIVE_DOMAIN}"
            fi
        fi
    fi
    # 同步 .protocols 里的开关
    sed -i "s|^ENABLE_NAIVE=.*|ENABLE_NAIVE=$ENABLE_NAIVE|" "$PROTOCOL_FILE"
fi

# ShadowTLS 握手 SNI
SHADOWTLS_SNI="${SHADOWTLS_SNI:-www.microsoft.com}"
if $ENABLE_SHADOWTLS; then
    echo "ShadowTLS 握手伪装 SNI（回车默认 www.microsoft.com，选大站域名）:"
    prompt _p; SHADOWTLS_SNI="$(echo "${_p:-$SHADOWTLS_SNI}" | tr -d '[:space:]')"
    valid_domain "$SHADOWTLS_SNI" || SHADOWTLS_SNI="www.microsoft.com"
fi

# -----------------------
# 在获取公网 IP 之前，询问连接ip和sni配置
echo ""
echo "请输入节点连接 IP 或 DDNS域名(留空默认出口IP):"
CUSTOM_IP="${CUSTOM_IP:-}"
[ -n "$CUSTOM_IP" ] || prompt CUSTOM_IP
CUSTOM_IP="$(echo "$CUSTOM_IP" | tr -d '[:space:]')"
if [[ -n "$CUSTOM_IP" ]] && ! valid_ip "$CUSTOM_IP" && ! valid_domain "$CUSTOM_IP"; then
    err "连接 IP/域名格式无效: $CUSTOM_IP"
    exit 1
fi

# 如果用户选择了 Reality 协议，询问 server_name(SNI)
REALITY_SNI="${REALITY_SNI:-}"
if $ENABLE_REALITY || $ENABLE_ANYTLS || $ENABLE_TROJAN_REALITY || $ENABLE_VMESS_REALITY; then
    echo ""
    echo "请输入 Reality 的 SNI(留空默认 addons.mozilla.org):"
    [ -n "$REALITY_SNI" ] || prompt REALITY_SNI
    REALITY_SNI="$(echo "${REALITY_SNI:-addons.mozilla.org}" | tr -d '[:space:]')"
    if ! valid_domain "$REALITY_SNI"; then
        err "SNI 格式无效: $REALITY_SNI"
        exit 1
    fi
else
    # 也设默认，方便后续统一处理（若未选 reality，也写入缓存以便 sb 读取）
    REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
fi


if ! $ENABLE_NAIVE && ! grep -q '=true$' "$PROTOCOL_FILE"; then err "没有可安装协议"; exit 1; fi
get_config() {
    info "开始配置端口和密码..."

    if $ENABLE_SS; then
        info "=== 配置 Shadowsocks (SS) ==="
        PORT_SS=$(ask_port "SS" "${SINGBOX_PORT_SS:-}")
        PSK_SS=$(ss_psk_for_method "$SS_METHOD")
        info "SS 端口: $PORT_SS"
        info "SS 加密方式: $SS_METHOD"
        LISTEN_SS=$(ask_listen_addr)
        info "SS 密码已自动生成"
    fi

    if $ENABLE_HY2; then
        info "=== 配置 Hysteria2 (HY2) ==="
        PORT_HY2=$(ask_port "HY2" "${SINGBOX_PORT_HY2:-}")
        PSK_HY2=$(rand_pass)
        info "HY2 端口: $PORT_HY2"
        LISTEN_HY2=$(ask_listen_addr)
        info "HY2 密码已自动生成"
    fi

    if $ENABLE_TUIC; then
        info "=== 配置 TUIC ==="
        PORT_TUIC=$(ask_port "TUIC" "${SINGBOX_PORT_TUIC:-}")
        PSK_TUIC=$(rand_pass)
        UUID_TUIC=$(rand_uuid)
        info "TUIC 端口: $PORT_TUIC"
        LISTEN_TUIC=$(ask_listen_addr)
        info "TUIC UUID 和密码已自动生成"
    fi

    if $ENABLE_REALITY; then
        info "=== 配置 VLESS Reality ==="
        PORT_REALITY=$(ask_port "REALITY" "${SINGBOX_PORT_REALITY:-}")
        UUID=$(rand_uuid)
        info "VLESS Reality 端口: $PORT_REALITY"
        LISTEN_REALITY=$(ask_listen_addr)
        info "VLESS Reality UUID 已自动生成"
    fi

    if $ENABLE_VLESS_TLS; then
        info "=== 配置 VLESS TLS ==="
        PORT_VLESS_TLS=$(ask_port "VLESS_TLS" "${SINGBOX_PORT_VLESS_TLS:-}")
        UUID_VLESS_TLS=$(rand_uuid)
        info "VLESS TLS 端口: $PORT_VLESS_TLS"
        LISTEN_VLESS_TLS=$(ask_listen_addr)
        info "VLESS TLS UUID 已自动生成"
    fi

    if $ENABLE_ANYTLS; then
        info "=== 配置 AnyTLS Reality ==="
        PORT_ANYTLS=$(ask_port "ANYTLS" "${SINGBOX_PORT_ANYTLS:-}")
        ANYTLS_USER=$(openssl rand -hex 4)
        ANYTLS_PSK=$(openssl rand -base64 16)

        info "AnyTLS Reality 端口: $PORT_ANYTLS"

        LISTEN_ANYTLS=$(ask_listen_addr)
        info "AnyTLS Reality 密码已自动生成"
    fi

    if $ENABLE_ANYTLS_TLS; then
        info "=== 配置 AnyTLS TLS ==="
        PORT_ANYTLS_TLS=$(ask_port "ANYTLS_TLS" "${SINGBOX_PORT_ANYTLS_TLS:-}")
        ANYTLS_TLS_USER=$(openssl rand -hex 4)
        ANYTLS_TLS_PSK=$(openssl rand -base64 16)
        info "AnyTLS TLS 端口: $PORT_ANYTLS_TLS"

        LISTEN_ANYTLS_TLS=$(ask_listen_addr)
        info "AnyTLS TLS 密码已自动生成"
    fi

    if $ENABLE_TROJAN_TLS; then
        info "=== 配置 Trojan TLS ==="
        PORT_TROJAN_TLS=$(ask_port "TROJAN_TLS" "${SINGBOX_PORT_TROJAN_TLS:-}")
        PSK_TROJAN_TLS=$(rand_pass); LISTEN_TROJAN_TLS=$(ask_listen_addr)
        info "Trojan TLS 端口: $PORT_TROJAN_TLS，密码已自动生成"
    fi
    if $ENABLE_TROJAN_REALITY; then
        info "=== 配置 Trojan Reality ==="
        PORT_TROJAN_REALITY=$(ask_port "TROJAN_REALITY" "${SINGBOX_PORT_TROJAN_REALITY:-}")
        PSK_TROJAN_REALITY=$(rand_pass); LISTEN_TROJAN_REALITY=$(ask_listen_addr)
        info "Trojan Reality 端口: $PORT_TROJAN_REALITY，密码已自动生成"
    fi
    if $ENABLE_VMESS_WS; then
        info "=== 配置 VMess WS+TLS ==="
        PORT_VMESS_WS=$(ask_port "VMESS_WS" "${SINGBOX_PORT_VMESS_WS:-}")
        UUID_VMESS_WS=$(rand_uuid); LISTEN_VMESS_WS=$(ask_listen_addr)
        info "VMess WS 端口: $PORT_VMESS_WS，UUID 已自动生成，路径: $VMESS_WS_PATH"
    fi
    if $ENABLE_VMESS_REALITY; then
        info "=== 配置 VMess Reality ==="
        PORT_VMESS_REALITY=$(ask_port "VMESS_REALITY" "${SINGBOX_PORT_VMESS_REALITY:-}")
        UUID_VMESS_REALITY=$(rand_uuid); LISTEN_VMESS_REALITY=$(ask_listen_addr)
        info "VMess Reality 端口: $PORT_VMESS_REALITY，UUID 已自动生成"
    fi
    if $ENABLE_NAIVE; then
        info "=== 配置 NaiveProxy ==="
        PORT_NAIVE=$(ask_port "NAIVE" "${SINGBOX_PORT_NAIVE:-}" 443)
        NAIVE_USER="naive$(openssl rand -hex 3)"; NAIVE_PSK=$(rand_pass); LISTEN_NAIVE=$(ask_listen_addr)
        info "NaiveProxy 端口: $PORT_NAIVE，域名: $NAIVE_DOMAIN，账号已自动生成"
    fi
    if $ENABLE_SHADOWTLS; then
        info "=== 配置 ShadowTLS v3 ==="
        PORT_SHADOWTLS=$(ask_port "SHADOWTLS" "${SINGBOX_PORT_SHADOWTLS:-}")
        PSK_SHADOWTLS=$(rand_pass); LISTEN_SHADOWTLS=$(ask_listen_addr)
        info "ShadowTLS 端口: $PORT_SHADOWTLS，密码已自动生成，后端 SS 端口: ${PORT_SS:-}"
    fi
    if $ENABLE_SOCKS; then
        info "=== 配置 SOCKS5 ==="
        PORT_SOCKS=$(ask_port "SOCKS" "${SINGBOX_PORT_SOCKS:-}")
        SOCKS_USER="socks$(openssl rand -hex 3)"; SOCKS_PSK=$(rand_pass); LISTEN_SOCKS=$(ask_listen_addr)
        info "SOCKS5 端口: $PORT_SOCKS，账号已自动生成"
    fi
    if $ENABLE_HTTP; then
        info "=== 配置 HTTP 代理 ==="
        PORT_HTTP=$(ask_port "HTTP" "${SINGBOX_PORT_HTTP:-}")
        HTTP_USER="http$(openssl rand -hex 3)"; HTTP_PSK=$(rand_pass); LISTEN_HTTP=$(ask_listen_addr)
        info "HTTP 代理端口: $PORT_HTTP，账号已自动生成"
    fi
    if $ENABLE_WIREGUARD; then
        info "=== 配置 WireGuard ==="
        PORT_WIREGUARD=$(ask_port "WIREGUARD" "${SINGBOX_PORT_WIREGUARD:-}" 51820)
        info "WireGuard 端口: $PORT_WIREGUARD，密钥对将在安装 sing-box 后生成"
    fi
    info "配置完成，继续安装..."
}

get_config

# -----------------------
# 安装 sing-box
install_singbox() {
    info "开始安装 sing-box..."

    if command -v sing-box >/dev/null 2>&1; then
        CURRENT_VERSION=$(sing-box version 2>/dev/null | head -1 || echo "unknown")
        warn "检测到已安装 sing-box: $CURRENT_VERSION"
        REINSTALL=y
        if [[ "$SINGBOX_VERSION" != latest && "$(binary_version "$(command -v sing-box)")" == "$SINGBOX_VERSION" ]]; then
            prompt -p "是否重新安装?(y/N): " REINSTALL
            if [[ ! "$REINSTALL" =~ ^[Yy]$ ]]; then
                info "跳过 sing-box 安装"
                return 0
            fi
        fi
    fi
    install_singbox_any
}

install_singbox

# -----------------------
# 生成 Reality 密钥对（必须在 sing-box 安装之后）
generate_reality_keys() {
    if ! $ENABLE_REALITY && ! $ENABLE_ANYTLS && ! $ENABLE_TROJAN_REALITY && ! $ENABLE_VMESS_REALITY; then
        info "跳过 Reality 密钥生成（未选择 Reality 协议）"
        return 0
    fi

    info "生成 Reality 密钥对..."

    if ! command -v sing-box >/dev/null 2>&1; then
        err "sing-box 未安装，无法生成 Reality 密钥"
        exit 1
    fi

    REALITY_KEYS=$(sing-box generate reality-keypair) || {
        err "生成 Reality 密钥失败"
        exit 1
    }

    REALITY_PK=$(echo "$REALITY_KEYS" | grep "PrivateKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_PUB=$(echo "$REALITY_KEYS" | grep "PublicKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_SID=$(sing-box generate rand 8 --hex) || {
        err "生成 Reality ShortID 失败"
        exit 1
    }

    if [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "Reality 密钥生成结果为空"
        exit 1
    fi

    mkdir -p "$STATE"
    echo -n "$REALITY_PUB" > "$STATE/.reality_pub"
    echo -n "$REALITY_SID" > "$STATE/.reality_sid"

    info "Reality 密钥已生成"
}

generate_reality_keys

generate_cert() {
    if ! $ENABLE_HY2 && ! $ENABLE_TUIC && ! $ENABLE_VLESS_TLS && ! $ENABLE_ANYTLS_TLS && ! $ENABLE_TROJAN_TLS && ! $ENABLE_VMESS_WS; then
        info "跳过证书生成(未选择 HY2、TUIC 或 TLS 变体)"
        return 0
    fi
    ensure_cert
}
generate_cert
# include: protocols
# 调用配置生成
create_config

apply_change install
setup_bbr
setup_logrotate
# include: address
# 如果用户提供了 CUSTOM_IP，则优先使用；否则自动检测出口 IP
if [ -n "${CUSTOM_IP:-}" ]; then
    PUB_IP="$CUSTOM_IP"
    info "使用用户提供的连接IP或ddns域名 : $PUB_IP"
else
    PUB_IP=$(get_public_ip || echo "YOUR_SERVER_IP")
    if [ "$PUB_IP" = "YOUR_SERVER_IP" ]; then
        warn "无法获取公网 IP,请手动替换"
    else
        info "检测到公网 IP: $PUB_IP"
    fi
fi

# -----------------------
# IPv6 公网地址探测（仅提示，不改变节点链接；有 IPv6 时客户端可用它直连）
PUB_IP6=$(curl -6 -s --max-time 5 https://api6.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
if [[ "$PUB_IP6" == *:* ]]; then
    info "检测到公网 IPv6: $PUB_IP6（链接里使用时需写成 [$PUB_IP6]）"
fi

# 防火墙/安全组提醒
warn "请确认云厂商安全组与系统防火墙已放行所选协议端口（TCP/UDP 按协议区分），否则节点连不上"

# include: links
# WireGuard 客户端配置（公网 IP 确定后写）
write_wg_client_conf() {
    $ENABLE_WIREGUARD || return 0
    local endpoint="$PUB_IP"
    [[ "$endpoint" != *:* ]] || endpoint="[$endpoint]"
    cat > /etc/sing-box/wireguard-client.conf <<WGCONF
[Interface]
PrivateKey = $WG_PEER_PK
Address = 10.66.66.2/32
DNS = 1.1.1.1

[Peer]
PublicKey = $WG_SERVER_PUB
Endpoint = ${endpoint}:${PORT_WIREGUARD}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
WGCONF
    chmod 600 /etc/sing-box/wireguard-client.conf
    info "WireGuard 客户端配置已写: /etc/sing-box/wireguard-client.conf"
}

# 终端二维码（qrencode 存在时）
show_qr_codes() {
    if ! command -v qrencode >/dev/null 2>&1; then
        info "提示: 安装 qrencode 后可在此显示链接二维码（apt/apk/yum install qrencode）"
        return 0
    fi
    local line
    { render_links | grep -E '^(ss|hy2|tuic|vless|anytls|trojan|vmess|naive\+https|shadowtls|socks5|http)://' || true; } | while IFS= read -r line; do
        echo "二维码: $line"
        qrencode -t ANSIUTF8 "$line" || true
    done
}

write_wg_client_conf
render_links > "$LIVE/uris.txt"
chmod 600 "$LIVE/uris.txt"
if [[ "$SHOW_SECRETS" == 1 ]]; then
    cat "$LIVE/uris.txt"
    show_qr_codes
fi
info "服务文件 $SERVICE_PATH"
info "节点链接已保存到 $LIVE/uris.txt，使用 candies-sb 查看"
echo ""
info "🔧 管理命令（init: $INIT_SYS）:"
case "$INIT_SYS" in
    systemd)
        echo "   启动/停止/重启/状态: systemctl start|stop|restart|status sing-box"
        echo "   日志: journalctl -u sing-box -f" ;;
    openrc)
        echo "   启动/停止/重启/状态: rc-service sing-box start|stop|restart|status"
        echo "   日志: tail -f /var/log/sing-box.log" ;;
    procd)
        echo "   启动/停止/重启: /etc/init.d/sing-box start|stop|restart"
        echo "   日志: logread | grep sing-box" ;;
    runit)
        echo "   启动/停止/重启/状态: sv up|down|restart|status sing-box"
        echo "   日志: tail -f /var/log/sing-box/current" ;;
    *)
        echo "   启动/停止/重启/状态: /etc/init.d/sing-box start|stop|restart|status"
        echo "   日志: tail -f /var/log/sing-box.log" ;;
esac
echo ""
echo "=========================================="

# -----------------------
install_panel
info "Sing-box 部署完成"
