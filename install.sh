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
info() { printf '[Candies-INFO] %s\n' "$*" >&2; }
warn() { printf '[Candies-WARN] %s\n' "$*" >&2; }
err()  { printf '[Candies-ERR] %s\n' "$*" >&2; }
NONINTERACTIVE="${NONINTERACTIVE:-0}"
ALLOW_INSECURE="${ALLOW_INSECURE:-0}"
TLS_SNI="${TLS_SNI:-www.bing.com}"
SHOW_SECRETS="${SHOW_SECRETS:-0}"
if [[ -x /usr/local/bin/sing-box ]]; then export PATH="/usr/local/bin:$PATH"; fi
# 凭据文件权限收紧（目录 700、文件 600），已有安装也一并修正
secure_perms() {
    mkdir -p /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box/.removed 2>/dev/null || true
    chmod 600 /etc/sing-box/config.json /etc/sing-box/config.json.bak \
        /etc/sing-box/.config_cache /etc/sing-box/.protocols \
        /etc/sing-box/.reality_pub /etc/sing-box/.reality_sid \
        /etc/sing-box/uris.txt /etc/sing-box/wireguard-client.conf \
        /etc/sing-box/.removed/*.json \
        /etc/sing-box/certs/privkey.pem /etc/sing-box/certs/fullchain.pem 2>/dev/null || true
}

# sing-box 版本锁定（可用 SINGBOX_VERSION=x.y.z 覆盖，=latest 不锁定）
SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.10}"

# 防并发：同一时间只允许一个安装器/面板实例改配置
acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        exec 9>/run/candies-sb.lock
        if ! flock -n 9; then
            err "已有另一个安装器/面板实例在运行，请等它结束"
            exit 1
        fi
    fi
}
# 多代备份：.bak 供回滚 + 时间戳份保留最近 5 份
backup_config() {
    [ -f /etc/sing-box/config.json ] || return 0
    cp -a /etc/sing-box/config.json /etc/sing-box/config.json.bak
    cp -a /etc/sing-box/config.json "/etc/sing-box/config.json.bak.$(date +%Y%m%d%H%M%S).$BASHPID"
    { ls -t /etc/sing-box/config.json.bak.20* 2>/dev/null || true; } | tail -n +6 | while builtin read -r f; do rm -f "$f"; done || true
}
# 工具函数
# 生成随机端口
rand_port() {
    local port
    port=$(shuf -i 10000-60000 -n 1 2>/dev/null) || port=$((((RANDOM << 15) | RANDOM) % 50001 + 10000))
    echo "$port"
}

# 生成随机密码
rand_pass() {
    local bytes="${1:-16}" pass
    pass=$(openssl rand -base64 "$bytes" 2>/dev/null | tr -d '\n\r') || pass=$(head -c "$bytes" /dev/urandom | base64 2>/dev/null | tr -d '\n\r')
    [[ -n "$pass" ]] || return 1
    printf '%s\n' "$pass"
}

# SS 2022 版密钥长度必须与加密方式匹配：aes-128=16字节，aes-256/chacha=32字节
ss_psk_for_method() {
    case "$1" in
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) rand_pass 32 ;;
        *) rand_pass 16 ;;
    esac
}


# Linux 全发行版识别（安装器/面板/线路机共用同一套逻辑）
detect_os() {
    local osr="${OS_RELEASE_FILE:-/etc/os-release}" k v
    OS_ID=""; OS_ID_LIKE=""; OS_VERSION=""; OS_PRETTY=""; OS_NAME=""
    if [ -f "$osr" ]; then
        while IFS='=' read -r k v; do
            v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
            case "$k" in
                ID) OS_ID="$v" ;;
                ID_LIKE) OS_ID_LIKE="$v" ;;
                VERSION_ID) OS_VERSION="$v" ;;
                PRETTY_NAME) OS_PRETTY="$v" ;;
                NAME) OS_NAME="$v" ;;
            esac
        done < "$osr"
    fi
    OS_ID=$(echo "$OS_ID" | tr 'A-Z' 'a-z')
    OS_ID_LIKE=$(echo "$OS_ID_LIKE" | tr 'A-Z' 'a-z')
    [ -n "$OS_NAME" ] || OS_NAME="${OS_PRETTY:-$OS_ID}"
    [ -n "$OS_NAME" ] || OS_NAME="Unknown Linux"

    # 归族 + 包管理器：先认 ID，再按 ID_LIKE，最后按命令存在性兜底
    OS="unknown"; PKG_MGR="unknown"
    case "$OS_ID" in
        ubuntu|debian|linuxmint|armbian|raspbian|kali|deepin|pop|elementary|mx|antix|devuan)
            OS="debian"; PKG_MGR="apt" ;;
        centos|rhel|rocky|almalinux|fedora|openeuler|ol|amzn|eurolinux|cloudlinux)
            OS="redhat"; PKG_MGR="dnf" ;;
        arch|manjaro|endeavouros|garuda|artix|archarm|arcolinux|cachyos)
            OS="arch"; PKG_MGR="pacman" ;;
        alpine|postmarketos) OS="alpine"; PKG_MGR="apk" ;;
        opensuse-leap|opensuse-tumbleweed|opensuse|sles|sled|suse) OS="suse"; PKG_MGR="zypper" ;;
        openwrt|immortalwrt) OS="openwrt"; PKG_MGR="opkg" ;;
        nixos) OS="nixos"; PKG_MGR="nix" ;;
        void) OS="void"; PKG_MGR="xbps" ;;
        gentoo|funtoo|calculate) OS="gentoo"; PKG_MGR="emerge" ;;
        slackware) OS="slackware"; PKG_MGR="unknown" ;;
    esac
    if [ "$PKG_MGR" = "unknown" ] && [ -n "$OS_ID_LIKE" ]; then
        case " $OS_ID_LIKE " in
            *" debian "*|*" ubuntu "*) OS="debian"; PKG_MGR="apt" ;;
            *" rhel "*|*" fedora "*|*" centos "*) OS="redhat"; PKG_MGR="dnf" ;;
            *" arch "*) OS="arch"; PKG_MGR="pacman" ;;
            *" suse "*) OS="suse"; PKG_MGR="zypper" ;;
            *" alpine "*) OS="alpine"; PKG_MGR="apk" ;;
            *" openwrt "*) OS="openwrt"; PKG_MGR="opkg" ;;
            *" gentoo "*) OS="gentoo"; PKG_MGR="emerge" ;;
            *" slackware "*) OS="slackware" ;;
        esac
    fi
    if [ "$PKG_MGR" = "unknown" ] && [ "$OS" = "unknown" ]; then
        if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"; [ "$OS" = "unknown" ] && OS="debian"
        elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v pacman >/dev/null 2>&1; then PKG_MGR="pacman"; [ "$OS" = "unknown" ] && OS="arch"
        elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"; [ "$OS" = "unknown" ] && OS="alpine"
        elif command -v zypper >/dev/null 2>&1; then PKG_MGR="zypper"; [ "$OS" = "unknown" ] && OS="suse"
        elif command -v opkg >/dev/null 2>&1; then PKG_MGR="opkg"; [ "$OS" = "unknown" ] && OS="openwrt"
        elif command -v xbps-install >/dev/null 2>&1; then PKG_MGR="xbps"; [ "$OS" = "unknown" ] && OS="void"
        elif command -v emerge >/dev/null 2>&1; then PKG_MGR="emerge"; [ "$OS" = "unknown" ] && OS="gentoo"
        elif command -v nix-env >/dev/null 2>&1; then PKG_MGR="nix"; [ "$OS" = "unknown" ] && OS="nixos"
        fi
    fi
    # 老红帽系只有 yum 没有 dnf
    if [ "$PKG_MGR" = "dnf" ] && ! command -v dnf >/dev/null 2>&1 && command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    fi

    # 架构 → sing-box 发布包架构
    ARCH=$(uname -m 2>/dev/null || echo unknown)
    case "$ARCH" in
        x86_64|amd64) SB_ARCH="amd64" ;;
        aarch64|arm64) SB_ARCH="arm64" ;;
        armv7l|armv7|armhf) SB_ARCH="armv7" ;;
        armv6l|armv6) SB_ARCH="armv6" ;;
        i386|i686|x86) SB_ARCH="386" ;;
        riscv64) SB_ARCH="riscv64" ;;
        loongarch64|loong64) SB_ARCH="loong64" ;;
        mips64) SB_ARCH="mips64" ;;
        mips) SB_ARCH="mips" ;;
        s390x) SB_ARCH="s390x" ;;
        ppc64le) SB_ARCH="ppc64le" ;;
        *) SB_ARCH="$ARCH" ;;
    esac

    # libc：musl 系统选 -musl 包
    LIBC="glibc"
    if [ "$OS" = "alpine" ] || [ "$OS" = "openwrt" ] || ldd --version 2>&1 | grep -qi musl || ls /lib/ld-musl-* >/dev/null 2>&1; then
        LIBC="musl"
    fi

    # init 系统：发行版强提示优先，其次看 PID 1 与标志文件
    if [ -n "${INIT_SYS_OVERRIDE:-}" ]; then
        INIT_SYS="$INIT_SYS_OVERRIDE"
    elif [ "$OS" = "openwrt" ]; then
        INIT_SYS="procd"
    elif [ "$OS" = "void" ]; then
        INIT_SYS="runit"
    elif [ "$OS" = "alpine" ]; then
        INIT_SYS="openrc"
    else
        local pid1=""
        pid1=$(cat /proc/1/comm 2>/dev/null || true)
        if [ -d /run/systemd/system ] || [ "$pid1" = "systemd" ]; then
            INIT_SYS="systemd"
        elif [ "$pid1" = "openrc-init" ] || { command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ]; }; then
            INIT_SYS="openrc"
        elif [ "$OS" = "alpine" ] || [ "$OS" = "gentoo" ]; then
            INIT_SYS="openrc"
        elif [ -d /etc/sv ] && command -v sv >/dev/null 2>&1; then
            INIT_SYS="runit"
        elif [ -d /etc/init.d ]; then
            INIT_SYS="sysv"
        else
            INIT_SYS="unknown"
        fi
    fi
    export OS OS_ID OS_ID_LIKE OS_NAME OS_VERSION OS_PRETTY PKG_MGR INIT_SYS ARCH SB_ARCH LIBC
}

# 一行系统摘要：系统名+版本+架构+包管理器+init
os_summary() {
    echo "${OS_PRETTY:-$OS_NAME} | 内核架构 $ARCH | 包管理器 $PKG_MGR | init $INIT_SYS | libc $LIBC"
}

# 按包管理器安装依赖 curl ca-certificates openssl jq bash（及 ss 工具）
install_deps_by_pkg() {
    case "$PKG_MGR" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y && apt-get install -y curl ca-certificates openssl jq iproute2 ;;
        dnf) dnf install -y curl ca-certificates openssl jq iproute ;;
        yum) yum install -y curl ca-certificates openssl jq iproute ;;
        pacman) pacman -Sy --noconfirm --needed curl ca-certificates openssl jq iproute2 ;;
        apk) apk update && apk add --no-cache bash curl ca-certificates openssl openrc jq iproute2 ;;
        zypper) zypper --non-interactive refresh && zypper --non-interactive install curl ca-certificates openssl jq iproute2 ;;
        opkg)
            opkg update && opkg install curl ca-certificates openssl-util jq bash ip-full ;;
        xbps) xbps-install -Sy curl ca-certificates openssl jq iproute2 ;;
        emerge) emerge --ask=n net-misc/curl app-misc/ca-certificates dev-libs/openssl app-misc/jq sys-apps/iproute2 ;;
        nix)
            warn "NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box"
            warn "脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）"
            return 0 ;;
        *)
            warn "未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash"
            return 0 ;;
    esac
}

# 服务控制分发（systemd/OpenRC/procd/runit/SysV）
svc_ctl() {
    local action="$1"
    case "$INIT_SYS" in
        systemd)
            if [ "$action" = "status" ]; then systemctl status sing-box --no-pager; else systemctl "$action" sing-box; fi ;;
        openrc) rc-service sing-box "$action" ;;
        procd)
            case "$action" in
                start|stop|restart|reload) /etc/init.d/sing-box "$action" ;;
                status) /etc/init.d/sing-box status 2>/dev/null || ubus call service list '{"name":"sing-box"}' 2>/dev/null | jq -e 'any(.[]["instances"][]?; .running==true)' ;;
                enable) /etc/init.d/sing-box enable ;;
                disable) /etc/init.d/sing-box disable ;;
            esac ;;
        runit)
            case "$action" in
                start) sv up sing-box ;;
                stop) sv down sing-box ;;
                restart) sv restart sing-box ;;
                status) sv status sing-box | grep "^run:" ;;
                enable) ln -sf /etc/sv/sing-box /var/service/sing-box 2>/dev/null || ln -sf /etc/sv/sing-box /etc/runit/runsvdir/default/sing-box ;;
                disable) rm -f /var/service/sing-box /etc/runit/runsvdir/default/sing-box ;;
            esac ;;
        sysv|*)
            if [ -x /etc/init.d/sing-box ]; then /etc/init.d/sing-box "$action"
            elif command -v service >/dev/null 2>&1; then service sing-box "$action"
            else err "未知 init 系统，无法 $action sing-box"; return 1; fi ;;
    esac
}

# 按 init 写服务文件并启用+重启；$1=sing-box 二进制路径
setup_service_by_init() {
    local bin="${1:-$(command -v sing-box || echo /usr/local/bin/sing-box)}"
    case "$INIT_SYS" in
        systemd)
            cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Proxy Server
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=$bin run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/etc/sing-box /var/log
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
LockPersonality=true
RestrictRealtime=true

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable sing-box >/dev/null 2>&1 || true
            systemctl restart sing-box ;;
        openrc)
            cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="Sing-box Proxy Server"
command="$bin"
command_args="run -c /etc/sing-box/config.json"
pidfile="/run/\${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() {
    need net
    after firewall
}
start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
EOF
            chmod +x /etc/init.d/sing-box
            rc-update add sing-box default >/dev/null 2>&1 || true
            rc-service sing-box restart ;;
        procd)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh /etc/rc.common
START=99
STOP=10
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command $bin run -c /etc/sing-box/config.json
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param limits nofile="1048576"
    procd_close_instance
}
service_triggers() {
    procd_add_reload_trigger "sing-box"
}
EOF
            chmod +x /etc/init.d/sing-box
            /etc/init.d/sing-box enable
            /etc/init.d/sing-box restart ;;
        runit)
            mkdir -p /etc/sv/sing-box/log
            cat > /etc/sv/sing-box/run <<EOF
#!/bin/sh
exec 2>&1
exec $bin run -c /etc/sing-box/config.json
EOF
            cat > /etc/sv/sing-box/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/sing-box
EOF
            chmod +x /etc/sv/sing-box/run /etc/sv/sing-box/log/run
            mkdir -p /var/log/sing-box
            svc_ctl enable
            sleep 2
            sv restart sing-box 2>/dev/null || sv up sing-box ;;
        sysv|*)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          sing-box
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Sing-box Proxy Server
### END INIT INFO
BIN="$bin"
CONF="/etc/sing-box/config.json"
PIDFILE="/var/run/sing-box.pid"
case "\$1" in
    start)
        echo "Starting sing-box..."
        nohup "\$BIN" run -c "\$CONF" >>/var/log/sing-box.log 2>>/var/log/sing-box.err 9>&- &
        echo \$! > "\$PIDFILE" ;;
    stop)
        [ -f "\$PIDFILE" ] && kill "\$(cat \$PIDFILE)" 2>/dev/null; rm -f "\$PIDFILE" ;;
    restart) "\$0" stop; sleep 1; "\$0" start ;;
    status)
        if [ -f "\$PIDFILE" ] && kill -0 "\$(cat \$PIDFILE)" 2>/dev/null; then echo "sing-box running"; else echo "sing-box not running"; exit 3; fi ;;
    *) echo "Usage: \$0 {start|stop|restart|status}"; exit 1 ;;
esac
EOF
            chmod +x /etc/init.d/sing-box
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d sing-box defaults >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --add sing-box 2>/dev/null || true; fi
            /etc/init.d/sing-box restart ;;
    esac
}

# 按 init+包管理器卸载清理（不删配置目录，由调用方处理）
uninstall_service_and_pkg() {
    svc_ctl stop 2>/dev/null || true
    case "$INIT_SYS" in
        systemd)
            systemctl disable sing-box >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload >/dev/null 2>&1 || true ;;
        openrc)
            rc-update del sing-box default 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        procd)
            /etc/init.d/sing-box disable 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        runit)
            svc_ctl disable 2>/dev/null || true
            rm -rf /etc/sv/sing-box ;;
        sysv|*)
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d -f sing-box remove >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --del sing-box 2>/dev/null || true; fi
            rm -f /etc/init.d/sing-box ;;
    esac
}
# Only prompt reads use defaults. File parsing always calls Bash's own read.
prompt() {
    if [[ "$NONINTERACTIVE" == 1 ]]; then
        printf -v "${!#}" '%s' ""
    else
        builtin read -r "$@"
    fi
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }

valid_port_range() {
    local first=${1%-*} last=${1#*-}
    valid_port "$first" && valid_port "$last" && (( first <= last )) && [[ "$1" == "$first-$last" ]]
}

port_available() {
    local p=$1 sockets
    valid_port "$p" || return 1
    if [[ -s "$TX/ports" ]] && grep -Fxq "$p" "$TX/ports"; then return 1; fi
    if [[ -s "$CONFIG_PATH" ]]; then
        jq -e --argjson p "$p" 'all((.inbounds[]?,.endpoints[]?); .listen_port != $p)' \
            "$CONFIG_PATH" >/dev/null || return 1
    fi
    sockets=$(ss -H -tuln) || return 1
    awk -v p="$p" '$5 ~ (":" p "$") {used=1} END {exit used}' <<< "$sockets"
}

ask_port() {
    local name="$1" value="${2:-}" default="${3:-}" attempt
    while :; do
        if [[ -z "$value" ]]; then
            prompt -p "请输入 $name 端口（默认 ${default:-随机}）: " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "找不到可用端口，请检查 ss"; return 1; }
        elif ! port_available "$value"; then
            warn "端口 $value 无效或已被占用"
            [[ "$NONINTERACTIVE" != 1 && -z "${2:-}" ]] || return 1
            value=""
            continue
        fi
        printf '%s\n' "$value" >> "$TX/ports" || return 1
        printf '%s\n' "$value"
        return 0
    done
}

valid_ip() {
    local addr=$1 part count=0 compressed=0
    local -a parts
    [[ -n "$addr" && "$addr" != *[!a-fA-F0-9.:]* ]] || return 1
    if [[ "$addr" != *:* ]]; then
        [[ "$addr" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
        IFS=. builtin read -ra parts <<< "$addr"
        for part in "${parts[@]}"; do
            [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$part <= 255 )) || return 1
        done
        return 0
    fi
    if [[ "$addr" == *.* ]]; then
        valid_ip "${addr##*:}" || return 1
        addr="${addr%:*}:0:0"
    fi
    [[ "$addr" != *:::* && "$addr" != *::*::* && "$addr" != :[!:]* && "$addr" != *[!:]: ]] || return 1
    [[ "$addr" != *::* ]] || compressed=1
    IFS=: builtin read -ra parts <<< "$addr"
    for part in "${parts[@]}"; do
        [[ -n "$part" ]] || continue
        [[ "$part" =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1
        count=$((count+1))
    done
    (( (compressed && count < 8) || (!compressed && count == 8) ))
}

valid_domain() {
    local label
    local -a labels
    [[ ${#1} -le 253 && "$1" =~ ^[a-zA-Z0-9.-]+$ && "$1" != *..* && "$1" != .* && "$1" != *. && ! "$1" =~ ^[0-9.]+$ ]] || return 1
    IFS=. builtin read -ra labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" != -* && "$label" != *- ]] || return 1
    done
}

ask_listen_addr() {
    local input
    while :; do
        prompt -p "监听地址（默认 ::）: " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "请输入有效的 IPv4 或 IPv6 地址"
    done
}

url_encode() { jq -nr --arg text "$1" '$text | @uri'; }

rand_uuid() {
    local u
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        u=$(openssl rand -hex 16) || return 1
        [[ "$u" =~ ^[a-f0-9]{32}$ ]] || return 1
        printf '%s-%s-4%s-%x%s-%s\n' "${u:0:8}" "${u:8:4}" "${u:13:3}" \
            "$(( (16#${u:16:1} & 3) | 8 ))" "${u:17:3}" "${u:20}"
    fi
}

verify_cert() {
    local crt="$1" key="$2" domain="$3" pub priv
    [[ -f "$crt" && -f "$key" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null || return 1
    openssl x509 -in "$crt" -noout -checkhost "$domain" | grep -q 'does match' || return 1
    pub=$(openssl x509 -in "$crt" -noout -pubkey) || return 1
    priv=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
    [[ -n "$pub" && "$pub" == "$priv" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "证书将在 30 天内过期"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "无效的 TLS_SNI"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "提供的证书与私钥或域名不匹配"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "证书无效、过期或私钥不匹配，请更换证书"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "兼容模式将关闭部分链接的证书验证，请仅在可信环境使用"
    else
        info "默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names)

use_state() {
    STATE="$1"
    CONFIG_PATH="$STATE/config.json"
    CACHE_FILE="$STATE/.config_cache"
    PROTOCOL_FILE="$STATE/.protocols"
    REMOVED_DIR="$STATE/.removed"
}

use_state "$LIVE"

service_path() {
    case "$INIT_SYS" in
        systemd) echo /etc/systemd/system/sing-box.service ;;
        runit) echo /etc/sv/sing-box/run ;;
        *) echo /etc/init.d/sing-box ;;
    esac
}

copy_state() {
    local src=$1 dst=$2 name
    mkdir -p "$dst" || return 1
    chmod 700 "$dst" || return 1
    for name in "${MANAGED[@]}"; do
        [[ -e "$src/$name" ]] || continue
        cp -a "$src/$name" "$dst/" || return 1
    done
    # Never follow links from an imported snapshot while editing as root.
    [[ -z "$(find "$dst" ! -type f ! -type d -print -quit)" ]] ||
        { err "配置中含链接或特殊文件，已停止"; return 1; }
}

# Keep each file replacement on the same filesystem. Publish config.json last.
publish_state() {
    local src=$1 name
    for name in "${MANAGED[@]:1}" config.json; do
        if [[ -d "$LIVE/$name" ]]; then
            mv "$LIVE/$name" "$src/.previous-$name" || return 1
        fi
        if [[ -e "$src/$name" ]]; then
            mv -f "$src/$name" "$LIVE/$name" || return 1
        elif [[ -f "$LIVE/$name" ]]; then
            rm -f "$LIVE/$name" || return 1
        fi
    done
}

begin_change() {
    [[ -z "$TX" ]] || { err "已有配置变更"; return 1; }
    mkdir -p "$LIVE"
    chmod 700 "$LIVE"
    TX=$(mktemp -d "$LIVE/.change.XXXXXXXX")
    APPLYING=0
    RESTARTED=0
    REPLACING=0
    UNIT_CHANGED=0
    WAS_RUNNING=0
    SERVICE_PATH=$(service_path)
    trap 'finish_change "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if svc_ctl status >/dev/null 2>&1; then WAS_RUNNING=1; fi
    copy_state "$LIVE" "$TX/old"
    if [[ ! -e "$TX/old/.node_names" && -f /root/node_names.txt ]]; then
        cp /root/node_names.txt "$TX/old/.node_names"
    fi
    copy_state "$TX/old" "$TX/new"
    use_state "$TX/new"
}

restore_file() {
    local old=$1 path=$2 tmp
    if [[ -e "$old" ]]; then
        tmp=$(mktemp "$path.restore.XXXXXXXX") || return 1
        cp -p "$old" "$tmp" && mv -f "$tmp" "$path"
    else
        rm -f "$path"
    fi
}

finish_change() {
    local rc=$1 failed=0
    trap - EXIT INT TERM HUP
    set +e
    use_state "$LIVE"
    if (( RESTARTED )); then svc_ctl stop >/dev/null 2>&1; fi
    if (( APPLYING )); then publish_state "$TX/old" || failed=1; fi
    if (( REPLACING )); then restore_file "$TX/binary" "$BIN" || failed=1; fi
    if (( UNIT_CHANGED )); then
        restore_file "$TX/unit" "$SERVICE_PATH" || failed=1
        if [[ "$INIT_SYS" == systemd ]]; then
            systemctl daemon-reload || failed=1
            if [[ ! -f "$TX/unit" ]]; then systemctl disable sing-box >/dev/null 2>&1; fi
        fi
    fi
    if (( RESTARTED && WAS_RUNNING )); then
        svc_ctl restart && wait_healthy || failed=1
    fi
    if (( failed )); then
        err "恢复未完成，请检查服务和 $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "变更已撤销，已恢复原状态"; fi
    rm -rf -- "$TX"
    exit "$rc"
}

end_change() {
    trap - EXIT INT TERM HUP
    use_state "$LIVE"
    rm -rf -- "$TX"
    TX=""
}

validate_candidate() {
    local binary=$1
    jq -e 'type=="object" and ([.inbounds[]?,.endpoints[]?] |
        map(.listen_port | select(. != null)) | all(type=="number" and .==floor and .>=1 and .<=65535))' \
        "$CONFIG_PATH" >/dev/null || { err "无效的配置或端口"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "配置检查失败"; return 1; }
}

health_sample() {
    local sockets proto port pid="" process='"sing-box"'
    if [[ "$INIT_SYS" == systemd ]]; then
        systemctl is-active --quiet sing-box || return 1
        pid=$(systemctl show sing-box -p MainPID --value) || return 1
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        process="pid=$pid,"
    else
        svc_ctl status >/dev/null 2>&1 || return 1
    fi
    sockets=$(ss -H -tulnp 2>/dev/null) || return 1
    while read -r proto port; do
        [[ -n "$port" ]] || continue
        awk -v p="$port" -v net="$proto" -v proc="$process" '
          $1==net && $5 ~ (":" p "$") && index($0,proc) {seen=1}
          END {exit !seen}' <<< "$sockets" || return 1
    done <<< "$EXPECTED_PORTS"
}

wait_healthy() {
    local EXPECTED_PORTS i good=0
    EXPECTED_PORTS=$(jq -r '(.inbounds[]?, .endpoints[]?) | select(.listen_port) |
        .listen_port as $port |
        (if .network=="udp" or (.type|IN("hysteria2","tuic","wireguard","hysteria")) then "udp"
         elif .type=="shadowsocks" and (.network//"")=="" then "tcp","udp"
         else "tcp" end) + " " + ($port|tostring)' "$LIVE/config.json") || return 1
    for ((i=0; i<15; i++)); do
        if health_sample; then
            good=$((good+1))
            if (( good >= 2 )); then return 0; fi
        else
            good=0
        fi
        sleep 1
    done
    err "服务或监听端口检查失败，请检查 ss -tulnp 和服务日志"
    return 1
}

apply_change() {
    local mode=$1 binary
    binary=$(command -v sing-box)
    if [[ "$mode" != restore && -f "$STATE/certs/fullchain.pem" && "$TLS_SNI" != www.bing.com ]]; then
        valid_domain "$TLS_SNI"
        jq --arg sni "$TLS_SNI" --arg cert "$LIVE/certs/fullchain.pem" '
            (.inbounds[]?.tls | objects | select(.certificate_path==$cert and .server_name=="www.bing.com") | .server_name) = $sni' \
            "$CONFIG_PATH" > "$TX/tls.json"
        mv "$TX/tls.json" "$CONFIG_PATH"
    fi
    validate_candidate "$binary"
    if [[ -s "$LIVE/config.json" ]]; then backup_config; fi
    APPLYING=1
    publish_state "$STATE"
    use_state "$LIVE"
    secure_perms
    RESTARTED=1
    if [[ "$mode" == install ]]; then
        if [[ -e "$SERVICE_PATH" ]]; then cp -p "$SERVICE_PATH" "$TX/unit"; fi
        UNIT_CHANGED=1
        setup_service_by_init "$binary"
    else
        svc_ctl restart
    fi
    wait_healthy
    if (( REPLACING )); then sha256sum "$BIN" > "$LIVE/.managed-bin"; fi
    end_change
    info "配置已生效，服务及监听端口检查通过"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "缺少可信 SHA-256 摘要"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "下载文件 SHA-256 不匹配"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "版本格式无效"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "无法读取发布信息"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "找不到发布包或摘要 $archive"; return 1; }
    info "下载并验证 $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "版本不匹配"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "拒绝覆盖符号链接 $BIN"; return 1; fi
    if [[ -f "$BIN" ]]; then cp -p "$BIN" "$TX/binary"; fi
    temp=$(mktemp "$BIN.new.XXXXXXXX")
    if ! cp "$candidate" "$temp" || ! chmod 755 "$temp" || ! mv -f "$temp" "$BIN"; then
        rm -f "$temp"
        return 1
    fi
    REPLACING=1
    export PATH="/usr/local/bin:$PATH"
    hash -r
    [[ "$(command -v sing-box)" == "$BIN" && "$(binary_version "$BIN")" == "$version" ]] ||
        { err "安装路径或版本验证失败"; return 1; }
    info "已验证 $BIN $version"
}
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
        prompt -p "确认重装并作废现有链接？输入 yes 继续: " confirm
        if [ "$confirm" != "yes" ]; then
            info "已取消，未做任何修改"
            exit 0
        fi
    fi
}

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
#!/usr/bin/env bash
set -euo pipefail
umask 077

info() { printf '[Candies-INFO] %s\n' "$*" >&2; }
warn() { printf '[Candies-WARN] %s\n' "$*" >&2; }
err()  { printf '[Candies-ERR] %s\n' "$*" >&2; }
NONINTERACTIVE="${NONINTERACTIVE:-0}"
ALLOW_INSECURE="${ALLOW_INSECURE:-0}"
TLS_SNI="${TLS_SNI:-www.bing.com}"
SHOW_SECRETS="${SHOW_SECRETS:-0}"
if [[ -x /usr/local/bin/sing-box ]]; then export PATH="/usr/local/bin:$PATH"; fi
# 凭据文件权限收紧（目录 700、文件 600），已有安装也一并修正
secure_perms() {
    mkdir -p /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box/.removed 2>/dev/null || true
    chmod 600 /etc/sing-box/config.json /etc/sing-box/config.json.bak \
        /etc/sing-box/.config_cache /etc/sing-box/.protocols \
        /etc/sing-box/.reality_pub /etc/sing-box/.reality_sid \
        /etc/sing-box/uris.txt /etc/sing-box/wireguard-client.conf \
        /etc/sing-box/.removed/*.json \
        /etc/sing-box/certs/privkey.pem /etc/sing-box/certs/fullchain.pem 2>/dev/null || true
}

# sing-box 版本锁定（可用 SINGBOX_VERSION=x.y.z 覆盖，=latest 不锁定）
SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.10}"

# 防并发：同一时间只允许一个安装器/面板实例改配置
acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        exec 9>/run/candies-sb.lock
        if ! flock -n 9; then
            err "已有另一个安装器/面板实例在运行，请等它结束"
            exit 1
        fi
    fi
}
# 多代备份：.bak 供回滚 + 时间戳份保留最近 5 份
backup_config() {
    [ -f /etc/sing-box/config.json ] || return 0
    cp -a /etc/sing-box/config.json /etc/sing-box/config.json.bak
    cp -a /etc/sing-box/config.json "/etc/sing-box/config.json.bak.$(date +%Y%m%d%H%M%S).$BASHPID"
    { ls -t /etc/sing-box/config.json.bak.20* 2>/dev/null || true; } | tail -n +6 | while builtin read -r f; do rm -f "$f"; done || true
}
# 工具函数
# 生成随机端口
rand_port() {
    local port
    port=$(shuf -i 10000-60000 -n 1 2>/dev/null) || port=$((((RANDOM << 15) | RANDOM) % 50001 + 10000))
    echo "$port"
}

# 生成随机密码
rand_pass() {
    local bytes="${1:-16}" pass
    pass=$(openssl rand -base64 "$bytes" 2>/dev/null | tr -d '\n\r') || pass=$(head -c "$bytes" /dev/urandom | base64 2>/dev/null | tr -d '\n\r')
    [[ -n "$pass" ]] || return 1
    printf '%s\n' "$pass"
}

# SS 2022 版密钥长度必须与加密方式匹配：aes-128=16字节，aes-256/chacha=32字节
ss_psk_for_method() {
    case "$1" in
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) rand_pass 32 ;;
        *) rand_pass 16 ;;
    esac
}


# Linux 全发行版识别（安装器/面板/线路机共用同一套逻辑）
detect_os() {
    local osr="${OS_RELEASE_FILE:-/etc/os-release}" k v
    OS_ID=""; OS_ID_LIKE=""; OS_VERSION=""; OS_PRETTY=""; OS_NAME=""
    if [ -f "$osr" ]; then
        while IFS='=' read -r k v; do
            v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
            case "$k" in
                ID) OS_ID="$v" ;;
                ID_LIKE) OS_ID_LIKE="$v" ;;
                VERSION_ID) OS_VERSION="$v" ;;
                PRETTY_NAME) OS_PRETTY="$v" ;;
                NAME) OS_NAME="$v" ;;
            esac
        done < "$osr"
    fi
    OS_ID=$(echo "$OS_ID" | tr 'A-Z' 'a-z')
    OS_ID_LIKE=$(echo "$OS_ID_LIKE" | tr 'A-Z' 'a-z')
    [ -n "$OS_NAME" ] || OS_NAME="${OS_PRETTY:-$OS_ID}"
    [ -n "$OS_NAME" ] || OS_NAME="Unknown Linux"

    # 归族 + 包管理器：先认 ID，再按 ID_LIKE，最后按命令存在性兜底
    OS="unknown"; PKG_MGR="unknown"
    case "$OS_ID" in
        ubuntu|debian|linuxmint|armbian|raspbian|kali|deepin|pop|elementary|mx|antix|devuan)
            OS="debian"; PKG_MGR="apt" ;;
        centos|rhel|rocky|almalinux|fedora|openeuler|ol|amzn|eurolinux|cloudlinux)
            OS="redhat"; PKG_MGR="dnf" ;;
        arch|manjaro|endeavouros|garuda|artix|archarm|arcolinux|cachyos)
            OS="arch"; PKG_MGR="pacman" ;;
        alpine|postmarketos) OS="alpine"; PKG_MGR="apk" ;;
        opensuse-leap|opensuse-tumbleweed|opensuse|sles|sled|suse) OS="suse"; PKG_MGR="zypper" ;;
        openwrt|immortalwrt) OS="openwrt"; PKG_MGR="opkg" ;;
        nixos) OS="nixos"; PKG_MGR="nix" ;;
        void) OS="void"; PKG_MGR="xbps" ;;
        gentoo|funtoo|calculate) OS="gentoo"; PKG_MGR="emerge" ;;
        slackware) OS="slackware"; PKG_MGR="unknown" ;;
    esac
    if [ "$PKG_MGR" = "unknown" ] && [ -n "$OS_ID_LIKE" ]; then
        case " $OS_ID_LIKE " in
            *" debian "*|*" ubuntu "*) OS="debian"; PKG_MGR="apt" ;;
            *" rhel "*|*" fedora "*|*" centos "*) OS="redhat"; PKG_MGR="dnf" ;;
            *" arch "*) OS="arch"; PKG_MGR="pacman" ;;
            *" suse "*) OS="suse"; PKG_MGR="zypper" ;;
            *" alpine "*) OS="alpine"; PKG_MGR="apk" ;;
            *" openwrt "*) OS="openwrt"; PKG_MGR="opkg" ;;
            *" gentoo "*) OS="gentoo"; PKG_MGR="emerge" ;;
            *" slackware "*) OS="slackware" ;;
        esac
    fi
    if [ "$PKG_MGR" = "unknown" ] && [ "$OS" = "unknown" ]; then
        if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"; [ "$OS" = "unknown" ] && OS="debian"
        elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v pacman >/dev/null 2>&1; then PKG_MGR="pacman"; [ "$OS" = "unknown" ] && OS="arch"
        elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"; [ "$OS" = "unknown" ] && OS="alpine"
        elif command -v zypper >/dev/null 2>&1; then PKG_MGR="zypper"; [ "$OS" = "unknown" ] && OS="suse"
        elif command -v opkg >/dev/null 2>&1; then PKG_MGR="opkg"; [ "$OS" = "unknown" ] && OS="openwrt"
        elif command -v xbps-install >/dev/null 2>&1; then PKG_MGR="xbps"; [ "$OS" = "unknown" ] && OS="void"
        elif command -v emerge >/dev/null 2>&1; then PKG_MGR="emerge"; [ "$OS" = "unknown" ] && OS="gentoo"
        elif command -v nix-env >/dev/null 2>&1; then PKG_MGR="nix"; [ "$OS" = "unknown" ] && OS="nixos"
        fi
    fi
    # 老红帽系只有 yum 没有 dnf
    if [ "$PKG_MGR" = "dnf" ] && ! command -v dnf >/dev/null 2>&1 && command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    fi

    # 架构 → sing-box 发布包架构
    ARCH=$(uname -m 2>/dev/null || echo unknown)
    case "$ARCH" in
        x86_64|amd64) SB_ARCH="amd64" ;;
        aarch64|arm64) SB_ARCH="arm64" ;;
        armv7l|armv7|armhf) SB_ARCH="armv7" ;;
        armv6l|armv6) SB_ARCH="armv6" ;;
        i386|i686|x86) SB_ARCH="386" ;;
        riscv64) SB_ARCH="riscv64" ;;
        loongarch64|loong64) SB_ARCH="loong64" ;;
        mips64) SB_ARCH="mips64" ;;
        mips) SB_ARCH="mips" ;;
        s390x) SB_ARCH="s390x" ;;
        ppc64le) SB_ARCH="ppc64le" ;;
        *) SB_ARCH="$ARCH" ;;
    esac

    # libc：musl 系统选 -musl 包
    LIBC="glibc"
    if [ "$OS" = "alpine" ] || [ "$OS" = "openwrt" ] || ldd --version 2>&1 | grep -qi musl || ls /lib/ld-musl-* >/dev/null 2>&1; then
        LIBC="musl"
    fi

    # init 系统：发行版强提示优先，其次看 PID 1 与标志文件
    if [ -n "${INIT_SYS_OVERRIDE:-}" ]; then
        INIT_SYS="$INIT_SYS_OVERRIDE"
    elif [ "$OS" = "openwrt" ]; then
        INIT_SYS="procd"
    elif [ "$OS" = "void" ]; then
        INIT_SYS="runit"
    elif [ "$OS" = "alpine" ]; then
        INIT_SYS="openrc"
    else
        local pid1=""
        pid1=$(cat /proc/1/comm 2>/dev/null || true)
        if [ -d /run/systemd/system ] || [ "$pid1" = "systemd" ]; then
            INIT_SYS="systemd"
        elif [ "$pid1" = "openrc-init" ] || { command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ]; }; then
            INIT_SYS="openrc"
        elif [ "$OS" = "alpine" ] || [ "$OS" = "gentoo" ]; then
            INIT_SYS="openrc"
        elif [ -d /etc/sv ] && command -v sv >/dev/null 2>&1; then
            INIT_SYS="runit"
        elif [ -d /etc/init.d ]; then
            INIT_SYS="sysv"
        else
            INIT_SYS="unknown"
        fi
    fi
    export OS OS_ID OS_ID_LIKE OS_NAME OS_VERSION OS_PRETTY PKG_MGR INIT_SYS ARCH SB_ARCH LIBC
}

# 一行系统摘要：系统名+版本+架构+包管理器+init
os_summary() {
    echo "${OS_PRETTY:-$OS_NAME} | 内核架构 $ARCH | 包管理器 $PKG_MGR | init $INIT_SYS | libc $LIBC"
}

# 按包管理器安装依赖 curl ca-certificates openssl jq bash（及 ss 工具）
install_deps_by_pkg() {
    case "$PKG_MGR" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y && apt-get install -y curl ca-certificates openssl jq iproute2 ;;
        dnf) dnf install -y curl ca-certificates openssl jq iproute ;;
        yum) yum install -y curl ca-certificates openssl jq iproute ;;
        pacman) pacman -Sy --noconfirm --needed curl ca-certificates openssl jq iproute2 ;;
        apk) apk update && apk add --no-cache bash curl ca-certificates openssl openrc jq iproute2 ;;
        zypper) zypper --non-interactive refresh && zypper --non-interactive install curl ca-certificates openssl jq iproute2 ;;
        opkg)
            opkg update && opkg install curl ca-certificates openssl-util jq bash ip-full ;;
        xbps) xbps-install -Sy curl ca-certificates openssl jq iproute2 ;;
        emerge) emerge --ask=n net-misc/curl app-misc/ca-certificates dev-libs/openssl app-misc/jq sys-apps/iproute2 ;;
        nix)
            warn "NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box"
            warn "脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）"
            return 0 ;;
        *)
            warn "未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash"
            return 0 ;;
    esac
}

# 服务控制分发（systemd/OpenRC/procd/runit/SysV）
svc_ctl() {
    local action="$1"
    case "$INIT_SYS" in
        systemd)
            if [ "$action" = "status" ]; then systemctl status sing-box --no-pager; else systemctl "$action" sing-box; fi ;;
        openrc) rc-service sing-box "$action" ;;
        procd)
            case "$action" in
                start|stop|restart|reload) /etc/init.d/sing-box "$action" ;;
                status) /etc/init.d/sing-box status 2>/dev/null || ubus call service list '{"name":"sing-box"}' 2>/dev/null | jq -e 'any(.[]["instances"][]?; .running==true)' ;;
                enable) /etc/init.d/sing-box enable ;;
                disable) /etc/init.d/sing-box disable ;;
            esac ;;
        runit)
            case "$action" in
                start) sv up sing-box ;;
                stop) sv down sing-box ;;
                restart) sv restart sing-box ;;
                status) sv status sing-box | grep "^run:" ;;
                enable) ln -sf /etc/sv/sing-box /var/service/sing-box 2>/dev/null || ln -sf /etc/sv/sing-box /etc/runit/runsvdir/default/sing-box ;;
                disable) rm -f /var/service/sing-box /etc/runit/runsvdir/default/sing-box ;;
            esac ;;
        sysv|*)
            if [ -x /etc/init.d/sing-box ]; then /etc/init.d/sing-box "$action"
            elif command -v service >/dev/null 2>&1; then service sing-box "$action"
            else err "未知 init 系统，无法 $action sing-box"; return 1; fi ;;
    esac
}

# 按 init 写服务文件并启用+重启；$1=sing-box 二进制路径
setup_service_by_init() {
    local bin="${1:-$(command -v sing-box || echo /usr/local/bin/sing-box)}"
    case "$INIT_SYS" in
        systemd)
            cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Proxy Server
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=$bin run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/etc/sing-box /var/log
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
LockPersonality=true
RestrictRealtime=true

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable sing-box >/dev/null 2>&1 || true
            systemctl restart sing-box ;;
        openrc)
            cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="Sing-box Proxy Server"
command="$bin"
command_args="run -c /etc/sing-box/config.json"
pidfile="/run/\${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() {
    need net
    after firewall
}
start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
EOF
            chmod +x /etc/init.d/sing-box
            rc-update add sing-box default >/dev/null 2>&1 || true
            rc-service sing-box restart ;;
        procd)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh /etc/rc.common
START=99
STOP=10
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command $bin run -c /etc/sing-box/config.json
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param limits nofile="1048576"
    procd_close_instance
}
service_triggers() {
    procd_add_reload_trigger "sing-box"
}
EOF
            chmod +x /etc/init.d/sing-box
            /etc/init.d/sing-box enable
            /etc/init.d/sing-box restart ;;
        runit)
            mkdir -p /etc/sv/sing-box/log
            cat > /etc/sv/sing-box/run <<EOF
#!/bin/sh
exec 2>&1
exec $bin run -c /etc/sing-box/config.json
EOF
            cat > /etc/sv/sing-box/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/sing-box
EOF
            chmod +x /etc/sv/sing-box/run /etc/sv/sing-box/log/run
            mkdir -p /var/log/sing-box
            svc_ctl enable
            sleep 2
            sv restart sing-box 2>/dev/null || sv up sing-box ;;
        sysv|*)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          sing-box
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Sing-box Proxy Server
### END INIT INFO
BIN="$bin"
CONF="/etc/sing-box/config.json"
PIDFILE="/var/run/sing-box.pid"
case "\$1" in
    start)
        echo "Starting sing-box..."
        nohup "\$BIN" run -c "\$CONF" >>/var/log/sing-box.log 2>>/var/log/sing-box.err 9>&- &
        echo \$! > "\$PIDFILE" ;;
    stop)
        [ -f "\$PIDFILE" ] && kill "\$(cat \$PIDFILE)" 2>/dev/null; rm -f "\$PIDFILE" ;;
    restart) "\$0" stop; sleep 1; "\$0" start ;;
    status)
        if [ -f "\$PIDFILE" ] && kill -0 "\$(cat \$PIDFILE)" 2>/dev/null; then echo "sing-box running"; else echo "sing-box not running"; exit 3; fi ;;
    *) echo "Usage: \$0 {start|stop|restart|status}"; exit 1 ;;
esac
EOF
            chmod +x /etc/init.d/sing-box
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d sing-box defaults >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --add sing-box 2>/dev/null || true; fi
            /etc/init.d/sing-box restart ;;
    esac
}

# 按 init+包管理器卸载清理（不删配置目录，由调用方处理）
uninstall_service_and_pkg() {
    svc_ctl stop 2>/dev/null || true
    case "$INIT_SYS" in
        systemd)
            systemctl disable sing-box >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload >/dev/null 2>&1 || true ;;
        openrc)
            rc-update del sing-box default 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        procd)
            /etc/init.d/sing-box disable 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        runit)
            svc_ctl disable 2>/dev/null || true
            rm -rf /etc/sv/sing-box ;;
        sysv|*)
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d -f sing-box remove >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --del sing-box 2>/dev/null || true; fi
            rm -f /etc/init.d/sing-box ;;
    esac
}
# Only prompt reads use defaults. File parsing always calls Bash's own read.
prompt() {
    if [[ "$NONINTERACTIVE" == 1 ]]; then
        printf -v "${!#}" '%s' ""
    else
        builtin read -r "$@"
    fi
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }

valid_port_range() {
    local first=${1%-*} last=${1#*-}
    valid_port "$first" && valid_port "$last" && (( first <= last )) && [[ "$1" == "$first-$last" ]]
}

port_available() {
    local p=$1 sockets
    valid_port "$p" || return 1
    if [[ -s "$TX/ports" ]] && grep -Fxq "$p" "$TX/ports"; then return 1; fi
    if [[ -s "$CONFIG_PATH" ]]; then
        jq -e --argjson p "$p" 'all((.inbounds[]?,.endpoints[]?); .listen_port != $p)' \
            "$CONFIG_PATH" >/dev/null || return 1
    fi
    sockets=$(ss -H -tuln) || return 1
    awk -v p="$p" '$5 ~ (":" p "$") {used=1} END {exit used}' <<< "$sockets"
}

ask_port() {
    local name="$1" value="${2:-}" default="${3:-}" attempt
    while :; do
        if [[ -z "$value" ]]; then
            prompt -p "请输入 $name 端口（默认 ${default:-随机}）: " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "找不到可用端口，请检查 ss"; return 1; }
        elif ! port_available "$value"; then
            warn "端口 $value 无效或已被占用"
            [[ "$NONINTERACTIVE" != 1 && -z "${2:-}" ]] || return 1
            value=""
            continue
        fi
        printf '%s\n' "$value" >> "$TX/ports" || return 1
        printf '%s\n' "$value"
        return 0
    done
}

valid_ip() {
    local addr=$1 part count=0 compressed=0
    local -a parts
    [[ -n "$addr" && "$addr" != *[!a-fA-F0-9.:]* ]] || return 1
    if [[ "$addr" != *:* ]]; then
        [[ "$addr" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
        IFS=. builtin read -ra parts <<< "$addr"
        for part in "${parts[@]}"; do
            [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$part <= 255 )) || return 1
        done
        return 0
    fi
    if [[ "$addr" == *.* ]]; then
        valid_ip "${addr##*:}" || return 1
        addr="${addr%:*}:0:0"
    fi
    [[ "$addr" != *:::* && "$addr" != *::*::* && "$addr" != :[!:]* && "$addr" != *[!:]: ]] || return 1
    [[ "$addr" != *::* ]] || compressed=1
    IFS=: builtin read -ra parts <<< "$addr"
    for part in "${parts[@]}"; do
        [[ -n "$part" ]] || continue
        [[ "$part" =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1
        count=$((count+1))
    done
    (( (compressed && count < 8) || (!compressed && count == 8) ))
}

valid_domain() {
    local label
    local -a labels
    [[ ${#1} -le 253 && "$1" =~ ^[a-zA-Z0-9.-]+$ && "$1" != *..* && "$1" != .* && "$1" != *. && ! "$1" =~ ^[0-9.]+$ ]] || return 1
    IFS=. builtin read -ra labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" != -* && "$label" != *- ]] || return 1
    done
}

ask_listen_addr() {
    local input
    while :; do
        prompt -p "监听地址（默认 ::）: " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "请输入有效的 IPv4 或 IPv6 地址"
    done
}

url_encode() { jq -nr --arg text "$1" '$text | @uri'; }

rand_uuid() {
    local u
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        u=$(openssl rand -hex 16) || return 1
        [[ "$u" =~ ^[a-f0-9]{32}$ ]] || return 1
        printf '%s-%s-4%s-%x%s-%s\n' "${u:0:8}" "${u:8:4}" "${u:13:3}" \
            "$(( (16#${u:16:1} & 3) | 8 ))" "${u:17:3}" "${u:20}"
    fi
}

verify_cert() {
    local crt="$1" key="$2" domain="$3" pub priv
    [[ -f "$crt" && -f "$key" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null || return 1
    openssl x509 -in "$crt" -noout -checkhost "$domain" | grep -q 'does match' || return 1
    pub=$(openssl x509 -in "$crt" -noout -pubkey) || return 1
    priv=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
    [[ -n "$pub" && "$pub" == "$priv" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "证书将在 30 天内过期"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "无效的 TLS_SNI"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "提供的证书与私钥或域名不匹配"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "证书无效、过期或私钥不匹配，请更换证书"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "兼容模式将关闭部分链接的证书验证，请仅在可信环境使用"
    else
        info "默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names)

use_state() {
    STATE="$1"
    CONFIG_PATH="$STATE/config.json"
    CACHE_FILE="$STATE/.config_cache"
    PROTOCOL_FILE="$STATE/.protocols"
    REMOVED_DIR="$STATE/.removed"
}

use_state "$LIVE"

service_path() {
    case "$INIT_SYS" in
        systemd) echo /etc/systemd/system/sing-box.service ;;
        runit) echo /etc/sv/sing-box/run ;;
        *) echo /etc/init.d/sing-box ;;
    esac
}

copy_state() {
    local src=$1 dst=$2 name
    mkdir -p "$dst" || return 1
    chmod 700 "$dst" || return 1
    for name in "${MANAGED[@]}"; do
        [[ -e "$src/$name" ]] || continue
        cp -a "$src/$name" "$dst/" || return 1
    done
    # Never follow links from an imported snapshot while editing as root.
    [[ -z "$(find "$dst" ! -type f ! -type d -print -quit)" ]] ||
        { err "配置中含链接或特殊文件，已停止"; return 1; }
}

# Keep each file replacement on the same filesystem. Publish config.json last.
publish_state() {
    local src=$1 name
    for name in "${MANAGED[@]:1}" config.json; do
        if [[ -d "$LIVE/$name" ]]; then
            mv "$LIVE/$name" "$src/.previous-$name" || return 1
        fi
        if [[ -e "$src/$name" ]]; then
            mv -f "$src/$name" "$LIVE/$name" || return 1
        elif [[ -f "$LIVE/$name" ]]; then
            rm -f "$LIVE/$name" || return 1
        fi
    done
}

begin_change() {
    [[ -z "$TX" ]] || { err "已有配置变更"; return 1; }
    mkdir -p "$LIVE"
    chmod 700 "$LIVE"
    TX=$(mktemp -d "$LIVE/.change.XXXXXXXX")
    APPLYING=0
    RESTARTED=0
    REPLACING=0
    UNIT_CHANGED=0
    WAS_RUNNING=0
    SERVICE_PATH=$(service_path)
    trap 'finish_change "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if svc_ctl status >/dev/null 2>&1; then WAS_RUNNING=1; fi
    copy_state "$LIVE" "$TX/old"
    if [[ ! -e "$TX/old/.node_names" && -f /root/node_names.txt ]]; then
        cp /root/node_names.txt "$TX/old/.node_names"
    fi
    copy_state "$TX/old" "$TX/new"
    use_state "$TX/new"
}

restore_file() {
    local old=$1 path=$2 tmp
    if [[ -e "$old" ]]; then
        tmp=$(mktemp "$path.restore.XXXXXXXX") || return 1
        cp -p "$old" "$tmp" && mv -f "$tmp" "$path"
    else
        rm -f "$path"
    fi
}

finish_change() {
    local rc=$1 failed=0
    trap - EXIT INT TERM HUP
    set +e
    use_state "$LIVE"
    if (( RESTARTED )); then svc_ctl stop >/dev/null 2>&1; fi
    if (( APPLYING )); then publish_state "$TX/old" || failed=1; fi
    if (( REPLACING )); then restore_file "$TX/binary" "$BIN" || failed=1; fi
    if (( UNIT_CHANGED )); then
        restore_file "$TX/unit" "$SERVICE_PATH" || failed=1
        if [[ "$INIT_SYS" == systemd ]]; then
            systemctl daemon-reload || failed=1
            if [[ ! -f "$TX/unit" ]]; then systemctl disable sing-box >/dev/null 2>&1; fi
        fi
    fi
    if (( RESTARTED && WAS_RUNNING )); then
        svc_ctl restart && wait_healthy || failed=1
    fi
    if (( failed )); then
        err "恢复未完成，请检查服务和 $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "变更已撤销，已恢复原状态"; fi
    rm -rf -- "$TX"
    exit "$rc"
}

end_change() {
    trap - EXIT INT TERM HUP
    use_state "$LIVE"
    rm -rf -- "$TX"
    TX=""
}

validate_candidate() {
    local binary=$1
    jq -e 'type=="object" and ([.inbounds[]?,.endpoints[]?] |
        map(.listen_port | select(. != null)) | all(type=="number" and .==floor and .>=1 and .<=65535))' \
        "$CONFIG_PATH" >/dev/null || { err "无效的配置或端口"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "配置检查失败"; return 1; }
}

health_sample() {
    local sockets proto port pid="" process='"sing-box"'
    if [[ "$INIT_SYS" == systemd ]]; then
        systemctl is-active --quiet sing-box || return 1
        pid=$(systemctl show sing-box -p MainPID --value) || return 1
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        process="pid=$pid,"
    else
        svc_ctl status >/dev/null 2>&1 || return 1
    fi
    sockets=$(ss -H -tulnp 2>/dev/null) || return 1
    while read -r proto port; do
        [[ -n "$port" ]] || continue
        awk -v p="$port" -v net="$proto" -v proc="$process" '
          $1==net && $5 ~ (":" p "$") && index($0,proc) {seen=1}
          END {exit !seen}' <<< "$sockets" || return 1
    done <<< "$EXPECTED_PORTS"
}

wait_healthy() {
    local EXPECTED_PORTS i good=0
    EXPECTED_PORTS=$(jq -r '(.inbounds[]?, .endpoints[]?) | select(.listen_port) |
        .listen_port as $port |
        (if .network=="udp" or (.type|IN("hysteria2","tuic","wireguard","hysteria")) then "udp"
         elif .type=="shadowsocks" and (.network//"")=="" then "tcp","udp"
         else "tcp" end) + " " + ($port|tostring)' "$LIVE/config.json") || return 1
    for ((i=0; i<15; i++)); do
        if health_sample; then
            good=$((good+1))
            if (( good >= 2 )); then return 0; fi
        else
            good=0
        fi
        sleep 1
    done
    err "服务或监听端口检查失败，请检查 ss -tulnp 和服务日志"
    return 1
}

apply_change() {
    local mode=$1 binary
    binary=$(command -v sing-box)
    if [[ "$mode" != restore && -f "$STATE/certs/fullchain.pem" && "$TLS_SNI" != www.bing.com ]]; then
        valid_domain "$TLS_SNI"
        jq --arg sni "$TLS_SNI" --arg cert "$LIVE/certs/fullchain.pem" '
            (.inbounds[]?.tls | objects | select(.certificate_path==$cert and .server_name=="www.bing.com") | .server_name) = $sni' \
            "$CONFIG_PATH" > "$TX/tls.json"
        mv "$TX/tls.json" "$CONFIG_PATH"
    fi
    validate_candidate "$binary"
    if [[ -s "$LIVE/config.json" ]]; then backup_config; fi
    APPLYING=1
    publish_state "$STATE"
    use_state "$LIVE"
    secure_perms
    RESTARTED=1
    if [[ "$mode" == install ]]; then
        if [[ -e "$SERVICE_PATH" ]]; then cp -p "$SERVICE_PATH" "$TX/unit"; fi
        UNIT_CHANGED=1
        setup_service_by_init "$binary"
    else
        svc_ctl restart
    fi
    wait_healthy
    if (( REPLACING )); then sha256sum "$BIN" > "$LIVE/.managed-bin"; fi
    end_change
    info "配置已生效，服务及监听端口检查通过"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "缺少可信 SHA-256 摘要"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "下载文件 SHA-256 不匹配"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "版本格式无效"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "无法读取发布信息"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "找不到发布包或摘要 $archive"; return 1; }
    info "下载并验证 $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "版本不匹配"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "拒绝覆盖符号链接 $BIN"; return 1; fi
    if [[ -f "$BIN" ]]; then cp -p "$BIN" "$TX/binary"; fi
    temp=$(mktemp "$BIN.new.XXXXXXXX")
    if ! cp "$candidate" "$temp" || ! chmod 755 "$temp" || ! mv -f "$temp" "$BIN"; then
        rm -f "$temp"
        return 1
    fi
    REPLACING=1
    export PATH="/usr/local/bin:$PATH"
    hash -r
    [[ "$(command -v sing-box)" == "$BIN" && "$(binary_version "$BIN")" == "$version" ]] ||
        { err "安装路径或版本验证失败"; return 1; }
    info "已验证 $BIN $version"
}
NONINTERACTIVE=0
detect_os
get_public_ip() {
    local ip=""
    for url in \
        "https://api.ipify.org" \
        "https://ipinfo.io/ip" \
        "https://ifconfig.me" \
        "https://icanhazip.com" \
        "https://ipecho.net/plain"; do
        ip=$(curl -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$ip" ] && valid_ip "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo YOUR_SERVER_IP
}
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
action_edit_config() {
    begin_change
    if [[ -n "${EDITOR:-}" ]]; then "$EDITOR" "$CONFIG_PATH"
    elif command -v nano >/dev/null; then nano "$CONFIG_PATH"
    else vi "$CONFIG_PATH"; fi
    commit_panel
}

reset_port() {
    local tag=$1 old new key
    old=$(tag_port "$tag")
    valid_port "$old" || { err "未找到端口"; return 1; }
    read -r -p "输入 $(tag_to_name "$tag") 新端口（回车保持 $old）: " new
    if [[ -z "$new" || "$new" == "$old" ]]; then info "端口未修改"; return 0; fi
    begin_change
    new=$(ask_port "$tag" "$new")
    jq --arg tag "$tag" --argjson port "$new" \
        '((.inbounds[]?,.endpoints[]?) | select(.tag==$tag) | .listen_port) = $port' \
        "$CONFIG_PATH" > "$TX/ports.json"
    mv "$TX/ports.json" "$CONFIG_PATH"
    key=$(tag_to_flag "$tag")
    set_cache_key "${key#ENABLE_}_PORT" "$new"
    commit_panel
    info "端口已更新 $old → $new"
}

commit_panel() {
    read_config
    write_protocols
    update_cache_flags
    generate_uris
    if [[ "$ENABLE_WIREGUARD" == true && -n "${WG_PEER_PK:-}" && -n "${WG_SERVER_PUB:-}" ]]; then
        local endpoint="${CUSTOM_IP:-$(get_public_ip)}"
        [[ "$endpoint" != *:* ]] || endpoint="[$endpoint]"
        cat > "$STATE/wireguard-client.conf" <<WGCONF
[Interface]
PrivateKey = $WG_PEER_PK
Address = 10.66.66.2/32
DNS = 1.1.1.1

[Peer]
PublicKey = $WG_SERVER_PUB
Endpoint = ${endpoint}:${WIREGUARD_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
WGCONF
    elif [[ "$ENABLE_WIREGUARD" == false ]]; then
        rm -f "$STATE/wireguard-client.conf"
    fi
    apply_change restart
    if [[ "$SHOW_SECRETS" == 1 ]]; then cat "$LIVE/uris.txt"; fi
}

action_update() {
    begin_change
    install_singbox_any update
    apply_change install
    info "更新完成 $(binary_version "$BIN")"
}

backup_hashes() (
    cd "$1" || exit 1
    find data manifest.json -type f -exec sha256sum '{}' \; | LC_ALL=C sort
)

verify_backup() {
    local dir=$1
    [[ -d "$dir/data" && -f "$dir/data/config.json" && -f "$dir/checksums.sha256" ]] || return 1
    [[ -z "$(find "$dir" ! -type f ! -type d -print -quit)" ]] || return 1
    jq -e '.format==1' "$dir/manifest.json" >/dev/null || return 1
    backup_hashes "$dir" | cmp -s - "$dir/checksums.sha256"
}

full_backup() {
    local pending
    [[ -s "$LIVE/config.json" ]] || { err "没有可以备份的配置"; return 1; }
    mkdir -p "$BACKUPS"
    chmod 700 "$BACKUPS"
    pending=$(mktemp -d "$BACKUPS/.pending.XXXXXXXX")
    copy_state "$LIVE" "$pending/data"
    if [[ -f /root/node_names.txt && ! -f "$pending/data/.node_names" ]]; then
        cp /root/node_names.txt "$pending/data/.node_names"
    fi
    jq -n --arg date "$(date -u +%FT%TZ)" --arg version "$(binary_version sing-box || true)" \
        --arg init "$INIT_SYS" --arg arch "$ARCH" \
        '{format:1,created_at:$date,version:$version,init:$init,arch:$arch}' > "$pending/manifest.json"
    backup_hashes "$pending" > "$pending/checksums.sha256"
    verify_backup "$pending" || { err "备份校验失败"; return 1; }
    LAST_BACKUP="$BACKUPS/$(date +%Y%m%d-%H%M%S)-${pending##*.}"
    mv "$pending" "$LAST_BACKUP"
    info "备份已验证 $LAST_BACKUP（含私钥，请妥善保管）"
}

backup_menu() {
    local choice n file confirm
    local -a copies=()
    echo "1) 完整备份  2) 列表  3) 校验  4) 恢复  5) 加密导出  6) 删除指定备份"
    read -r choice
    if [[ "$choice" == 1 ]]; then full_backup; return; fi
    for file in "$BACKUPS"/[0-9]*; do
        [[ -d "$file" ]] || continue
        copies+=("$file")
        echo "${#copies[@]}) ${file##*/}"
    done
    case "$choice" in 3|4|5|6) ;; *) return 0 ;; esac
    read -r -p "备份编号: " n
    valid_port "$n" && (( n <= ${#copies[@]} )) || return 1
    file=${copies[n-1]}
    if [[ "$choice" == 6 ]]; then
        read -r -p "输入 DELETE 确认删除 $file: " confirm
        if [[ "$confirm" == DELETE ]]; then rm -rf -- "$file"; fi
        return 0
    fi
    verify_backup "$file" || { err "备份不完整或校验失败"; return 1; }
    info "校验通过"
    if [[ "$choice" == 4 ]]; then
        read -r -p "恢复并重启服务？输入 yes 确认: " confirm
        [[ "$confirm" == yes ]] || return 0
        full_backup
        begin_change
        copy_state "$file/data" "$TX/restore"
        use_state "$TX/restore"
        apply_change restore
    elif [[ "$choice" == 5 ]]; then
        command -v gpg >/dev/null || { err "加密导出需要 GnuPG"; return 1; }
        tar -czf - -C "$BACKUPS" "${file##*/}" | gpg --symmetric --output "$file.tar.gz.gpg"
        info "已加密导出 $file.tar.gz.gpg"
    fi
}

action_uninstall() {
    local confirm name path marker
    read -r -p "确认卸载并移除托管配置？(y/N): " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    full_backup
    uninstall_service_and_pkg
    if [[ -f "$LIVE/.managed-bin" && "$(sha256sum "$BIN")" == "$(cat "$LIVE/.managed-bin")" ]]; then
        rm -f "$BIN" "$LIVE/.managed-bin"
    fi
    for name in "${MANAGED[@]}" config.json.bak; do
        case "$name" in
            certs) rm -f "$LIVE/certs/fullchain.pem" "$LIVE/certs/privkey.pem" ;;
            .removed) rm -f "$LIVE/.removed/"*-in.json ;;
            *) rm -f -- "$LIVE/$name" ;;
        esac
    done
    for name in bbr logrotate; do
        marker="$LIVE/.managed-$name"
        [[ -f "$marker" ]] || continue
        case "$name" in
            bbr) path=/etc/sysctl.d/99-candies-sb.conf ;;
            logrotate) path=/etc/logrotate.d/sing-box ;;
        esac
        if [[ -f "$path" && "$(sha256sum "$path")" == "$(cat "$marker")" ]]; then
            read -r -p "移除脚本生成的 $path？(y/N): " confirm
            if [[ "$confirm" =~ ^[Yy]$ ]]; then rm -f "$path" "$marker"; fi
        fi
    done
    rm -f "$LIVE"/config.json.bak.20* /usr/local/bin/candies-sb /usr/bin/candies-sb
    info "卸载完成，保留系统软件包及备份 $LAST_BACKUP"
}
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


# 添加新协议（不重装、不动已有节点；选协议后再选变体）
action_add_protocol() {
    begin_change
    read_config || return 1

    if ! command -v jq >/dev/null 2>&1; then
        err "缺少 jq,请先安装 jq"
        return 1
    fi

    info "=== 添加新协议 ==="
    echo "1) Shadowsocks (SS)   [ $([ "${ENABLE_SS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
    echo "2) Hysteria2 (HY2)   [ $([ "${ENABLE_HY2:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
    echo "3) TUIC              [ $([ "${ENABLE_TUIC:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
    echo "4) VLESS             [ Reality:$([ "${ENABLE_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) TLS:$([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
    echo "5) AnyTLS            [ Reality:$([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo 已安装 || echo 未安装) TLS:$([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
    echo "6) Trojan            [ TLS:$([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) Reality:$([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  经典 TLS 伪装"
    echo "7) VMess             [ WS+TLS:$([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo 已安装 || echo 未安装) Reality:$([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  WS 可套 CDN"
    echo "8) NaiveProxy        [ $([ "${ENABLE_NAIVE:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  HTTP/2 伪装，需域名+真证书"
    echo "9) ShadowTLS v3      [ $([ "${ENABLE_SHADOWTLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  套 SS 后端握手伪装"
    echo "10) SOCKS5           [ $([ "${ENABLE_SOCKS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  账号密码"
    echo "11) HTTP 代理        [ $([ "${ENABLE_HTTP:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  账号密码"
    echo "12) WireGuard        [ $([ "${ENABLE_WIREGUARD:-false}" = "true" ] && echo 已安装 || echo 未安装) ]  整机组网 VPN"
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
                echo "1) Reality + Vision（推荐）  [ $([ "${ENABLE_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "2) TLS（自签证书）          [ $([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "请选择（默认 1，回车跳过）:"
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
                echo "1) Reality（推荐）  [ $([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "2) TLS（自签证书）  [ $([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "请选择（默认 1，回车跳过）:"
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
                echo "1) TLS（自签证书，经典 Trojan）  [ $([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "2) Reality（抗主动探测）          [ $([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "请选择（默认 1，回车跳过）:"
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
                echo "1) WS + TLS（可套 CDN）  [ $([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "2) Reality（抗主动探测）  [ $([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo 已安装 || echo 未安装) ]"
                echo "请选择（默认 1，回车跳过）:"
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
# tag → .protocols 开关
tag_to_flag() {
    case "$1" in
        ss-in) echo "ENABLE_SS" ;;
        hy2-in) echo "ENABLE_HY2" ;;
        tuic-in) echo "ENABLE_TUIC" ;;
        vless-in) echo "ENABLE_REALITY" ;;
        vless-tls-in) echo "ENABLE_VLESS_TLS" ;;
        anytls-in) echo "ENABLE_ANYTLS" ;;
        anytls-tls-in) echo "ENABLE_ANYTLS_TLS" ;;
        trojan-tls-in) echo "ENABLE_TROJAN_TLS" ;;
        trojan-reality-in) echo "ENABLE_TROJAN_REALITY" ;;
        vmess-ws-in) echo "ENABLE_VMESS_WS" ;;
        vmess-reality-in) echo "ENABLE_VMESS_REALITY" ;;
        naive-in) echo "ENABLE_NAIVE" ;;
        shadowtls-in) echo "ENABLE_SHADOWTLS" ;;
        socks-in) echo "ENABLE_SOCKS" ;;
        http-in) echo "ENABLE_HTTP" ;;
        wireguard-in) echo "ENABLE_WIREGUARD" ;;
        *) echo "" ;;
    esac
}

# tag → 显示名
tag_to_name() {
    case "$1" in
        ss-in) echo "Shadowsocks (SS)" ;;
        hy2-in) echo "Hysteria2 (HY2)" ;;
        tuic-in) echo "TUIC" ;;
        vless-in) echo "VLESS Reality" ;;
        vless-tls-in) echo "VLESS TLS" ;;
        anytls-in) echo "AnyTLS Reality" ;;
        anytls-tls-in) echo "AnyTLS TLS" ;;
        trojan-tls-in) echo "Trojan TLS" ;;
        trojan-reality-in) echo "Trojan Reality" ;;
        vmess-ws-in) echo "VMess WS+TLS" ;;
        vmess-reality-in) echo "VMess Reality" ;;
        naive-in) echo "NaiveProxy" ;;
        shadowtls-in) echo "ShadowTLS v3" ;;
        socks-in) echo "SOCKS5" ;;
        http-in) echo "HTTP 代理" ;;
        wireguard-in) echo "WireGuard" ;;
        *) echo "$1" ;;
    esac
}

# tag → 专属缓存键（空格分隔；Reality 共享密钥另行处理）
tag_cache_keys() {
    case "$1" in
        ss-in) echo "SS_PORT SS_PSK SS_METHOD" ;;
        hy2-in) echo "HY2_PORT HY2_PSK HY2_OBFS HY2_OBFS_PSK" ;;
        tuic-in) echo "TUIC_PORT TUIC_UUID TUIC_PSK TUIC_CC" ;;
        vless-in) echo "REALITY_PORT REALITY_UUID" ;;
        vless-tls-in) echo "VLESS_TLS_PORT VLESS_TLS_UUID" ;;
        anytls-in) echo "ANYTLS_PORT ANYTLS_USER ANYTLS_PSK" ;;
        anytls-tls-in) echo "ANYTLS_TLS_PORT ANYTLS_TLS_USER ANYTLS_TLS_PSK ANYTLS_TLS_LISTEN" ;;
        trojan-tls-in) echo "TROJAN_TLS_PORT TROJAN_TLS_PSK TROJAN_TLS_LISTEN" ;;
        trojan-reality-in) echo "TROJAN_REALITY_PORT TROJAN_REALITY_PSK TROJAN_REALITY_LISTEN" ;;
        vmess-ws-in) echo "VMESS_WS_PORT VMESS_WS_UUID VMESS_WS_PATH VMESS_WS_LISTEN" ;;
        vmess-reality-in) echo "VMESS_REALITY_PORT VMESS_REALITY_UUID VMESS_REALITY_LISTEN" ;;
        naive-in) echo "NAIVE_PORT NAIVE_USER NAIVE_PSK NAIVE_DOMAIN NAIVE_CERT NAIVE_KEY NAIVE_ACME_EMAIL NAIVE_LISTEN" ;;
        shadowtls-in) echo "SHADOWTLS_PORT SHADOWTLS_PSK SHADOWTLS_SNI SHADOWTLS_LISTEN" ;;
        socks-in) echo "SOCKS_PORT SOCKS_USER SOCKS_PSK SOCKS_LISTEN" ;;
        http-in) echo "HTTP_PORT HTTP_USER HTTP_PSK HTTP_LISTEN" ;;
        wireguard-in) echo "WIREGUARD_PORT WG_SERVER_PK WG_SERVER_PUB WG_PEER_PK WG_PEER_PUB" ;;
        *) echo "" ;;
    esac
}

# 已安装的 tag（每行一个）
installed_tags() {
    [ "${ENABLE_SS:-false}" = "true" ] && echo "ss-in"
    [ "${ENABLE_HY2:-false}" = "true" ] && echo "hy2-in"
    [ "${ENABLE_TUIC:-false}" = "true" ] && echo "tuic-in"
    [ "${ENABLE_REALITY:-false}" = "true" ] && echo "vless-in"
    [ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo "vless-tls-in"
    [ "${ENABLE_ANYTLS:-false}" = "true" ] && echo "anytls-in"
    [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo "anytls-tls-in"
    [ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo "trojan-tls-in"
    [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo "trojan-reality-in"
    [ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo "vmess-ws-in"
    [ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo "vmess-reality-in"
    [ "${ENABLE_NAIVE:-false}" = "true" ] && echo "naive-in"
    [ "${ENABLE_SHADOWTLS:-false}" = "true" ] && echo "shadowtls-in"
    [ "${ENABLE_SOCKS:-false}" = "true" ] && echo "socks-in"
    [ "${ENABLE_HTTP:-false}" = "true" ] && echo "http-in"
    [ "${ENABLE_WIREGUARD:-false}" = "true" ] && echo "wireguard-in"
    return 0
}

# tag 的监听端口
tag_port() {
    jq -r --arg t "$1" '(.inbounds[] | select(.tag==$t) | .listen_port), ((.endpoints // [])[] | select(.tag==$t) | .listen_port) // empty' "$CONFIG_PATH" 2>/dev/null | head -n1
}

# 设置/删除缓存键（值里可能含 / = 等字符，用删行再追加，避免 sed 替换转义问题）
set_cache_key() {
    local k="$1" v="$2"
    sed -i "/^${k}=/d" "$CACHE_FILE" 2>/dev/null
    printf '%s=%s\n' "$k" "$v" >> "$CACHE_FILE"
}
del_cache_key() {
    sed -i "/^${1}=/d" "$CACHE_FILE" 2>/dev/null
}

# 备份一条已安装的入站（配置 + 凭据）到 $REMOVED_DIR/<tag>.json
backup_inbound() {
    local tag="$1" name inbound_json cache_json keys k v ts
    name=$(tag_to_name "$tag")
    mkdir -p "$REMOVED_DIR"
    inbound_json=$(jq -c --arg t "$tag" '(.inbounds[] | select(.tag==$t)), ((.endpoints // [])[] | select(.tag==$t))' "$CONFIG_PATH" 2>/dev/null | head -n1)
    [ -z "$inbound_json" ] || [ "$inbound_json" = "null" ] && { err "未找到入站: $tag"; return 1; }
    cache_json="{}"
    keys=$(tag_cache_keys "$tag")
    for k in $keys; do
        v=$(grep "^${k}=" "$CACHE_FILE" 2>/dev/null | head -n1 | cut -d= -f2-)
        [ -n "$v" ] && cache_json=$(echo "$cache_json" | jq --arg k "$k" --arg v "$v" '. + {($k): $v}')
    done
    # Reality 变体额外备份共享密钥（恢复时若已存在则值相同，覆盖无害）
    case "$tag" in
        vless-in|anytls-in|trojan-reality-in|vmess-reality-in)
            for k in REALITY_PK REALITY_PUB REALITY_SID REALITY_SNI; do
                v=$(grep "^${k}=" "$CACHE_FILE" 2>/dev/null | head -n1 | cut -d= -f2-)
                [ -n "$v" ] && cache_json=$(echo "$cache_json" | jq --arg k "$k" --arg v "$v" '. + {($k): $v}')
            done
            ;;
    esac
    ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date +"%Y-%m-%d %H:%M")
    jq -n --arg tag "$tag" --arg name "$name" --arg ts "$ts" --argjson inbound "$inbound_json" --argjson cache "$cache_json" \
        '{tag:$tag, name:$name, removed_at:$ts, inbound:$inbound, cache:$cache}' > "$REMOVED_DIR/$tag.json" \
        || { err "备份写入失败: $tag"; return 1; }
    info "已备份 $name 到 $REMOVED_DIR/$tag.json"
}

# 卸载协议（备份凭据，之后可原样恢复）
action_uninstall_protocol() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "缺少 jq,请先安装 jq"
        return 1
    fi
    local tags_list
    tags_list=$(installed_tags)
    [ -z "$tags_list" ] && { warn "没有已安装的协议"; return 1; }
    info "=== 卸载协议（会备份凭据，之后可原样恢复）==="
    local i=1 tag name port
    local -a arr
    while IFS= read -r tag; do
        [ -z "$tag" ] && continue
        name=$(tag_to_name "$tag"); port=$(tag_port "$tag")
        echo "$i) $name  [端口 $port]"
        arr[$i]="$tag"
        i=$((i+1))
    done <<< "$tags_list"
    echo "请选择要卸载的编号(多个用空格分隔，回车取消):"
    read -r input
    [ -z "${input:-}" ] && { info "已取消"; return 0; }
    local to_remove="" n
    for n in $input; do
        valid_port "$n" || continue
        tag="${arr[$n]:-}"
        [ -z "$tag" ] && { warn "无效选项: $n"; continue; }
        to_remove="$to_remove $tag"
    done
    [ -z "${to_remove// /}" ] && { warn "没有可卸载的协议"; return 1; }
    local flag keys k
    for tag in $to_remove; do
        name=$(tag_to_name "$tag")
        backup_inbound "$tag" || { warn "备份 $name 失败，跳过"; continue; }
        if ! jq --arg t "$tag" 'del(.inbounds[] | select(.tag==$t)) | if .endpoints then del(.endpoints[] | select(.tag==$t)) | if (.endpoints|length)==0 then del(.endpoints) else . end else . end' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp"; then
            err "删除 $name 失败"
            return 1
        fi
        mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
        flag=$(tag_to_flag "$tag")
        printf -v "$flag" '%s' false
        keys=$(tag_cache_keys "$tag")
        for k in $keys; do
            del_cache_key "$k"
        done
        # Reality 共享密钥对保留在缓存里不删：以后恢复/重装 Reality 变体时复用，订阅链接不变
        info "已卸载 $name（凭据已备份）"
    done
    commit_panel
    info "✅ 卸载完成。备份在 /etc/sing-box/.removed/，用菜单里的“恢复已卸载协议”可原样装回（端口、密码、密钥都不变）。"
}

# 恢复已卸载的协议（端口、密码、密钥原样恢复）
action_restore_protocol() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "缺少 jq,请先安装 jq"
        return 1
    fi
    mkdir -p "$REMOVED_DIR"
    local files
    files=$(ls "$REMOVED_DIR"/*.json 2>/dev/null)
    [ -z "$files" ] && { warn "没有已卸载的协议备份（$REMOVED_DIR 为空）"; return 1; }
    info "=== 恢复已卸载协议（端口、密码、密钥原样恢复）==="
    local i=1 f tag name port removed_at
    local -a arr
    for f in $files; do
        tag=$(jq -r '.tag // empty' "$f" 2>/dev/null)
        name=$(jq -r '.name // empty' "$f" 2>/dev/null)
        port=$(jq -r '.inbound.listen_port // empty' "$f" 2>/dev/null)
        removed_at=$(jq -r '.removed_at // empty' "$f" 2>/dev/null)
        [ -z "$tag" ] && continue
        if jq -e --arg t "$tag" '(.inbounds[] | select(.tag==$t)), ((.endpoints // [])[] | select(.tag==$t))' "$CONFIG_PATH" >/dev/null 2>&1; then
            echo "$i) $name  [已安装，跳过]"
        else
            echo "$i) $name  [端口 $port，卸载于 $removed_at]"
        fi
        arr[$i]="$tag"
        i=$((i+1))
    done
    echo "请选择要恢复的编号(多个用空格分隔，回车取消):"
    read -r input
    [ -z "${input:-}" ] && { info "已取消"; return 0; }
    local to_restore="" n
    for n in $input; do
        valid_port "$n" || continue
        tag="${arr[$n]:-}"
        [ -z "$tag" ] && { warn "无效选项: $n"; continue; }
        to_restore="$to_restore $tag"
    done
    [ -z "${to_restore// /}" ] && { warn "没有可恢复的协议"; return 1; }
    local inbound new_port flag cache_keys k v
    for tag in $to_restore; do
        f="$REMOVED_DIR/$tag.json"
        [ ! -f "$f" ] && { warn "备份不存在: $tag"; continue; }
        if jq -e --arg t "$tag" '(.inbounds[] | select(.tag==$t)), ((.endpoints // [])[] | select(.tag==$t))' "$CONFIG_PATH" >/dev/null 2>&1; then
            warn "$(tag_to_name "$tag") 已安装，跳过"
            continue
        fi
        inbound=$(jq -c '.inbound' "$f")
        port=$(echo "$inbound" | jq -r '.listen_port // empty')
        # 端口被占则提示换端口
        if [[ -n "$port" ]] && ! port_available "$port"; then
            warn "端口 $port 已被占用，请输入 $(tag_to_name "$tag") 的新端口（留空取消）:"
            read -r new_port
            [ -z "${new_port:-}" ] && { warn "已跳过 $(tag_to_name "$tag")"; continue; }
            port_available "$new_port" || { warn "端口无效或已占用"; continue; }
            inbound=$(echo "$inbound" | jq --argjson p "$new_port" '.listen_port = $p')
            port="$new_port"
        fi
        if [ "$tag" = "wireguard-in" ]; then
            jq --argjson ib "$inbound" '.endpoints = ((.endpoints // []) + [$ib])' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" || { err "恢复 $(tag_to_name "$tag") 失败"; return 1; }
        elif ! jq --argjson ib "$inbound" '.inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp"; then
            err "恢复 $(tag_to_name "$tag") 失败"
            return 1
        fi
        mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
        flag=$(tag_to_flag "$tag")
        printf -v "$flag" '%s' true
        # 恢复缓存（端口若改了，同步改 *_PORT 键）
        cache_keys=$(jq -r '.cache | keys[]' "$f" 2>/dev/null)
        for k in $cache_keys; do
            v=$(jq -r --arg k "$k" '.cache[$k] // empty' "$f")
            case "$k" in
                *_PORT) v="$port" ;;
            esac
            set_cache_key "$k" "$v"
        done
        rm -f "$f"
        info "已恢复 $(tag_to_name "$tag")（端口 $port，凭据不变）"
    done
    commit_panel
    info "✅ 恢复完成。"
}

# 切换已安装节点的变体（保留端口与凭据；SS 换加密方式会重新生成密码）
action_switch_variant() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "缺少 jq,请先安装 jq"
        return 1
    fi
    info "=== 切换协议变体（端口、密码、密钥尽量保留）==="
    local i=1
    local -a arr kinds
    if [ "${ENABLE_REALITY:-false}" = "true" ]; then
        echo "$i) VLESS Reality → VLESS TLS（端口 $(tag_port vless-in) 不变，UUID 不变）"
        arr[$i]="vless-in"; kinds[$i]="vless-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_VLESS_TLS:-false}" = "true" ]; then
        echo "$i) VLESS TLS → VLESS Reality（端口 $(tag_port vless-tls-in) 不变，UUID 不变）"
        arr[$i]="vless-tls-in"; kinds[$i]="vless-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
        echo "$i) AnyTLS Reality → AnyTLS TLS（端口 $(tag_port anytls-in) 不变，账号密码不变）"
        arr[$i]="anytls-in"; kinds[$i]="anytls-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ]; then
        echo "$i) AnyTLS TLS → AnyTLS Reality（端口 $(tag_port anytls-tls-in) 不变，账号密码不变）"
        arr[$i]="anytls-tls-in"; kinds[$i]="anytls-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_HY2:-false}" = "true" ]; then
        if [ "${HY2_OBFS:-none}" = "salamander" ]; then
            echo "$i) HY2：去掉 salamander 混淆（端口、密码不变）"
        else
            echo "$i) HY2：加上 salamander 混淆（端口、密码不变）"
        fi
        arr[$i]="hy2-in"; kinds[$i]="hy2-obfs"; i=$((i+1))
    fi
    if [ "${ENABLE_TUIC:-false}" = "true" ]; then
        echo "$i) TUIC：切换拥塞控制（当前 ${TUIC_CC:-bbr}，端口、账号不变）"
        arr[$i]="tuic-in"; kinds[$i]="tuic-cc"; i=$((i+1))
    fi
    if [ "${ENABLE_SS:-false}" = "true" ]; then
        echo "$i) SS：切换加密方式（当前 ${SS_METHOD}，端口不变，密码会重新生成）"
        arr[$i]="ss-in"; kinds[$i]="ss-method"; i=$((i+1))
    fi
    if [ "${ENABLE_TROJAN_TLS:-false}" = "true" ]; then
        echo "$i) Trojan TLS → Trojan Reality（端口 $(tag_port trojan-tls-in) 不变，密码不变）"
        arr[$i]="trojan-tls-in"; kinds[$i]="trojan-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ]; then
        echo "$i) Trojan Reality → Trojan TLS（端口 $(tag_port trojan-reality-in) 不变，密码不变）"
        arr[$i]="trojan-reality-in"; kinds[$i]="trojan-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_VMESS_WS:-false}" = "true" ]; then
        echo "$i) VMess WS+TLS → VMess Reality（端口 $(tag_port vmess-ws-in) 不变，UUID 不变）"
        arr[$i]="vmess-ws-in"; kinds[$i]="vmess-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_VMESS_REALITY:-false}" = "true" ]; then
        echo "$i) VMess Reality → VMess WS+TLS（端口 $(tag_port vmess-reality-in) 不变，UUID 不变）"
        arr[$i]="vmess-reality-in"; kinds[$i]="vmess-ws"; i=$((i+1))
    fi
    [ "$i" = "1" ] && { warn "没有可切换的协议"; return 1; }
    echo "请选择要切换的编号（回车取消）:"
    read -r input
    [ -z "${input:-}" ] && { info "已取消"; return 0; }
    valid_port "$input" || return 1
    local from="${arr[$input]:-}" target="${kinds[$input]:-}"
    [ -z "$from" ] && { warn "无效选项: $input"; return 1; }
    case "$target" in
        vless-tls) [ "${ENABLE_VLESS_TLS:-false}" = "true" ] && { warn "VLESS TLS 已安装，不能切换（会重复）"; return 1; } ;;
        vless-reality) [ "${ENABLE_REALITY:-false}" = "true" ] && { warn "VLESS Reality 已安装，不能切换（会重复）"; return 1; } ;;
        anytls-tls) [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && { warn "AnyTLS TLS 已安装，不能切换（会重复）"; return 1; } ;;
        anytls-reality) [ "${ENABLE_ANYTLS:-false}" = "true" ] && { warn "AnyTLS Reality 已安装，不能切换（会重复）"; return 1; } ;;
        trojan-tls) [ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && { warn "Trojan TLS 已安装，不能切换（会重复）"; return 1; } ;;
        trojan-reality) [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && { warn "Trojan Reality 已安装，不能切换（会重复）"; return 1; } ;;
        vmess-ws) [ "${ENABLE_VMESS_WS:-false}" = "true" ] && { warn "VMess WS 已安装，不能切换（会重复）"; return 1; } ;;
        vmess-reality) [ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && { warn "VMess Reality 已安装，不能切换（会重复）"; return 1; } ;;
    esac

    local port uuid user psk method cc obfs_psk new_inbound
    case "$target" in
        vless-tls)
            ensure_cert || { return 1; }
            port=$(tag_port vless-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vless-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" \
                '{type:"vless",tag:"vless-tls-in",listen:"::",listen_port:$port,users:[{uuid:$uuid}],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vless-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_REALITY=false; ENABLE_VLESS_TLS=true
            del_cache_key REALITY_PORT; del_cache_key REALITY_UUID
            # Reality 密钥对保留在缓存里，之后切回 Reality 时复用
            set_cache_key VLESS_TLS_PORT "$port"
            set_cache_key VLESS_TLS_UUID "$uuid"
            info "已切换：VLESS Reality → VLESS TLS（端口 $port，UUID 不变）"
            ;;
        vless-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port vless-tls-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vless-tls-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"vless",tag:"vless-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vless-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VLESS_TLS=false; ENABLE_REALITY=true
            del_cache_key VLESS_TLS_PORT; del_cache_key VLESS_TLS_UUID
            set_cache_key REALITY_PORT "$port"
            set_cache_key REALITY_UUID "$uuid"
            set_cache_key REALITY_PK "$REALITY_PK"
            set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"
            set_cache_key REALITY_SNI "$REALITY_SNI"
            info "已切换：VLESS TLS → VLESS Reality（端口 $port，UUID 不变）"
            ;;
        anytls-tls)
            ensure_cert || { return 1; }
            port=$(tag_port anytls-in)
            user=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].name // empty' "$CONFIG_PATH")
            psk=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg user "$user" --arg psk "$psk" \
                '{type:"anytls",tag:"anytls-tls-in",listen:"::",listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:[],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="anytls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_ANYTLS=false; ENABLE_ANYTLS_TLS=true
            del_cache_key ANYTLS_PORT; del_cache_key ANYTLS_USER; del_cache_key ANYTLS_PSK
            # Reality 密钥对保留在缓存里，之后切回 Reality 时复用
            set_cache_key ANYTLS_TLS_PORT "$port"
            set_cache_key ANYTLS_TLS_USER "$user"
            set_cache_key ANYTLS_TLS_PSK "$psk"
            info "已切换：AnyTLS Reality → AnyTLS TLS（端口 $port，账号密码不变）"
            ;;
        anytls-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port anytls-tls-in)
            user=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].name // empty' "$CONFIG_PATH")
            psk=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg user "$user" --arg psk "$psk" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"anytls",tag:"anytls-in",listen:"::",listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:[],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="anytls-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_ANYTLS_TLS=false; ENABLE_ANYTLS=true
            del_cache_key ANYTLS_TLS_PORT; del_cache_key ANYTLS_TLS_USER; del_cache_key ANYTLS_TLS_PSK
            set_cache_key ANYTLS_PORT "$port"
            set_cache_key ANYTLS_USER "$user"
            set_cache_key ANYTLS_PSK "$psk"
            set_cache_key REALITY_PK "$REALITY_PK"
            set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"
            set_cache_key REALITY_SNI "$REALITY_SNI"
            info "已切换：AnyTLS TLS → AnyTLS Reality（端口 $port，账号密码不变）"
            ;;
        hy2-obfs)
            if [ "${HY2_OBFS:-none}" = "salamander" ]; then
                jq '(.inbounds[] | select(.tag=="hy2-in")) |= del(.obfs)' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                    || { err "切换失败"; return 1; }
                mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
                set_cache_key HY2_OBFS "none"
                set_cache_key HY2_OBFS_PSK ""
                info "已切换：HY2 去掉 salamander 混淆"
            else
                obfs_psk=$(rand_pass)
                jq --arg obfs_psk "$obfs_psk" '(.inbounds[] | select(.tag=="hy2-in")) |= . + {obfs:{type:"salamander",password:$obfs_psk}}' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                    || { err "切换失败"; return 1; }
                mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
                set_cache_key HY2_OBFS "salamander"
                set_cache_key HY2_OBFS_PSK "$obfs_psk"
                info "已切换：HY2 加上 salamander 混淆"
            fi
            ;;
        tuic-cc)
            echo "TUIC 拥塞控制：1) bbr 2) cubic 3) new_reno（当前 ${TUIC_CC:-bbr}）[默认1]:"
            read -r m
            case "${m:-1}" in
                1) cc="bbr" ;;
                2) cc="cubic" ;;
                3) cc="new_reno" ;;
                *) cc="bbr" ;;
            esac
            jq --arg cc "$cc" '(.inbounds[] | select(.tag=="tuic-in")) |= .congestion_control = $cc' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            set_cache_key TUIC_CC "$cc"
            info "已切换：TUIC 拥塞控制 → $cc"
            ;;
        ss-method)
            echo "SS 加密方式：1) 2022-blake3-aes-128-gcm 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305（当前 ${SS_METHOD}）[默认1]:"
            read -r m
            case "${m:-1}" in
                1) method="2022-blake3-aes-128-gcm" ;;
                2) method="2022-blake3-aes-256-gcm" ;;
                3) method="aes-128-gcm" ;;
                4) method="aes-256-gcm" ;;
                5) method="chacha20-ietf-poly1305" ;;
                *) method="2022-blake3-aes-128-gcm" ;;
            esac
            psk=$(ss_psk_for_method "$method")
            jq --arg method "$method" --arg psk "$psk" '(.inbounds[] | select(.tag=="ss-in")) |= (.method = $method | .password = $psk)' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            set_cache_key SS_METHOD "$method"
            set_cache_key SS_PSK "$psk"
            info "已切换：SS 加密方式 → $method（密码已重新生成，客户端需用新链接）"
            ;;
        trojan-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port trojan-tls-in)
            psk=$(jq -r '.inbounds[] | select(.tag=="trojan-tls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg psk "$psk" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"trojan",tag:"trojan-reality-in",listen:"::",listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="trojan-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_TROJAN_TLS=false; ENABLE_TROJAN_REALITY=true
            del_cache_key TROJAN_TLS_PORT; del_cache_key TROJAN_TLS_PSK
            set_cache_key TROJAN_REALITY_PORT "$port"; set_cache_key TROJAN_REALITY_PSK "$psk"
            set_cache_key REALITY_PK "$REALITY_PK"; set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"; set_cache_key REALITY_SNI "$REALITY_SNI"
            info "已切换：Trojan TLS → Trojan Reality（端口 $port，密码不变）"
            ;;
        trojan-tls)
            ensure_cert || { return 1; }
            port=$(tag_port trojan-reality-in)
            psk=$(jq -r '.inbounds[] | select(.tag=="trojan-reality-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg psk "$psk" \
                '{type:"trojan",tag:"trojan-tls-in",listen:"::",listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="trojan-reality-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_TROJAN_REALITY=false; ENABLE_TROJAN_TLS=true
            del_cache_key TROJAN_REALITY_PORT; del_cache_key TROJAN_REALITY_PSK
            set_cache_key TROJAN_TLS_PORT "$port"; set_cache_key TROJAN_TLS_PSK "$psk"
            info "已切换：Trojan Reality → Trojan TLS（端口 $port，密码不变）"
            ;;
        vmess-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port vmess-ws-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vmess-ws-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"vmess",tag:"vmess-reality-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,alterId:0}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vmess-ws-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VMESS_WS=false; ENABLE_VMESS_REALITY=true
            del_cache_key VMESS_WS_PORT; del_cache_key VMESS_WS_UUID
            set_cache_key VMESS_REALITY_PORT "$port"; set_cache_key VMESS_REALITY_UUID "$uuid"
            set_cache_key REALITY_PK "$REALITY_PK"; set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"; set_cache_key REALITY_SNI "$REALITY_SNI"
            info "已切换：VMess WS+TLS → VMess Reality（端口 $port，UUID 不变）"
            ;;
        vmess-ws)
            ensure_cert || { return 1; }
            port=$(tag_port vmess-reality-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vmess-reality-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            echo "VMess WS 路径（回车默认 /vmess）:"
            read -r wspath; wspath="${wspath:-/vmess}"
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg path "$wspath" \
                '{type:"vmess",tag:"vmess-ws-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,alterId:0}],transport:{type:"ws",path:$path},tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vmess-reality-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "切换失败"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VMESS_REALITY=false; ENABLE_VMESS_WS=true
            del_cache_key VMESS_REALITY_PORT; del_cache_key VMESS_REALITY_UUID
            set_cache_key VMESS_WS_PORT "$port"; set_cache_key VMESS_WS_UUID "$uuid"; set_cache_key VMESS_WS_PATH "$wspath"
            info "已切换：VMess Reality → VMess WS+TLS（端口 $port，UUID 不变）"
            ;;
        *)
            err "未知切换目标: $target"
            return 1
            ;;
    esac
    commit_panel
    info "✅ 切换完成。"
}
# 生成线路机脚本
action_generate_relay() {
    read_config || return 1

    # 检查是否启用了SS
    if [ "${ENABLE_SS:-false}" != "true" ]; then
        warn "未检测到 SS 协议,需要先部署 SS 作为入站"
        read -p "是否现在部署 SS 协议?(y/N): " deploy_ss
        if [[ "$deploy_ss" =~ ^[Yy]$ ]]; then
            info "开始部署 SS 协议..."
            begin_change
            SS_PORT=$(ask_port SS)
            SS_PSK=$(ss_psk_for_method aes-128-gcm)
            # 添加 SS inbound
            jq --argjson port "$SS_PORT" --arg psk "$SS_PSK" '
            .inbounds += [{
              "type": "shadowsocks",
              "listen": "::",
              "listen_port": $port,
              "method": "aes-128-gcm",
              "password": $psk,
              "tag": "ss-in"
            }]
            ' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" && mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            commit_panel
            read_config
        else
            err "取消生成线路机脚本"
            return 1
        fi
    fi

    # 线路机模板使用 CUSTOM_IP（若设置）或当前公共 IP
    if [ -n "${CUSTOM_IP:-}" ]; then
        INBOUND_IP="${CUSTOM_IP}"
    else
        INBOUND_IP="$(get_public_ip)"
    fi

    PUBLIC_IP="$INBOUND_IP"
    RELAY_SCRIPT=$(mktemp /root/relay-install.XXXXXXXX.sh)
    local payload
    payload=$(jq -cn --arg server "$INBOUND_IP" --argjson port "$SS_PORT" --arg method "$SS_METHOD" \
        --arg password "$SS_PSK" --arg sni "${REALITY_SNI:-addons.mozilla.org}" \
        '{server:$server,server_port:$port,method:$method,password:$password,sni:$sni}' | base64 | tr -d '\r\n')
    cat > "$RELAY_SCRIPT" <<'RELAY_EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077
info() { printf '[Candies-INFO] %s\n' "$*" >&2; }
warn() { printf '[Candies-WARN] %s\n' "$*" >&2; }
err()  { printf '[Candies-ERR] %s\n' "$*" >&2; }
NONINTERACTIVE="${NONINTERACTIVE:-0}"
ALLOW_INSECURE="${ALLOW_INSECURE:-0}"
TLS_SNI="${TLS_SNI:-www.bing.com}"
SHOW_SECRETS="${SHOW_SECRETS:-0}"
if [[ -x /usr/local/bin/sing-box ]]; then export PATH="/usr/local/bin:$PATH"; fi
# 凭据文件权限收紧（目录 700、文件 600），已有安装也一并修正
secure_perms() {
    mkdir -p /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box /etc/sing-box/certs 2>/dev/null || true
    chmod 700 /etc/sing-box/.removed 2>/dev/null || true
    chmod 600 /etc/sing-box/config.json /etc/sing-box/config.json.bak \
        /etc/sing-box/.config_cache /etc/sing-box/.protocols \
        /etc/sing-box/.reality_pub /etc/sing-box/.reality_sid \
        /etc/sing-box/uris.txt /etc/sing-box/wireguard-client.conf \
        /etc/sing-box/.removed/*.json \
        /etc/sing-box/certs/privkey.pem /etc/sing-box/certs/fullchain.pem 2>/dev/null || true
}

# sing-box 版本锁定（可用 SINGBOX_VERSION=x.y.z 覆盖，=latest 不锁定）
SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.10}"

# 防并发：同一时间只允许一个安装器/面板实例改配置
acquire_lock() {
    if command -v flock >/dev/null 2>&1; then
        exec 9>/run/candies-sb.lock
        if ! flock -n 9; then
            err "已有另一个安装器/面板实例在运行，请等它结束"
            exit 1
        fi
    fi
}
# 多代备份：.bak 供回滚 + 时间戳份保留最近 5 份
backup_config() {
    [ -f /etc/sing-box/config.json ] || return 0
    cp -a /etc/sing-box/config.json /etc/sing-box/config.json.bak
    cp -a /etc/sing-box/config.json "/etc/sing-box/config.json.bak.$(date +%Y%m%d%H%M%S).$BASHPID"
    { ls -t /etc/sing-box/config.json.bak.20* 2>/dev/null || true; } | tail -n +6 | while builtin read -r f; do rm -f "$f"; done || true
}
# 工具函数
# 生成随机端口
rand_port() {
    local port
    port=$(shuf -i 10000-60000 -n 1 2>/dev/null) || port=$((((RANDOM << 15) | RANDOM) % 50001 + 10000))
    echo "$port"
}

# 生成随机密码
rand_pass() {
    local bytes="${1:-16}" pass
    pass=$(openssl rand -base64 "$bytes" 2>/dev/null | tr -d '\n\r') || pass=$(head -c "$bytes" /dev/urandom | base64 2>/dev/null | tr -d '\n\r')
    [[ -n "$pass" ]] || return 1
    printf '%s\n' "$pass"
}

# SS 2022 版密钥长度必须与加密方式匹配：aes-128=16字节，aes-256/chacha=32字节
ss_psk_for_method() {
    case "$1" in
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) rand_pass 32 ;;
        *) rand_pass 16 ;;
    esac
}


# Linux 全发行版识别（安装器/面板/线路机共用同一套逻辑）
detect_os() {
    local osr="${OS_RELEASE_FILE:-/etc/os-release}" k v
    OS_ID=""; OS_ID_LIKE=""; OS_VERSION=""; OS_PRETTY=""; OS_NAME=""
    if [ -f "$osr" ]; then
        while IFS='=' read -r k v; do
            v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
            case "$k" in
                ID) OS_ID="$v" ;;
                ID_LIKE) OS_ID_LIKE="$v" ;;
                VERSION_ID) OS_VERSION="$v" ;;
                PRETTY_NAME) OS_PRETTY="$v" ;;
                NAME) OS_NAME="$v" ;;
            esac
        done < "$osr"
    fi
    OS_ID=$(echo "$OS_ID" | tr 'A-Z' 'a-z')
    OS_ID_LIKE=$(echo "$OS_ID_LIKE" | tr 'A-Z' 'a-z')
    [ -n "$OS_NAME" ] || OS_NAME="${OS_PRETTY:-$OS_ID}"
    [ -n "$OS_NAME" ] || OS_NAME="Unknown Linux"

    # 归族 + 包管理器：先认 ID，再按 ID_LIKE，最后按命令存在性兜底
    OS="unknown"; PKG_MGR="unknown"
    case "$OS_ID" in
        ubuntu|debian|linuxmint|armbian|raspbian|kali|deepin|pop|elementary|mx|antix|devuan)
            OS="debian"; PKG_MGR="apt" ;;
        centos|rhel|rocky|almalinux|fedora|openeuler|ol|amzn|eurolinux|cloudlinux)
            OS="redhat"; PKG_MGR="dnf" ;;
        arch|manjaro|endeavouros|garuda|artix|archarm|arcolinux|cachyos)
            OS="arch"; PKG_MGR="pacman" ;;
        alpine|postmarketos) OS="alpine"; PKG_MGR="apk" ;;
        opensuse-leap|opensuse-tumbleweed|opensuse|sles|sled|suse) OS="suse"; PKG_MGR="zypper" ;;
        openwrt|immortalwrt) OS="openwrt"; PKG_MGR="opkg" ;;
        nixos) OS="nixos"; PKG_MGR="nix" ;;
        void) OS="void"; PKG_MGR="xbps" ;;
        gentoo|funtoo|calculate) OS="gentoo"; PKG_MGR="emerge" ;;
        slackware) OS="slackware"; PKG_MGR="unknown" ;;
    esac
    if [ "$PKG_MGR" = "unknown" ] && [ -n "$OS_ID_LIKE" ]; then
        case " $OS_ID_LIKE " in
            *" debian "*|*" ubuntu "*) OS="debian"; PKG_MGR="apt" ;;
            *" rhel "*|*" fedora "*|*" centos "*) OS="redhat"; PKG_MGR="dnf" ;;
            *" arch "*) OS="arch"; PKG_MGR="pacman" ;;
            *" suse "*) OS="suse"; PKG_MGR="zypper" ;;
            *" alpine "*) OS="alpine"; PKG_MGR="apk" ;;
            *" openwrt "*) OS="openwrt"; PKG_MGR="opkg" ;;
            *" gentoo "*) OS="gentoo"; PKG_MGR="emerge" ;;
            *" slackware "*) OS="slackware" ;;
        esac
    fi
    if [ "$PKG_MGR" = "unknown" ] && [ "$OS" = "unknown" ]; then
        if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"; [ "$OS" = "unknown" ] && OS="debian"
        elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"; [ "$OS" = "unknown" ] && OS="redhat"
        elif command -v pacman >/dev/null 2>&1; then PKG_MGR="pacman"; [ "$OS" = "unknown" ] && OS="arch"
        elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"; [ "$OS" = "unknown" ] && OS="alpine"
        elif command -v zypper >/dev/null 2>&1; then PKG_MGR="zypper"; [ "$OS" = "unknown" ] && OS="suse"
        elif command -v opkg >/dev/null 2>&1; then PKG_MGR="opkg"; [ "$OS" = "unknown" ] && OS="openwrt"
        elif command -v xbps-install >/dev/null 2>&1; then PKG_MGR="xbps"; [ "$OS" = "unknown" ] && OS="void"
        elif command -v emerge >/dev/null 2>&1; then PKG_MGR="emerge"; [ "$OS" = "unknown" ] && OS="gentoo"
        elif command -v nix-env >/dev/null 2>&1; then PKG_MGR="nix"; [ "$OS" = "unknown" ] && OS="nixos"
        fi
    fi
    # 老红帽系只有 yum 没有 dnf
    if [ "$PKG_MGR" = "dnf" ] && ! command -v dnf >/dev/null 2>&1 && command -v yum >/dev/null 2>&1; then
        PKG_MGR="yum"
    fi

    # 架构 → sing-box 发布包架构
    ARCH=$(uname -m 2>/dev/null || echo unknown)
    case "$ARCH" in
        x86_64|amd64) SB_ARCH="amd64" ;;
        aarch64|arm64) SB_ARCH="arm64" ;;
        armv7l|armv7|armhf) SB_ARCH="armv7" ;;
        armv6l|armv6) SB_ARCH="armv6" ;;
        i386|i686|x86) SB_ARCH="386" ;;
        riscv64) SB_ARCH="riscv64" ;;
        loongarch64|loong64) SB_ARCH="loong64" ;;
        mips64) SB_ARCH="mips64" ;;
        mips) SB_ARCH="mips" ;;
        s390x) SB_ARCH="s390x" ;;
        ppc64le) SB_ARCH="ppc64le" ;;
        *) SB_ARCH="$ARCH" ;;
    esac

    # libc：musl 系统选 -musl 包
    LIBC="glibc"
    if [ "$OS" = "alpine" ] || [ "$OS" = "openwrt" ] || ldd --version 2>&1 | grep -qi musl || ls /lib/ld-musl-* >/dev/null 2>&1; then
        LIBC="musl"
    fi

    # init 系统：发行版强提示优先，其次看 PID 1 与标志文件
    if [ -n "${INIT_SYS_OVERRIDE:-}" ]; then
        INIT_SYS="$INIT_SYS_OVERRIDE"
    elif [ "$OS" = "openwrt" ]; then
        INIT_SYS="procd"
    elif [ "$OS" = "void" ]; then
        INIT_SYS="runit"
    elif [ "$OS" = "alpine" ]; then
        INIT_SYS="openrc"
    else
        local pid1=""
        pid1=$(cat /proc/1/comm 2>/dev/null || true)
        if [ -d /run/systemd/system ] || [ "$pid1" = "systemd" ]; then
            INIT_SYS="systemd"
        elif [ "$pid1" = "openrc-init" ] || { command -v rc-service >/dev/null 2>&1 && [ -d /run/openrc ]; }; then
            INIT_SYS="openrc"
        elif [ "$OS" = "alpine" ] || [ "$OS" = "gentoo" ]; then
            INIT_SYS="openrc"
        elif [ -d /etc/sv ] && command -v sv >/dev/null 2>&1; then
            INIT_SYS="runit"
        elif [ -d /etc/init.d ]; then
            INIT_SYS="sysv"
        else
            INIT_SYS="unknown"
        fi
    fi
    export OS OS_ID OS_ID_LIKE OS_NAME OS_VERSION OS_PRETTY PKG_MGR INIT_SYS ARCH SB_ARCH LIBC
}

# 一行系统摘要：系统名+版本+架构+包管理器+init
os_summary() {
    echo "${OS_PRETTY:-$OS_NAME} | 内核架构 $ARCH | 包管理器 $PKG_MGR | init $INIT_SYS | libc $LIBC"
}

# 按包管理器安装依赖 curl ca-certificates openssl jq bash（及 ss 工具）
install_deps_by_pkg() {
    case "$PKG_MGR" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y && apt-get install -y curl ca-certificates openssl jq iproute2 ;;
        dnf) dnf install -y curl ca-certificates openssl jq iproute ;;
        yum) yum install -y curl ca-certificates openssl jq iproute ;;
        pacman) pacman -Sy --noconfirm --needed curl ca-certificates openssl jq iproute2 ;;
        apk) apk update && apk add --no-cache bash curl ca-certificates openssl openrc jq iproute2 ;;
        zypper) zypper --non-interactive refresh && zypper --non-interactive install curl ca-certificates openssl jq iproute2 ;;
        opkg)
            opkg update && opkg install curl ca-certificates openssl-util jq bash ip-full ;;
        xbps) xbps-install -Sy curl ca-certificates openssl jq iproute2 ;;
        emerge) emerge --ask=n net-misc/curl app-misc/ca-certificates dev-libs/openssl app-misc/jq sys-apps/iproute2 ;;
        nix)
            warn "NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box"
            warn "脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）"
            return 0 ;;
        *)
            warn "未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash"
            return 0 ;;
    esac
}

# 服务控制分发（systemd/OpenRC/procd/runit/SysV）
svc_ctl() {
    local action="$1"
    case "$INIT_SYS" in
        systemd)
            if [ "$action" = "status" ]; then systemctl status sing-box --no-pager; else systemctl "$action" sing-box; fi ;;
        openrc) rc-service sing-box "$action" ;;
        procd)
            case "$action" in
                start|stop|restart|reload) /etc/init.d/sing-box "$action" ;;
                status) /etc/init.d/sing-box status 2>/dev/null || ubus call service list '{"name":"sing-box"}' 2>/dev/null | jq -e 'any(.[]["instances"][]?; .running==true)' ;;
                enable) /etc/init.d/sing-box enable ;;
                disable) /etc/init.d/sing-box disable ;;
            esac ;;
        runit)
            case "$action" in
                start) sv up sing-box ;;
                stop) sv down sing-box ;;
                restart) sv restart sing-box ;;
                status) sv status sing-box | grep "^run:" ;;
                enable) ln -sf /etc/sv/sing-box /var/service/sing-box 2>/dev/null || ln -sf /etc/sv/sing-box /etc/runit/runsvdir/default/sing-box ;;
                disable) rm -f /var/service/sing-box /etc/runit/runsvdir/default/sing-box ;;
            esac ;;
        sysv|*)
            if [ -x /etc/init.d/sing-box ]; then /etc/init.d/sing-box "$action"
            elif command -v service >/dev/null 2>&1; then service sing-box "$action"
            else err "未知 init 系统，无法 $action sing-box"; return 1; fi ;;
    esac
}

# 按 init 写服务文件并启用+重启；$1=sing-box 二进制路径
setup_service_by_init() {
    local bin="${1:-$(command -v sing-box || echo /usr/local/bin/sing-box)}"
    case "$INIT_SYS" in
        systemd)
            cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Proxy Server
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/sing-box
ExecStart=$bin run -c /etc/sing-box/config.json
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/etc/sing-box /var/log
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
LockPersonality=true
RestrictRealtime=true

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
            systemctl enable sing-box >/dev/null 2>&1 || true
            systemctl restart sing-box ;;
        openrc)
            cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="Sing-box Proxy Server"
command="$bin"
command_args="run -c /etc/sing-box/config.json"
pidfile="/run/\${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() {
    need net
    after firewall
}
start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
EOF
            chmod +x /etc/init.d/sing-box
            rc-update add sing-box default >/dev/null 2>&1 || true
            rc-service sing-box restart ;;
        procd)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh /etc/rc.common
START=99
STOP=10
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command $bin run -c /etc/sing-box/config.json
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param limits nofile="1048576"
    procd_close_instance
}
service_triggers() {
    procd_add_reload_trigger "sing-box"
}
EOF
            chmod +x /etc/init.d/sing-box
            /etc/init.d/sing-box enable
            /etc/init.d/sing-box restart ;;
        runit)
            mkdir -p /etc/sv/sing-box/log
            cat > /etc/sv/sing-box/run <<EOF
#!/bin/sh
exec 2>&1
exec $bin run -c /etc/sing-box/config.json
EOF
            cat > /etc/sv/sing-box/log/run <<'EOF'
#!/bin/sh
exec svlogd -tt /var/log/sing-box
EOF
            chmod +x /etc/sv/sing-box/run /etc/sv/sing-box/log/run
            mkdir -p /var/log/sing-box
            svc_ctl enable
            sleep 2
            sv restart sing-box 2>/dev/null || sv up sing-box ;;
        sysv|*)
            cat > /etc/init.d/sing-box <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          sing-box
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Sing-box Proxy Server
### END INIT INFO
BIN="$bin"
CONF="/etc/sing-box/config.json"
PIDFILE="/var/run/sing-box.pid"
case "\$1" in
    start)
        echo "Starting sing-box..."
        nohup "\$BIN" run -c "\$CONF" >>/var/log/sing-box.log 2>>/var/log/sing-box.err 9>&- &
        echo \$! > "\$PIDFILE" ;;
    stop)
        [ -f "\$PIDFILE" ] && kill "\$(cat \$PIDFILE)" 2>/dev/null; rm -f "\$PIDFILE" ;;
    restart) "\$0" stop; sleep 1; "\$0" start ;;
    status)
        if [ -f "\$PIDFILE" ] && kill -0 "\$(cat \$PIDFILE)" 2>/dev/null; then echo "sing-box running"; else echo "sing-box not running"; exit 3; fi ;;
    *) echo "Usage: \$0 {start|stop|restart|status}"; exit 1 ;;
esac
EOF
            chmod +x /etc/init.d/sing-box
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d sing-box defaults >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --add sing-box 2>/dev/null || true; fi
            /etc/init.d/sing-box restart ;;
    esac
}

# 按 init+包管理器卸载清理（不删配置目录，由调用方处理）
uninstall_service_and_pkg() {
    svc_ctl stop 2>/dev/null || true
    case "$INIT_SYS" in
        systemd)
            systemctl disable sing-box >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload >/dev/null 2>&1 || true ;;
        openrc)
            rc-update del sing-box default 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        procd)
            /etc/init.d/sing-box disable 2>/dev/null || true
            rm -f /etc/init.d/sing-box ;;
        runit)
            svc_ctl disable 2>/dev/null || true
            rm -rf /etc/sv/sing-box ;;
        sysv|*)
            if command -v update-rc.d >/dev/null 2>&1; then update-rc.d -f sing-box remove >/dev/null 2>&1 || true
            elif command -v chkconfig >/dev/null 2>&1; then chkconfig --del sing-box 2>/dev/null || true; fi
            rm -f /etc/init.d/sing-box ;;
    esac
}
# Only prompt reads use defaults. File parsing always calls Bash's own read.
prompt() {
    if [[ "$NONINTERACTIVE" == 1 ]]; then
        printf -v "${!#}" '%s' ""
    else
        builtin read -r "$@"
    fi
}

valid_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }

valid_port_range() {
    local first=${1%-*} last=${1#*-}
    valid_port "$first" && valid_port "$last" && (( first <= last )) && [[ "$1" == "$first-$last" ]]
}

port_available() {
    local p=$1 sockets
    valid_port "$p" || return 1
    if [[ -s "$TX/ports" ]] && grep -Fxq "$p" "$TX/ports"; then return 1; fi
    if [[ -s "$CONFIG_PATH" ]]; then
        jq -e --argjson p "$p" 'all((.inbounds[]?,.endpoints[]?); .listen_port != $p)' \
            "$CONFIG_PATH" >/dev/null || return 1
    fi
    sockets=$(ss -H -tuln) || return 1
    awk -v p="$p" '$5 ~ (":" p "$") {used=1} END {exit used}' <<< "$sockets"
}

ask_port() {
    local name="$1" value="${2:-}" default="${3:-}" attempt
    while :; do
        if [[ -z "$value" ]]; then
            prompt -p "请输入 $name 端口（默认 ${default:-随机}）: " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "找不到可用端口，请检查 ss"; return 1; }
        elif ! port_available "$value"; then
            warn "端口 $value 无效或已被占用"
            [[ "$NONINTERACTIVE" != 1 && -z "${2:-}" ]] || return 1
            value=""
            continue
        fi
        printf '%s\n' "$value" >> "$TX/ports" || return 1
        printf '%s\n' "$value"
        return 0
    done
}

valid_ip() {
    local addr=$1 part count=0 compressed=0
    local -a parts
    [[ -n "$addr" && "$addr" != *[!a-fA-F0-9.:]* ]] || return 1
    if [[ "$addr" != *:* ]]; then
        [[ "$addr" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
        IFS=. builtin read -ra parts <<< "$addr"
        for part in "${parts[@]}"; do
            [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$part <= 255 )) || return 1
        done
        return 0
    fi
    if [[ "$addr" == *.* ]]; then
        valid_ip "${addr##*:}" || return 1
        addr="${addr%:*}:0:0"
    fi
    [[ "$addr" != *:::* && "$addr" != *::*::* && "$addr" != :[!:]* && "$addr" != *[!:]: ]] || return 1
    [[ "$addr" != *::* ]] || compressed=1
    IFS=: builtin read -ra parts <<< "$addr"
    for part in "${parts[@]}"; do
        [[ -n "$part" ]] || continue
        [[ "$part" =~ ^[a-fA-F0-9]{1,4}$ ]] || return 1
        count=$((count+1))
    done
    (( (compressed && count < 8) || (!compressed && count == 8) ))
}

valid_domain() {
    local label
    local -a labels
    [[ ${#1} -le 253 && "$1" =~ ^[a-zA-Z0-9.-]+$ && "$1" != *..* && "$1" != .* && "$1" != *. && ! "$1" =~ ^[0-9.]+$ ]] || return 1
    IFS=. builtin read -ra labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" != -* && "$label" != *- ]] || return 1
    done
}

ask_listen_addr() {
    local input
    while :; do
        prompt -p "监听地址（默认 ::）: " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "请输入有效的 IPv4 或 IPv6 地址"
    done
}

url_encode() { jq -nr --arg text "$1" '$text | @uri'; }

rand_uuid() {
    local u
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        u=$(openssl rand -hex 16) || return 1
        [[ "$u" =~ ^[a-f0-9]{32}$ ]] || return 1
        printf '%s-%s-4%s-%x%s-%s\n' "${u:0:8}" "${u:8:4}" "${u:13:3}" \
            "$(( (16#${u:16:1} & 3) | 8 ))" "${u:17:3}" "${u:20}"
    fi
}

verify_cert() {
    local crt="$1" key="$2" domain="$3" pub priv
    [[ -f "$crt" && -f "$key" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null || return 1
    openssl x509 -in "$crt" -noout -checkhost "$domain" | grep -q 'does match' || return 1
    pub=$(openssl x509 -in "$crt" -noout -pubkey) || return 1
    priv=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
    [[ -n "$pub" && "$pub" == "$priv" ]] || return 1
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "证书将在 30 天内过期"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "无效的 TLS_SNI"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "提供的证书与私钥或域名不匹配"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "证书无效、过期或私钥不匹配，请更换证书"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "兼容模式将关闭部分链接的证书验证，请仅在可信环境使用"
    else
        info "默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names)

use_state() {
    STATE="$1"
    CONFIG_PATH="$STATE/config.json"
    CACHE_FILE="$STATE/.config_cache"
    PROTOCOL_FILE="$STATE/.protocols"
    REMOVED_DIR="$STATE/.removed"
}

use_state "$LIVE"

service_path() {
    case "$INIT_SYS" in
        systemd) echo /etc/systemd/system/sing-box.service ;;
        runit) echo /etc/sv/sing-box/run ;;
        *) echo /etc/init.d/sing-box ;;
    esac
}

copy_state() {
    local src=$1 dst=$2 name
    mkdir -p "$dst" || return 1
    chmod 700 "$dst" || return 1
    for name in "${MANAGED[@]}"; do
        [[ -e "$src/$name" ]] || continue
        cp -a "$src/$name" "$dst/" || return 1
    done
    # Never follow links from an imported snapshot while editing as root.
    [[ -z "$(find "$dst" ! -type f ! -type d -print -quit)" ]] ||
        { err "配置中含链接或特殊文件，已停止"; return 1; }
}

# Keep each file replacement on the same filesystem. Publish config.json last.
publish_state() {
    local src=$1 name
    for name in "${MANAGED[@]:1}" config.json; do
        if [[ -d "$LIVE/$name" ]]; then
            mv "$LIVE/$name" "$src/.previous-$name" || return 1
        fi
        if [[ -e "$src/$name" ]]; then
            mv -f "$src/$name" "$LIVE/$name" || return 1
        elif [[ -f "$LIVE/$name" ]]; then
            rm -f "$LIVE/$name" || return 1
        fi
    done
}

begin_change() {
    [[ -z "$TX" ]] || { err "已有配置变更"; return 1; }
    mkdir -p "$LIVE"
    chmod 700 "$LIVE"
    TX=$(mktemp -d "$LIVE/.change.XXXXXXXX")
    APPLYING=0
    RESTARTED=0
    REPLACING=0
    UNIT_CHANGED=0
    WAS_RUNNING=0
    SERVICE_PATH=$(service_path)
    trap 'finish_change "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if svc_ctl status >/dev/null 2>&1; then WAS_RUNNING=1; fi
    copy_state "$LIVE" "$TX/old"
    if [[ ! -e "$TX/old/.node_names" && -f /root/node_names.txt ]]; then
        cp /root/node_names.txt "$TX/old/.node_names"
    fi
    copy_state "$TX/old" "$TX/new"
    use_state "$TX/new"
}

restore_file() {
    local old=$1 path=$2 tmp
    if [[ -e "$old" ]]; then
        tmp=$(mktemp "$path.restore.XXXXXXXX") || return 1
        cp -p "$old" "$tmp" && mv -f "$tmp" "$path"
    else
        rm -f "$path"
    fi
}

finish_change() {
    local rc=$1 failed=0
    trap - EXIT INT TERM HUP
    set +e
    use_state "$LIVE"
    if (( RESTARTED )); then svc_ctl stop >/dev/null 2>&1; fi
    if (( APPLYING )); then publish_state "$TX/old" || failed=1; fi
    if (( REPLACING )); then restore_file "$TX/binary" "$BIN" || failed=1; fi
    if (( UNIT_CHANGED )); then
        restore_file "$TX/unit" "$SERVICE_PATH" || failed=1
        if [[ "$INIT_SYS" == systemd ]]; then
            systemctl daemon-reload || failed=1
            if [[ ! -f "$TX/unit" ]]; then systemctl disable sing-box >/dev/null 2>&1; fi
        fi
    fi
    if (( RESTARTED && WAS_RUNNING )); then
        svc_ctl restart && wait_healthy || failed=1
    fi
    if (( failed )); then
        err "恢复未完成，请检查服务和 $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "变更已撤销，已恢复原状态"; fi
    rm -rf -- "$TX"
    exit "$rc"
}

end_change() {
    trap - EXIT INT TERM HUP
    use_state "$LIVE"
    rm -rf -- "$TX"
    TX=""
}

validate_candidate() {
    local binary=$1
    jq -e 'type=="object" and ([.inbounds[]?,.endpoints[]?] |
        map(.listen_port | select(. != null)) | all(type=="number" and .==floor and .>=1 and .<=65535))' \
        "$CONFIG_PATH" >/dev/null || { err "无效的配置或端口"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "配置检查失败"; return 1; }
}

health_sample() {
    local sockets proto port pid="" process='"sing-box"'
    if [[ "$INIT_SYS" == systemd ]]; then
        systemctl is-active --quiet sing-box || return 1
        pid=$(systemctl show sing-box -p MainPID --value) || return 1
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
        process="pid=$pid,"
    else
        svc_ctl status >/dev/null 2>&1 || return 1
    fi
    sockets=$(ss -H -tulnp 2>/dev/null) || return 1
    while read -r proto port; do
        [[ -n "$port" ]] || continue
        awk -v p="$port" -v net="$proto" -v proc="$process" '
          $1==net && $5 ~ (":" p "$") && index($0,proc) {seen=1}
          END {exit !seen}' <<< "$sockets" || return 1
    done <<< "$EXPECTED_PORTS"
}

wait_healthy() {
    local EXPECTED_PORTS i good=0
    EXPECTED_PORTS=$(jq -r '(.inbounds[]?, .endpoints[]?) | select(.listen_port) |
        .listen_port as $port |
        (if .network=="udp" or (.type|IN("hysteria2","tuic","wireguard","hysteria")) then "udp"
         elif .type=="shadowsocks" and (.network//"")=="" then "tcp","udp"
         else "tcp" end) + " " + ($port|tostring)' "$LIVE/config.json") || return 1
    for ((i=0; i<15; i++)); do
        if health_sample; then
            good=$((good+1))
            if (( good >= 2 )); then return 0; fi
        else
            good=0
        fi
        sleep 1
    done
    err "服务或监听端口检查失败，请检查 ss -tulnp 和服务日志"
    return 1
}

apply_change() {
    local mode=$1 binary
    binary=$(command -v sing-box)
    if [[ "$mode" != restore && -f "$STATE/certs/fullchain.pem" && "$TLS_SNI" != www.bing.com ]]; then
        valid_domain "$TLS_SNI"
        jq --arg sni "$TLS_SNI" --arg cert "$LIVE/certs/fullchain.pem" '
            (.inbounds[]?.tls | objects | select(.certificate_path==$cert and .server_name=="www.bing.com") | .server_name) = $sni' \
            "$CONFIG_PATH" > "$TX/tls.json"
        mv "$TX/tls.json" "$CONFIG_PATH"
    fi
    validate_candidate "$binary"
    if [[ -s "$LIVE/config.json" ]]; then backup_config; fi
    APPLYING=1
    publish_state "$STATE"
    use_state "$LIVE"
    secure_perms
    RESTARTED=1
    if [[ "$mode" == install ]]; then
        if [[ -e "$SERVICE_PATH" ]]; then cp -p "$SERVICE_PATH" "$TX/unit"; fi
        UNIT_CHANGED=1
        setup_service_by_init "$binary"
    else
        svc_ctl restart
    fi
    wait_healthy
    if (( REPLACING )); then sha256sum "$BIN" > "$LIVE/.managed-bin"; fi
    end_change
    info "配置已生效，服务及监听端口检查通过"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "缺少可信 SHA-256 摘要"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "下载文件 SHA-256 不匹配"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "版本格式无效"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "无法读取发布信息"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "找不到发布包或摘要 $archive"; return 1; }
    info "下载并验证 $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "版本不匹配"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "拒绝覆盖符号链接 $BIN"; return 1; fi
    if [[ -f "$BIN" ]]; then cp -p "$BIN" "$TX/binary"; fi
    temp=$(mktemp "$BIN.new.XXXXXXXX")
    if ! cp "$candidate" "$temp" || ! chmod 755 "$temp" || ! mv -f "$temp" "$BIN"; then
        rm -f "$temp"
        return 1
    fi
    REPLACING=1
    export PATH="/usr/local/bin:$PATH"
    hash -r
    [[ "$(command -v sing-box)" == "$BIN" && "$(binary_version "$BIN")" == "$version" ]] ||
        { err "安装路径或版本验证失败"; return 1; }
    info "已验证 $BIN $version"
}
get_public_ip() {
    local ip=""
    for url in \
        "https://api.ipify.org" \
        "https://ipinfo.io/ip" \
        "https://ifconfig.me" \
        "https://icanhazip.com" \
        "https://ipecho.net/plain"; do
        ip=$(curl -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$ip" ] && valid_ip "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo YOUR_SERVER_IP
}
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
        prompt -p "确认重装并作废现有链接？输入 yes 继续: " confirm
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
RELAY_EOF
    printf 'install_relay "%s"\n' "$payload" >> "$RELAY_SCRIPT"
    bash -n "$RELAY_SCRIPT"
    chmod 700 "$RELAY_SCRIPT"
    info "线路机脚本已保存 $RELAY_SCRIPT，内含凭据，请安全传输并在使用后删除"
    if [[ "$SHOW_SECRETS" == 1 ]]; then cat "$RELAY_SCRIPT"; fi
}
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
    if [ -n "$HY2_MPORT" ] && ! valid_port_range "$HY2_MPORT"; then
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
    [[ -n "$WG_SERVER_PK" && -n "$WG_PEER_PK" && -n "$WG_SERVER_PUB" && -n "$WG_PEER_PUB" ]] || return 1
    export WG_SERVER_PK WG_SERVER_PUB WG_PEER_PK WG_PEER_PUB
}
# 调用配置生成
create_config

apply_change install
setup_bbr
setup_logrotate
get_public_ip() {
    local ip=""
    for url in \
        "https://api.ipify.org" \
        "https://ipinfo.io/ip" \
        "https://ifconfig.me" \
        "https://icanhazip.com" \
        "https://ipecho.net/plain"; do
        ip=$(curl -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [ -n "$ip" ] && valid_ip "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    echo YOUR_SERVER_IP
}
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
