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
            err "${SB_TEXT[0]}"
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
    echo "${OS_PRETTY:-$OS_NAME} | ${SB_TEXT[1]} $ARCH | ${SB_TEXT[2]} $PKG_MGR | init $INIT_SYS | libc $LIBC"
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
            warn "${SB_TEXT[3]}"
            warn "${SB_TEXT[4]}"
            return 0 ;;
        *)
            warn "${SB_TEXT[5]}"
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
            else err "${SB_TEXT[6]} $action sing-box"; return 1; fi ;;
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
            prompt -p "${SB_TEXT[7]} $name ${SB_TEXT[8]} ${default:-${SB_TEXT[9]}}${SB_TEXT[10]} " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "${SB_TEXT[11]}"; return 1; }
        elif ! port_available "$value"; then
            warn "${SB_TEXT[12]} $value ${SB_TEXT[13]}"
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
        prompt -p "${SB_TEXT[14]} " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "${SB_TEXT[15]}"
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
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "${SB_TEXT[16]}"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "${SB_TEXT[17]}"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "${SB_TEXT[18]}"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "${SB_TEXT[19]}"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "${SB_TEXT[20]}"
    else
        info "${SB_TEXT[21]}"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names .lang)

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
        { err "${SB_TEXT[22]}"; return 1; }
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
    [[ -z "$TX" ]] || { err "${SB_TEXT[23]}"; return 1; }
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
        err "${SB_TEXT[24]} $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "${SB_TEXT[25]}"; fi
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
        "$CONFIG_PATH" >/dev/null || { err "${SB_TEXT[26]}"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "${SB_TEXT[27]}"; return 1; }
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
    err "${SB_TEXT[28]}"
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
    info "${SB_TEXT[29]}"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "${SB_TEXT[30]}"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "${SB_TEXT[31]}"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "${SB_TEXT[32]}"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "${SB_TEXT[33]}"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "${SB_TEXT[34]} $archive"; return 1; }
    info "${SB_TEXT[35]} $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "${SB_TEXT[36]}"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "${SB_TEXT[37]} $BIN"; return 1; fi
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
        { err "${SB_TEXT[38]}"; return 1; }
    info "${SB_TEXT[39]} $BIN $version"
}
# Shell-quoted UI tables are generated separately for each executable.
set_language() {
    case "$1" in
        1|zh_CN|zh-CN) LANG_CODE=zh_CN ;;
        2|zh_TW|zh-TW) LANG_CODE=zh_TW ;;
        3|ja|ja_JP) LANG_CODE=ja ;;
        4|en|en_US) LANG_CODE=en ;;
        *) return 1 ;;
    esac
    case "$LANG_CODE" in
        zh_CN) SB_TEXT=(
            '已有另一个安装器/面板实例在运行，请等它结束'
            '内核架构'
            '包管理器'
            'NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）'
            '未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash'
            '未知 init 系统，无法'
            '请输入'
            '端口（默认'
            '随机'
            '）:'
            '找不到可用端口，请检查 ss'
            '端口'
            '无效或已被占用'
            '监听地址（默认 ::）:'
            '请输入有效的 IPv4 或 IPv6 地址'
            '证书将在 30 天内过期'
            '无效的 TLS_SNI'
            '提供的证书与私钥或域名不匹配'
            '证书无效、过期或私钥不匹配，请更换证书'
            '兼容模式将关闭部分链接的证书验证，请仅在可信环境使用'
            '默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。'
            '配置中含链接或特殊文件，已停止'
            '已有配置变更'
            '恢复未完成，请检查服务和'
            '变更已撤销，已恢复原状态'
            '无效的配置或端口'
            '配置检查失败'
            '服务或监听端口检查失败，请检查 ss -tulnp 和服务日志'
            '配置已生效，服务及监听端口检查通过'
            '缺少可信 SHA-256 摘要'
            '下载文件 SHA-256 不匹配'
            '版本格式无效'
            '无法读取发布信息'
            '找不到发布包或摘要'
            '下载并验证'
            '版本不匹配'
            '拒绝覆盖符号链接'
            '安装路径或版本验证失败'
            '已验证'
            '检测到已有配置 /etc/sing-box/config.json'
            '重跑安装会重置全部密码/UUID/密钥，现有节点链接将全部作废！'
            '只想加协议请用 candies-sb 面板的「添加新协议」，不要重跑安装器。'
            '非交互模式下拒绝覆盖已有配置（确需重装请设 FORCE_REINSTALL=1）'
            '确认重装并作废现有链接？输入 yes 继续:'
            '已取消，未做任何修改'
            '系统时间与网络时间偏差'
            '秒，Reality/TUIC 等协议可能握手失败'
            '请先同步时间：chronyc makestep 或 systemctl restart systemd-timesyncd（Alpine: rc-service chronyd restart）'
            '系统时间正常（偏差'
            '秒）'
            '启用 BBR + fq 网络调优？提升 HY2/TUIC/TCP 吞吐 [y/N]:'
            '已有 BBR 配置，保留原文件'
            'BBR 调优已生效:'
            'sysctl 生效失败（容器/权限限制？），配置已写入 /etc/sysctl.d/99-candies-sb.conf，重启后生效'
            '日志轮转已配置: /etc/logrotate.d/sing-box（daily，保留 7 份）'
            '未检测到 logrotate，日志 /var/log/sing-box.log 不会自动轮转，建议用包管理器安装 logrotate'
            '此脚本需要 root 权限'
            '请使用: sudo bash -c'
            '或切换到 root 用户'
            '正在创建 candies-sb 管理面板:'
            '找不到安装脚本:'
            '安装脚本中没有有效的管理面板'
            '管理面板备份失败'
            '旧面板备份'
            '可直接使用'
            '✅ 管理面板已创建,可输入 candies-sb 打开管理面板'
            '检测到系统:'
            '没有现有配置'
            '缺少依赖'
            '安装系统依赖（包管理器:'
            '）'
            '依赖安装失败'
            '依赖安装完成'
            '请输入节点名称(留空则默认协议名):'
            '节点名称只能包含字母、数字、点、下划线和连字符'
            '按 PROTOCOLS 环境变量选择协议:'
            'PROTOCOLS 里未知协议:'
            '=== 选择要部署的协议 ==='
            'Shadowsocks (SS)        轻量老牌，UDP 支持好'
            'Hysteria2 (HY2)         UDP/QUIC，抗丢包，晚高峰稳'
            'TUIC                    UDP/QUIC，0-RTT 低延迟'
            'VLESS                   Reality/TLS 变体，抗检测主力'
            'AnyTLS                  Reality/TLS 变体，填充抗指纹'
            'Trojan                  TLS/Reality 变体，客户端全支持'
            'VMess                   WS+TLS(可套CDN)/Reality 变体'
            'NaiveProxy              HTTP/2 伪装，需域名+真证书'
            'ShadowTLS v3            套 SS 后端做 TLS 握手伪装'
            'SOCKS5                 账号密码，给特定软件用'
            'HTTP 代理              账号密码，浏览器/软件直填'
            'WireGuard              整机组网 VPN，生成客户端配置'
            '请输入要部署的协议编号(多个用空格分隔,如: 1 2 4):'
            '--- VLESS 变体（多个用空格分隔）---'
            'Reality + Vision（推荐，抗主动探测）'
            'TLS（自签证书，简单直连）'
            '请选择（默认 1）:'
            '无效选项:'
            '--- AnyTLS 变体（多个用空格分隔）---'
            'Reality（推荐）'
            'TLS（自签证书）'
            '--- Trojan 变体（多个用空格分隔）---'
            'TLS（自签证书，经典 Trojan）'
            'Reality（抗主动探测）'
            '--- VMess 变体（多个用空格分隔）---'
            'WS + TLS（可套 CDN，自签证书）'
            'ShadowTLS 需要 SS 作为后端，已自动一并添加 Shadowsocks'
            '未选择任何协议,退出安装'
            '已选择协议:'
            '- HTTP 代理'
            '=== 选择 Shadowsocks 加密方式 ==='
            '2022-blake3-aes-128-gcm (推荐)'
            '请输入选择(默认为 1):'
            '无效选择，使用默认方式: 2022-blake3-aes-128-gcm'
            '已选择加密方式:'
            '=== 选择 Hysteria2 混淆 ==='
            '无混淆（推荐，兼容性最好）'
            'salamander 混淆'
            '已选择 salamander 混淆'
            'HY2 上行带宽上限 Mbps（回车不限速；填了客户端会按此 Brutal 发包，弱网更稳）:'
            'HY2 下行带宽上限 Mbps（回车不限速）:'
            'HY2 端口跳跃范围（如 20000-30000，UDP 被 QoS 时客户端在范围内跳端口；回车不启用）:'
            '端口跳跃范围格式无效，已不启用'
            '=== 选择 TUIC 拥塞控制 ==='
            'bbr（推荐）'
            '无效选择，使用默认: bbr'
            '已选择拥塞控制:'
            'TUIC 0-RTT 握手：1) 关闭（推荐，防重放） 2) 开启（首包更快，有重放风险）[默认1]:'
            'TUIC 心跳间隔秒（回车默认 10，保活 NAT 映射）:'
            '=== VLESS 参数 ==='
            'flow：1) xtls-rprx-vision（推荐，Reality 直连最快） 2) 无 flow（兼容老客户端/套传输时）[默认1]:'
            '传输：1) TCP（推荐直连） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[默认1]:'
            'WS 路径（回车默认 /vless）:'
            'gRPC service_name（回车默认 GunService）:'
            '=== AnyTLS 参数 ==='
            'padding 填充：1) 关闭（默认，流量最小） 2) 开启示例填充方案（抗流量指纹，费流量）[默认1]:'
            'VMess WS 路径（回车默认 /vmess，套 CDN 时与回源路径一致）:'
            '=== NaiveProxy 参数 ==='
            'NaiveProxy 必须用域名 + 真证书（自签证书客户端会拒绝），没有域名请跳过'
            '请输入已解析到本机的域名（回车跳过 NaiveProxy）:'
            '未提供域名，跳过 NaiveProxy（其他协议不受影响）'
            '域名格式无效，跳过 NaiveProxy'
            '证书方式：1) ACME 自动签发（sing-box 内置，需 80/443 可达） 2) 已有证书文件路径 [默认1]:'
            '证书 fullchain 路径:'
            '私钥 key 路径:'
            '证书或私钥无效，跳过 NaiveProxy'
            'ACME 邮箱（回车用 admin@'
            'ShadowTLS 握手伪装 SNI（回车默认 www.microsoft.com，选大站域名）:'
            '请输入节点连接 IP 或 DDNS域名(留空默认出口IP):'
            '连接 IP/域名格式无效:'
            '请输入 Reality 的 SNI(留空默认 addons.mozilla.org):'
            'SNI 格式无效:'
            '没有可安装协议'
            '开始配置端口和密码...'
            '=== 配置 Shadowsocks (SS) ==='
            'SS 端口:'
            'SS 加密方式:'
            'SS 密码已自动生成'
            '=== 配置 Hysteria2 (HY2) ==='
            'HY2 端口:'
            'HY2 密码已自动生成'
            '=== 配置 TUIC ==='
            'TUIC 端口:'
            'TUIC UUID 和密码已自动生成'
            '=== 配置 VLESS Reality ==='
            'VLESS Reality 端口:'
            'VLESS Reality UUID 已自动生成'
            '=== 配置 VLESS TLS ==='
            'VLESS TLS 端口:'
            'VLESS TLS UUID 已自动生成'
            '=== 配置 AnyTLS Reality ==='
            'AnyTLS Reality 端口:'
            'AnyTLS Reality 密码已自动生成'
            '=== 配置 AnyTLS TLS ==='
            'AnyTLS TLS 端口:'
            'AnyTLS TLS 密码已自动生成'
            '=== 配置 Trojan TLS ==='
            'Trojan TLS 端口:'
            '，密码已自动生成'
            '=== 配置 Trojan Reality ==='
            'Trojan Reality 端口:'
            '=== 配置 VMess WS+TLS ==='
            'VMess WS 端口:'
            '，UUID 已自动生成，路径:'
            '=== 配置 VMess Reality ==='
            'VMess Reality 端口:'
            '，UUID 已自动生成'
            '=== 配置 NaiveProxy ==='
            'NaiveProxy 端口:'
            '，域名:'
            '，账号已自动生成'
            '=== 配置 ShadowTLS v3 ==='
            'ShadowTLS 端口:'
            '，密码已自动生成，后端 SS 端口:'
            '=== 配置 SOCKS5 ==='
            'SOCKS5 端口:'
            '=== 配置 HTTP 代理 ==='
            'HTTP 代理端口:'
            '=== 配置 WireGuard ==='
            'WireGuard 端口:'
            '，密钥对将在安装 sing-box 后生成'
            '配置完成，继续安装...'
            '开始安装 sing-box...'
            '检测到已安装 sing-box:'
            '是否重新安装?(y/N):'
            '跳过 sing-box 安装'
            '跳过 Reality 密钥生成（未选择 Reality 协议）'
            '生成 Reality 密钥对...'
            'sing-box 未安装，无法生成 Reality 密钥'
            '生成 Reality 密钥失败'
            '生成 Reality ShortID 失败'
            'Reality 密钥生成结果为空'
            'Reality 密钥已生成'
            '跳过证书生成(未选择 HY2、TUIC 或 TLS 变体)'
            '生成配置文件:'
            'WireGuard 密钥生成失败'
            '配置缓存已保存到'
            '无 sing-box/wg，无法生成 WireGuard 密钥'
            '使用用户提供的连接IP或ddns域名 :'
            '无法获取公网 IP,请手动替换'
            '检测到公网 IP:'
            '检测到公网 IPv6:'
            '（链接里使用时需写成 ['
            '请确认云厂商安全组与系统防火墙已放行所选协议端口（TCP/UDP 按协议区分），否则节点连不上'
            '（端口跳跃'
            '：需在防火墙/安全组放行该 UDP 范围，并把范围端口转发到'
            '，例如：'
            '或 nft add rule inet nat prerouting udp dport'
            '=== ShadowTLS v3（后端 SS）==='
            '（客户端需把 SS 节点套在 ShadowTLS 上：SS 端口'
            '，方法'
            '，密码见上方 SS 链接）'
            '=== HTTP 代理 ==='
            '客户端配置: /etc/sing-box/wireguard-client.conf（导入 WireGuard App 即可）'
            'WireGuard 客户端配置已写: /etc/sing-box/wireguard-client.conf'
            '提示: 安装 qrencode 后可在此显示链接二维码（apt/apk/yum install qrencode）'
            '二维码:'
            '服务文件'
            '节点链接已保存到'
            '/uris.txt，使用 candies-sb 查看'
            '🔧 管理命令（init:'
            '启动/停止/重启/状态: systemctl start|stop|restart|status sing-box'
            '日志: journalctl -u sing-box -f'
            '启动/停止/重启/状态: rc-service sing-box start|stop|restart|status'
            '日志: tail -f /var/log/sing-box.log'
            '启动/停止/重启: /etc/init.d/sing-box start|stop|restart'
            '日志: logread | grep sing-box'
            '启动/停止/重启/状态: sv up|down|restart|status sing-box'
            '日志: tail -f /var/log/sing-box/current'
            '启动/停止/重启/状态: /etc/init.d/sing-box start|stop|restart|status'
            'Sing-box 部署完成'
        ) ;;
        zh_TW) SB_TEXT=(
            '已有另一個安裝程式/面板例項在執行，請等它結束'
            '核心架構'
            '包管理器'
            'NixOS 建議宣告式安裝：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '指令碼將改用官方 tar.gz 直裝二進位制到 /usr/local/bin（重啟/重建系統後可能需重灌）'
            '未知包管理器，略過依賴安裝，請確認已有 curl/openssl/jq/bash'
            '未知 init 系統，無法'
            '請輸入'
            '連接埠（預設'
            '隨機'
            '）:'
            '找不到可用連接埠，請檢查 ss'
            '連接埠'
            '無效或已被佔用'
            '監聽位址（預設 ::）:'
            '請輸入有效的 IPv4 或 IPv6 位址'
            '憑證將在 30 天內過期'
            '無效的 TLS_SNI'
            '提供的憑證與私鑰或網域名稱不匹配'
            '憑證無效、過期或私鑰不匹配，請更換憑證'
            '相容模式將關閉部分連結的憑證驗證，請僅在可信環境使用'
            '預設啟用憑證驗證。使用自簽憑證時，請在用戶端信任憑證或固定指紋。'
            '設定中含連結或特殊檔案，已停止'
            '已有設定變更'
            '還原未完成，請檢查服務和'
            '變更已撤銷，已還原原狀態'
            '無效的設定或連接埠'
            '設定檢查失敗'
            '服務或監聽連接埠檢查失敗，請檢查 ss -tulnp 和服務記錄'
            '設定已生效，服務及監聽連接埠檢查透過'
            '缺少可信 SHA-256 摘要'
            '下載檔案 SHA-256 不匹配'
            '版本格式無效'
            '無法讀取釋出資訊'
            '找不到釋出包或摘要'
            '下載並驗證'
            '版本不匹配'
            '拒絕覆蓋符號連結'
            '安裝路徑或版本驗證失敗'
            '已驗證'
            '檢測到已有設定 /etc/sing-box/config.json'
            '重跑安裝會重設全部密碼/UUID/金鑰，現有節點連結將全部作廢！'
            '只想加協定請用 candies-sb 面板的「新增協定」，不要重跑安裝程式。'
            '非互動模式下拒絕覆蓋已有設定（確需重灌請設 FORCE_REINSTALL=1）'
            '確認重灌並作廢現有連結？輸入 yes 繼續:'
            '已取消，未做任何修改'
            '系統時間與網路時間偏差'
            '秒，Reality/TUIC 等協定可能握手失敗'
            '請先同步時間：chronyc makestep 或 systemctl restart systemd-timesyncd（Alpine: rc-service chronyd restart）'
            '系統時間正常（偏差'
            '秒）'
            '啟用 BBR + fq 網路調優？提升 HY2/TUIC/TCP 吞吐 [y/N]:'
            '已有 BBR 設定，保留原檔案'
            'BBR 調優已生效:'
            'sysctl 生效失敗（容器/權限限制？），設定已寫入 /etc/sysctl.d/99-candies-sb.conf，重啟後生效'
            '記錄輪轉已設定: /etc/logrotate.d/sing-box（daily，保留 7 份）'
            '未檢測到 logrotate，記錄 /var/log/sing-box.log 不會自動輪轉，建議用包管理器安裝 logrotate'
            '此指令碼需要 root 權限'
            '請使用: sudo bash -c'
            '或切換到 root 使用者'
            '正在建立 candies-sb 管理面板:'
            '找不到安裝指令碼:'
            '安裝指令碼中沒有有效的管理面板'
            '管理面板備份失敗'
            '舊面板備份'
            '可直接使用'
            '✅ 管理面板已建立,可輸入 candies-sb 開啟管理面板'
            '檢測到系統:'
            '沒有現有設定'
            '缺少依賴'
            '安裝系統依賴（包管理器:'
            '）'
            '依賴安裝失敗'
            '依賴安裝完成'
            '請輸入節點名稱（留空則使用協定名稱）:'
            '節點名稱只能包含字母、數字、點、下劃線和連字元'
            '按 PROTOCOLS 環境變數選擇協定:'
            'PROTOCOLS 裡未知協定:'
            '=== 選擇要部署的協定 ==='
            'Shadowsocks (SS)    輕量老牌，UDP 支援好'
            'Hysteria2 (HY2)     UDP/QUIC，抗丟包，晚高峰穩'
            'TUIC          UDP/QUIC，0-RTT 低延遲'
            'VLESS          Reality/TLS 變體，抗檢測主力'
            'AnyTLS         Reality/TLS 變體，填充抗指紋'
            'Trojan         TLS/Reality 變體，用戶端全支援'
            'VMess          WS+TLS(可套CDN)/Reality 變體'
            'NaiveProxy       HTTP/2 偽裝，需網域名稱+受信任的憑證'
            'ShadowTLS v3      套 SS 後端做 TLS 握手偽裝'
            'SOCKS5         帳號密碼，給特定軟體用'
            'HTTP 代理       帳號密碼，瀏覽器/軟體直填'
            'WireGuard       整機組網 VPN，產生用戶端設定'
            '請輸入要部署的協定編號(多個用空白分隔,如: 1 2 4):'
            '--- VLESS 變體（多個用空白分隔）---'
            'Reality + Vision（推薦，抗主動探測）'
            'TLS（自簽憑證，簡單直連）'
            '請選擇（預設 1）:'
            '無效選項:'
            '--- AnyTLS 變體（多個用空白分隔）---'
            'Reality（推薦）'
            'TLS（自簽憑證）'
            '--- Trojan 變體（多個用空白分隔）---'
            'TLS（自簽憑證，經典 Trojan）'
            'Reality（抗主動探測）'
            '--- VMess 變體（多個用空白分隔）---'
            'WS + TLS（可套 CDN，自簽憑證）'
            'ShadowTLS 需要 SS 作為後端，已自動一併新增 Shadowsocks'
            '未選擇任何協定,退出安裝'
            '已選擇協定:'
            '- HTTP 代理'
            '=== 選擇 Shadowsocks 加密方式 ==='
            '2022-blake3-aes-128-gcm (推薦)'
            '請輸入選擇(預設為 1):'
            '無效選擇，使用預設方式: 2022-blake3-aes-128-gcm'
            '已選擇加密方式:'
            '=== 選擇 Hysteria2 混淆 ==='
            '無混淆（推薦，相容性最好）'
            'salamander 混淆'
            '已選擇 salamander 混淆'
            'HY2 上行頻寬上限 Mbps（按 Enter 不限速；填了用戶端會按此 Brutal 發包，弱網更穩）:'
            'HY2 下行頻寬上限 Mbps（按 Enter 不限速）:'
            'HY2 連接埠跳躍範圍（如 20000-30000，UDP 被 QoS 時用戶端在範圍內跳連接埠；按 Enter 不啟用）:'
            '連接埠跳躍範圍格式無效，已不啟用'
            '=== 選擇 TUIC 壅塞控制 ==='
            'bbr（推薦）'
            '無效選擇，使用預設: bbr'
            '已選擇壅塞控制:'
            'TUIC 0-RTT 握手：1) 關閉（推薦，防重放） 2) 開啟（首包更快，有重放風險）[預設1]:'
            'TUIC 心跳間隔秒（按 Enter 預設 10，保活 NAT 對映）:'
            '=== VLESS 引數 ==='
            'flow：1) xtls-rprx-vision（推薦，Reality 直連最快） 2) 無 flow（相容老用戶端/套傳輸時）[預設1]:'
            '傳輸：1) TCP（推薦直連） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[預設1]:'
            'WS 路徑（按 Enter 預設 /vless）:'
            'gRPC service_name（按 Enter 預設 GunService）:'
            '=== AnyTLS 引數 ==='
            'padding 填充：1) 關閉（預設，流量最小） 2) 開啟示例填充方案（抗流量指紋，費流量）[預設1]:'
            'VMess WS 路徑（按 Enter 預設 /vmess，套 CDN 時與回源路徑一致）:'
            '=== NaiveProxy 引數 ==='
            'NaiveProxy 必須用網域名稱 + 受信任的憑證（自簽憑證用戶端會拒絕），沒有網域名稱請略過'
            '請輸入已解析到本機的網域名稱（按 Enter 略過 NaiveProxy）:'
            '未提供網域名稱，略過 NaiveProxy（其他協定不受影響）'
            '網域名稱格式無效，略過 NaiveProxy'
            '憑證方式：1) ACME 自動簽發（sing-box 內建，需 80/443 可達） 2) 已有憑證檔案路徑 [預設1]:'
            '憑證 fullchain 路徑:'
            '私鑰 key 路徑:'
            '憑證或私鑰無效，略過 NaiveProxy'
            'ACME 郵箱（按 Enter 用 admin@'
            'ShadowTLS 握手偽裝 SNI（按 Enter 預設 www.microsoft.com，選大站網域名稱）:'
            '請輸入節點連線 IP 或 DDNS網域名稱(留空預設對外 IP):'
            '連線 IP/網域名稱格式無效:'
            '請輸入 Reality 的 SNI(留空預設 addons.mozilla.org):'
            'SNI 格式無效:'
            '沒有可安裝協定'
            '開始設定連接埠和密碼...'
            '=== 設定 Shadowsocks (SS) ==='
            'SS 連接埠:'
            'SS 加密方式:'
            'SS 密碼已自動產生'
            '=== 設定 Hysteria2 (HY2) ==='
            'HY2 連接埠:'
            'HY2 密碼已自動產生'
            '=== 設定 TUIC ==='
            'TUIC 連接埠:'
            'TUIC UUID 和密碼已自動產生'
            '=== 設定 VLESS Reality ==='
            'VLESS Reality 連接埠:'
            'VLESS Reality UUID 已自動產生'
            '=== 設定 VLESS TLS ==='
            'VLESS TLS 連接埠:'
            'VLESS TLS UUID 已自動產生'
            '=== 設定 AnyTLS Reality ==='
            'AnyTLS Reality 連接埠:'
            'AnyTLS Reality 密碼已自動產生'
            '=== 設定 AnyTLS TLS ==='
            'AnyTLS TLS 連接埠:'
            'AnyTLS TLS 密碼已自動產生'
            '=== 設定 Trojan TLS ==='
            'Trojan TLS 連接埠:'
            '，密碼已自動產生'
            '=== 設定 Trojan Reality ==='
            'Trojan Reality 連接埠:'
            '=== 設定 VMess WS+TLS ==='
            'VMess WS 連接埠:'
            '，UUID 已自動產生，路徑:'
            '=== 設定 VMess Reality ==='
            'VMess Reality 連接埠:'
            '，UUID 已自動產生'
            '=== 設定 NaiveProxy ==='
            'NaiveProxy 連接埠:'
            '，網域名稱:'
            '，帳號已自動產生'
            '=== 設定 ShadowTLS v3 ==='
            'ShadowTLS 連接埠:'
            '，密碼已自動產生，後端 SS 連接埠:'
            '=== 設定 SOCKS5 ==='
            'SOCKS5 連接埠:'
            '=== 設定 HTTP 代理 ==='
            'HTTP 代理連接埠:'
            '=== 設定 WireGuard ==='
            'WireGuard 連接埠:'
            '，金鑰組將在安裝 sing-box 後產生'
            '設定完成，繼續安裝...'
            '開始安裝 sing-box...'
            '檢測到已安裝 sing-box:'
            '是否重新安裝?(y/N):'
            '略過 sing-box 安裝'
            '略過 Reality 金鑰產生（未選擇 Reality 協定）'
            '產生 Reality 金鑰組...'
            'sing-box 未安裝，無法產生 Reality 金鑰'
            '產生 Reality 金鑰失敗'
            '產生 Reality ShortID 失敗'
            'Reality 金鑰產生結果為空'
            'Reality 金鑰已產生'
            '略過憑證產生(未選擇 HY2、TUIC 或 TLS 變體)'
            '產生設定檔:'
            'WireGuard 金鑰產生失敗'
            '設定快取已儲存到'
            '無 sing-box/wg，無法產生 WireGuard 金鑰'
            '使用使用者提供的連線IP或ddns網域名稱 :'
            '無法取得公網 IP,請手動替換'
            '檢測到公網 IP:'
            '檢測到公網 IPv6:'
            '（連結裡使用時需寫成 ['
            '請確認雲廠商安全組與系統防火牆已放行所選協定連接埠（TCP/UDP 按協定區分），否則節點連不上'
            '（連接埠跳躍'
            '：需在防火牆/安全組放行該 UDP 範圍，並把範圍連接埠轉發到'
            '，例如：'
            '或 nft add rule inet nat prerouting udp dport'
            '=== ShadowTLS v3（後端 SS）==='
            '（用戶端需把 SS 節點套在 ShadowTLS 上：SS 連接埠'
            '，方法'
            '，密碼見上方 SS 連結）'
            '=== HTTP 代理 ==='
            '用戶端設定: /etc/sing-box/wireguard-client.conf（匯入 WireGuard App 即可）'
            'WireGuard 用戶端設定已寫: /etc/sing-box/wireguard-client.conf'
            '提示: 安裝 qrencode 後可在此顯示連結二維碼（apt/apk/yum install qrencode）'
            '二維碼:'
            '服務檔案'
            '節點連結已儲存到'
            '/uris.txt，使用 candies-sb 檢視'
            '🔧 管理命令（init:'
            '啟動/停止/重啟/狀態: systemctl start|stop|restart|status sing-box'
            '記錄: journalctl -u sing-box -f'
            '啟動/停止/重啟/狀態: rc-service sing-box start|stop|restart|status'
            '記錄: tail -f /var/log/sing-box.log'
            '啟動/停止/重啟: /etc/init.d/sing-box start|stop|restart'
            '記錄: logread | grep sing-box'
            '啟動/停止/重啟/狀態: sv up|down|restart|status sing-box'
            '記錄: tail -f /var/log/sing-box/current'
            '啟動/停止/重啟/狀態: /etc/init.d/sing-box start|stop|restart|status'
            'Sing-box 部署完成'
        ) ;;
        ja) SB_TEXT=(
            '別のインストーラーまたは管理パネルが実行中です。終了するまでお待ちください。'
            'アーキテクチャ'
            'パッケージ管理'
            'NixOS では environment.systemPackages に sing-box curl jq openssl を追加するか、nix-env -iA nixpkgs.sing-box を使用してください。'
            '公式 tar.gz を /usr/local/bin に配置します。再起動や再構築後は再インストールが必要な場合があります。'
            '不明なパッケージ管理システムです。curl、openssl、jq、Bash を確認してください。'
            '不明な init システムです。実行できません'
            '入力'
            'ポート（既定値'
            'ランダム'
            '）:'
            '空きポートが見つかりません。ss を確認してください。'
            'ポート'
            'は無効または使用中です'
            '待ち受けアドレス [::]:'
            '有効な IPv4 または IPv6 アドレスを入力してください'
            '証明書は 30 日以内に期限切れになります'
            'TLS_SNI が無効です'
            '証明書が秘密鍵またはドメインと一致しません'
            '証明書と秘密鍵の有効期限および組み合わせを確認し、交換してください。'
            '互換モードでは一部のリンクで証明書検証が無効になります。信頼できる環境でのみ使用してください。'
            '証明書検証は有効です。自己署名の場合、クライアントで証明書を信頼するかフィンガープリントを固定してください。'
            '設定にリンクまたは特殊ファイルがあるため中止します。'
            '設定変更が進行中です'
            '復旧が完了していません。サービスと次の場所を確認してください'
            '変更を取り消し、元の状態を復元しました。'
            '設定またはポートが無効です'
            '設定の検証に失敗しました'
            'サービスまたは待ち受けポートの確認に失敗しました。ss -tulnp とサービスログを確認してください。'
            '設定を適用し、サービスと待ち受けポートの動作を確認しました。'
            '信頼できる SHA-256 ハッシュがありません'
            'ダウンロードしたファイルの SHA-256 が一致しません'
            'バージョン形式が無効です'
            'リリース情報を取得できません'
            'リリースファイルまたはハッシュが見つかりません'
            'ダウンロードと検証中'
            'バージョンが一致しません'
            'シンボリックリンクは上書きできません'
            'インストール先またはバージョンの検証に失敗しました'
            '検証済み'
            '既存の設定 /etc/sing-box/config.json が見つかりました'
            '再インストールするとすべてのパスワード、UUID、鍵が変わり、既存のリンクが無効になります。'
            'プロトコルの追加には candies-sb の「プロトコルの追加」を使用してください。'
            '無人実行では上書きしません。認証情報を再生成する場合のみ FORCE_REINSTALL=1 を指定してください。'
            '再インストールして既存リンクを無効にしますか？ 続行するには yes と入力:'
            'キャンセルしました。変更はありません。'
            'システム時刻のずれ'
            '秒。Reality や TUIC のハンドシェイクに失敗する場合があります。'
            'chronyc makestep または systemctl restart systemd-timesyncd で時刻を同期してください（Alpine: rc-service chronyd restart）'
            'システム時刻は正常です（ずれ'
            '秒）'
            'BBR と fq による TCP 調整を有効にしますか？ [y/N]:'
            '既存の BBR 設定を維持します'
            'BBR 設定を適用しました:'
            'sysctl に失敗しました。権限と /etc/sysctl.d/99-candies-sb.conf を確認してください。'
            '/etc/logrotate.d/sing-box にログローテーションを設定しました（毎日、7 世代）'
            '/var/log/sing-box.log の自動ローテーションには logrotate をインストールしてください。'
            'インストールには root 権限が必要です'
            '次のコマンドを使用: sudo bash -c'
            'または root に切り替えてください'
            'candies-sb 管理パネルをインストール中:'
            'インストーラーが見つかりません:'
            'インストーラーに有効な管理パネルがありません'
            '管理パネルのバックアップに失敗しました'
            '旧管理パネルの保存先'
            '直接実行:'
            '✅ 管理パネルをインストールしました。candies-sb で開けます。'
            'システム:'
            '既存の設定が見つかりません'
            '不足している依存コマンド'
            '依存パッケージをインストール中（パッケージ管理:'
            '）'
            '依存パッケージのインストールに失敗しました'
            '依存パッケージをインストールしました'
            'ノード名（Enter でプロトコル名を使用）:'
            'ノード名には半角英数字、ピリオド、アンダースコア、ハイフンのみ使用できます。'
            'PROTOCOLS で選択したプロトコル:'
            'PROTOCOLS に不明な項目があります:'
            '=== インストールするプロトコルを選択 ==='
            'Shadowsocks (SS)       TCP と UDP'
            'Hysteria2 (HY2)        UDP/QUIC'
            'TUIC                   UDP/QUIC、0-RTT 対応'
            'VLESS                  Reality または TLS'
            'AnyTLS                 Reality または TLS、パディング対応'
            'Trojan                 TLS または Reality'
            'VMess                  WS+TLS または Reality'
            'NaiveProxy             HTTP/2、ドメインと信頼できる証明書が必要'
            'ShadowTLS v3           バックエンドに Shadowsocks を使用'
            'SOCKS5                 ユーザー名とパスワード'
            'HTTP プロキシ           ユーザー名とパスワード'
            'WireGuard              VPN、クライアント設定を生成'
            '番号をスペース区切りで入力してください（例 1 2 4）:'
            '--- VLESS の種類（複数選択はスペース区切り）---'
            'Reality + Vision（推奨）'
            'TLS（自己署名、直接接続）'
            '選択 [1]:'
            '無効な選択:'
            '--- AnyTLS の種類（複数選択はスペース区切り）---'
            'Reality（推奨）'
            'TLS（自己署名）'
            '--- Trojan の種類（複数選択はスペース区切り）---'
            'TLS（自己署名、標準の Trojan）'
            Reality
            '--- VMess の種類（複数選択はスペース区切り）---'
            'WS + TLS（CDN 対応、自己署名）'
            'ShadowTLS に必要な Shadowsocks も追加しました。'
            'プロトコルが未選択のため終了します。'
            '選択したプロトコル:'
            '- HTTP プロキシ'
            '=== Shadowsocks 暗号方式の選択 ==='
            '2022-blake3-aes-128-gcm（推奨）'
            '選択 [1]:'
            '選択が無効のため 2022-blake3-aes-128-gcm を使用します。'
            '選択した暗号方式:'
            '=== Hysteria2 難読化 ==='
            'なし（互換性を優先する場合に推奨）'
            'salamander 難読化'
            'salamander 難読化を選択しました'
            'HY2 上り上限 Mbps（Enter で無制限）:'
            'HY2 下り上限 Mbps（Enter で無制限）:'
            'HY2 ポート範囲（例 20000-30000、Enter で無効）:'
            '範囲が無効なためポートホッピングを無効にしました。'
            '=== TUIC 輻輳制御 ==='
            'bbr（推奨）'
            '選択が無効のため bbr を使用します。'
            '選択した輻輳制御:'
            'TUIC 0-RTT: 1) 無効（推奨） 2) 有効（リプレイのリスクあり） [1]:'
            'TUIC ハートビート間隔（秒）[10]:'
            '=== VLESS 設定 ==='
            'VLESS フロー: 1) xtls-rprx-vision（推奨） 2) なし（旧クライアント向け） [1]:'
            'VLESS トランスポート: 1) TCP（推奨） 2) WebSocket 3) gRPC [1]:'
            'WS パス [/vless]:'
            'gRPC サービス名 [GunService]:'
            '=== AnyTLS 設定 ==='
            'AnyTLS パディング: 1) 無効 2) 有効（通信量増加） [1]:'
            'VMess WS パス（CDN 使用時はオリジンと合わせてください）[/vmess]:'
            '=== NaiveProxy 設定 ==='
            'NaiveProxy にはドメインと信頼できる証明書が必要です。ない場合はスキップしてください。'
            'このサーバーを指すドメインを入力してください（Enter で NaiveProxy をスキップ）:'
            '有効なドメインがないため NaiveProxy のみスキップします。'
            'ドメインが無効なため NaiveProxy をスキップします。'
            '証明書: 1) ACME（80/443 番ポートへのアクセスが必要） 2) 既存のファイル [1]:'
            '証明書チェーンのパス:'
            '秘密鍵のパス:'
            '証明書または鍵が無効なため NaiveProxy をスキップします。'
            'ACME メールアドレス（既定値 admin@'
            'ShadowTLS ハンドシェイク SNI [www.microsoft.com]:'
            '接続先 IP または DDNS ホスト名（Enter でパブリック IP）:'
            '接続先 IP またはドメインが無効です:'
            'Reality SNI [addons.mozilla.org]:'
            '無効な SNI:'
            'インストール対象のプロトコルがありません'
            'ポートと認証情報を設定中...'
            '=== Shadowsocks (SS) の設定 ==='
            'SS ポート:'
            'SS 暗号方式:'
            'SS パスワード を生成しました'
            '=== Hysteria2 (HY2) の設定 ==='
            'HY2 ポート:'
            'HY2 パスワード を生成しました'
            '=== TUIC の設定 ==='
            'TUIC ポート:'
            'TUIC UUID とパスワード を生成しました'
            '=== VLESS Reality の設定 ==='
            'VLESS Reality ポート:'
            'VLESS Reality UUID を生成しました'
            '=== VLESS TLS の設定 ==='
            'VLESS TLS ポート:'
            'VLESS TLS UUID を生成しました'
            '=== AnyTLS Reality の設定 ==='
            'AnyTLS Reality ポート:'
            'AnyTLS Reality パスワード を生成しました'
            '=== AnyTLS TLS の設定 ==='
            'AnyTLS TLS ポート:'
            'AnyTLS TLS パスワード を生成しました'
            '=== Trojan TLS の設定 ==='
            'Trojan TLS ポート:'
            '、パスワードを生成しました'
            '=== Trojan Reality の設定 ==='
            'Trojan Reality ポート:'
            '=== VMess WS+TLS の設定 ==='
            'VMess WS ポート:'
            '、UUID を生成しました。パス:'
            '=== VMess Reality の設定 ==='
            'VMess Reality ポート:'
            '、UUID を生成しました'
            '=== NaiveProxy の設定 ==='
            'NaiveProxy ポート:'
            '、ドメイン:'
            '、認証情報を生成しました'
            '=== ShadowTLS v3 の設定 ==='
            'ShadowTLS ポート:'
            '、パスワードを生成しました。バックエンド SS ポート:'
            '=== SOCKS5 の設定 ==='
            'SOCKS5 ポート:'
            '=== HTTP proxy の設定 ==='
            'HTTP プロキシのポート:'
            '=== WireGuard の設定 ==='
            'WireGuard ポート:'
            '、sing-box のインストール後に鍵を生成します'
            '設定が完了しました。インストールを続行します。'
            'sing-box をインストール中...'
            'インストール済みの sing-box:'
            '再インストールしますか？ (y/N):'
            '既存の sing-box を使用します'
            'Reality が未選択のため鍵の生成をスキップします。'
            'Reality 鍵ペアを生成中...'
            'Reality 鍵の生成には sing-box が必要です'
            'Reality 鍵を生成できませんでした'
            'Reality ShortID を生成できませんでした'
            'Reality 鍵の生成結果が空です'
            'Reality 鍵を生成しました'
            '選択したプロトコルに証明書は不要です'
            '設定を生成中:'
            'WireGuard の鍵を生成できませんでした'
            '設定キャッシュの保存先'
            'WireGuard 鍵の生成には sing-box または wg が必要です'
            '指定の IP またはホスト名を使用:'
            'パブリック IP を取得できません。手動で置き換えてください。'
            'パブリック IP:'
            'パブリック IPv6:'
            '（リンクでは次の形式を使用: ['
            '選択した TCP および UDP ポートがファイアウォールとクラウドのセキュリティグループで許可されているか確認してください。'
            '（ポートホッピング'
            ': この UDP 範囲を許可して転送してください。転送先ポート'
            '、例:'
            'または nft add rule inet nat prerouting udp dport'
            '=== ShadowTLS v3（SS バックエンド）==='
            '（ShadowTLS で SS プロファイルを使用。SS ポート'
            '、暗号方式'
            '、パスワードは上記の SS リンクを参照）'
            '=== HTTP プロキシ ==='
            '/etc/sing-box/wireguard-client.conf を WireGuard にインポートしてください。'
            'WireGuard クライアント設定を /etc/sing-box/wireguard-client.conf に保存しました'
            'QR コードの表示には qrencode をインストールしてください（apt/apk/yum install qrencode）。'
            'QR コード:'
            'サービスファイル'
            'ノードリンクの保存先'
            '/uris.txt。candies-sb で確認できます。'
            '🔧 管理コマンド（init:'
            'サービス操作: systemctl start|stop|restart|status sing-box'
            'ログ: journalctl -u sing-box -f'
            'サービス操作: rc-service sing-box start|stop|restart|status'
            'ログ: tail -f /var/log/sing-box.log'
            'サービス操作: /etc/init.d/sing-box start|stop|restart'
            'ログ: logread | grep sing-box'
            'サービス操作: sv up|down|restart|status sing-box'
            'ログ: tail -f /var/log/sing-box/current'
            'サービス操作: /etc/init.d/sing-box start|stop|restart|status'
            'Sing-box のセットアップが完了しました'
        ) ;;
        en) SB_TEXT=(
            'Another installer or panel is running. Wait for it to finish.'
            architecture
            packages
            'On NixOS, add sing-box curl jq openssl to environment.systemPackages or use nix-env -iA nixpkgs.sing-box.'
            'Installing the official tar.gz under /usr/local/bin. You may need to reinstall after reboot or rebuild.'
            'Unknown package manager. Check curl, openssl, jq and Bash manually.'
            'Unknown init system. Cannot run'
            Enter
            'port (default'
            random
            '):'
            'No available port found. Check ss.'
            port
            'is invalid or already in use'
            'Listen address [::]:'
            'Enter a valid IPv4 or IPv6 address'
            'Certificate expires within 30 days'
            'Invalid TLS_SNI'
            'Certificate does not match the key or domain'
            'Replace the invalid, expired or mismatched certificate and key.'
            'Compatibility mode disables verification for some links. Use only in a trusted environment.'
            'Verification is on. For self-signed certificates, trust the certificate or pin its fingerprint on the client.'
            'A symlink or special file was found in the configuration. Stopping.'
            'A configuration change is already in progress'
            'Recovery incomplete. Check the service and'
            'Changes reverted. Previous state restored.'
            'Invalid configuration or port'
            'Configuration check failed'
            'Service or listener check failed. Check ss -tulnp and service logs.'
            'Configuration applied. Service and listener checks passed.'
            'No trusted SHA-256 digest available'
            'Downloaded file failed SHA-256 verification'
            'Invalid version format'
            'Cannot read release metadata'
            'Missing release file or digest'
            'Downloading and verifying'
            'Version mismatch'
            'Refusing to overwrite symlink'
            'Installation path or version check failed'
            Verified
            'Existing configuration found at /etc/sing-box/config.json'
            'Reinstalling replaces all passwords, UUIDs and keys. Existing links will stop working.'
            'To add a protocol, choose Add protocols in candies-sb.'
            'Refusing unattended overwrite. To replace credentials explicitly, set FORCE_REINSTALL=1.'
            'Reinstall and invalidate existing links? Type yes to proceed:'
            'Cancelled. No changes made.'
            'System clock differs by'
            'seconds. Reality or TUIC handshakes may fail.'
            'Sync time with chronyc makestep or systemctl restart systemd-timesyncd (Alpine: rc-service chronyd restart)'
            'System time OK (offset'
            'seconds)'
            'Enable BBR and fq TCP tuning? [y/N]:'
            'Keeping existing BBR configuration'
            'BBR settings applied:'
            'sysctl failed. Check permissions and /etc/sysctl.d/99-candies-sb.conf.'
            'Log rotation configured in /etc/logrotate.d/sing-box (7 daily copies)'
            'Install logrotate to rotate /var/log/sing-box.log automatically.'
            'This installer requires root privileges'
            'Run: sudo bash -c'
            'or switch to root'
            'Installing the candies-sb panel:'
            'Missing installer:'
            'Invalid panel source'
            'Panel backup failed'
            'Previous panel saved to'
            'Run directly:'
            '✅ Panel installed. Run candies-sb to open it.'
            System:
            'No existing configuration found'
            'Missing dependency'
            'Installing dependencies (package manager:'
            ')'
            'Dependency installation failed'
            'Dependencies installed'
            'Node name (Enter to use the protocol name):'
            'Use letters, digits, dots, underscores or hyphens in node names.'
            'Protocols selected via PROTOCOLS:'
            'Unknown entry in PROTOCOLS:'
            '=== Select protocols to install ==='
            'Shadowsocks (SS)       TCP and UDP'
            'Hysteria2 (HY2)        UDP/QUIC'
            'TUIC                   UDP/QUIC, optional 0-RTT'
            'VLESS                  Reality or TLS'
            'AnyTLS                 Reality or TLS, optional padding'
            'Trojan                 TLS or Reality'
            'VMess                  WS+TLS or Reality'
            'NaiveProxy             HTTP/2, domain and trusted certificate required'
            'ShadowTLS v3           Uses a Shadowsocks backend'
            'SOCKS5                 Username and password'
            'HTTP proxy             Username and password'
            'WireGuard              VPN with client configuration'
            'Enter protocol numbers separated by spaces (e.g. 1 2 4):'
            '--- VLESS variants (separate numbers with spaces) ---'
            'Reality + Vision (recommended)'
            'TLS (self-signed, direct connection)'
            'Choose [1]:'
            'Invalid choice:'
            '--- AnyTLS variants (separate numbers with spaces) ---'
            'Reality (recommended)'
            'TLS (self-signed)'
            '--- Trojan variants (separate numbers with spaces) ---'
            'TLS (self-signed, classic Trojan)'
            Reality
            '--- VMess variants (separate numbers with spaces) ---'
            'WS + TLS (CDN support, self-signed)'
            'Added Shadowsocks as the required backend for ShadowTLS.'
            'No protocols selected. Exiting.'
            'Selected protocols:'
            '- HTTP proxy'
            '=== Choose a Shadowsocks cipher ==='
            '2022-blake3-aes-128-gcm (recommended)'
            'Choose [1]:'
            'Invalid choice. Using 2022-blake3-aes-128-gcm.'
            'Selected cipher:'
            '=== Hysteria2 obfuscation ==='
            'None (recommended for compatibility)'
            'salamander obfuscation'
            'Selected salamander obfuscation'
            'HY2 upload limit in Mbps (Enter for unlimited):'
            'HY2 download limit in Mbps (Enter for unlimited):'
            'HY2 port range (e.g. 20000-30000, Enter to disable):'
            'Invalid range. Port hopping disabled.'
            '=== TUIC congestion control ==='
            'bbr (recommended)'
            'Invalid choice. Using bbr.'
            'Selected congestion control:'
            'TUIC 0-RTT: 1) Off (recommended) 2) On (replay risk) [1]:'
            'TUIC heartbeat interval in seconds [10]:'
            '=== VLESS settings ==='
            'VLESS flow: 1) xtls-rprx-vision (recommended) 2) None (older clients) [1]:'
            'VLESS transport: 1) TCP (recommended) 2) WebSocket 3) gRPC [1]:'
            'WS path [/vless]:'
            'gRPC service_name [GunService]:'
            '=== AnyTLS settings ==='
            'AnyTLS padding: 1) Off 2) On (more traffic) [1]:'
            'VMess WS path (match the origin if using a CDN) [/vmess]:'
            '=== NaiveProxy settings ==='
            'NaiveProxy requires a domain and a trusted certificate. Skip if unavailable.'
            'Enter a domain pointing to this server (Enter to skip NaiveProxy):'
            'No valid domain. Skipping NaiveProxy only.'
            'Invalid domain. Skipping NaiveProxy.'
            'Certificate: 1) ACME (ports 80/443 must be reachable) 2) Existing files [1]:'
            'Full certificate chain path:'
            'Private key path:'
            'Certificate or key invalid. Skipping NaiveProxy.'
            'ACME email (default admin@'
            'ShadowTLS handshake SNI [www.microsoft.com]:'
            'Connection IP or DDNS hostname (Enter for public IP):'
            'Invalid connection IP or domain:'
            'Reality SNI [addons.mozilla.org]:'
            'Invalid SNI:'
            'No protocols left to install'
            'Configuring ports and credentials...'
            '=== Configure Shadowsocks (SS) ==='
            'SS port:'
            'SS cipher:'
            'SS password generated'
            '=== Configure Hysteria2 (HY2) ==='
            'HY2 port:'
            'HY2 password generated'
            '=== Configure TUIC ==='
            'TUIC port:'
            'TUIC UUID and password generated'
            '=== Configure VLESS Reality ==='
            'VLESS Reality port:'
            'VLESS Reality UUID generated'
            '=== Configure VLESS TLS ==='
            'VLESS TLS port:'
            'VLESS TLS UUID generated'
            '=== Configure AnyTLS Reality ==='
            'AnyTLS Reality port:'
            'AnyTLS Reality password generated'
            '=== Configure AnyTLS TLS ==='
            'AnyTLS TLS port:'
            'AnyTLS TLS password generated'
            '=== Configure Trojan TLS ==='
            'Trojan TLS port:'
            ', password generated'
            '=== Configure Trojan Reality ==='
            'Trojan Reality port:'
            '=== Configure VMess WS+TLS ==='
            'VMess WS port:'
            ', UUID generated, path:'
            '=== Configure VMess Reality ==='
            'VMess Reality port:'
            ', UUID generated'
            '=== Configure NaiveProxy ==='
            'NaiveProxy port:'
            ', domain:'
            ', credentials generated'
            '=== Configure ShadowTLS v3 ==='
            'ShadowTLS port:'
            ', password generated, backend SS port:'
            '=== Configure SOCKS5 ==='
            'SOCKS5 port:'
            '=== Configure HTTP proxy ==='
            'HTTP proxy port:'
            '=== Configure WireGuard ==='
            'WireGuard port:'
            ', keys will be generated after sing-box installation'
            'Settings ready. Continuing installation...'
            'Installing sing-box...'
            'Existing sing-box installation:'
            'Reinstall? (y/N):'
            'Reusing the installed sing-box binary'
            'No Reality protocol selected. Skipping key generation.'
            'Generating Reality key pair...'
            'Install sing-box before generating Reality keys'
            'Could not generate Reality keys'
            'Could not generate Reality ShortID'
            'Empty Reality key material'
            'Reality keys generated'
            'No certificate required for the selected protocols'
            'Building configuration:'
            'Could not generate WireGuard keys'
            'Configuration cache saved to'
            'WireGuard key generation requires sing-box or wg'
            'Using the specified IP or hostname:'
            'Could not detect the public IP. Replace the placeholder manually.'
            'Public IP:'
            'Public IPv6:'
            '(use this format in links: ['
            'Check that your firewall and cloud security group allow the selected TCP and UDP ports.'
            '(Port hopping'
            ': allow this UDP range and forward it to port'
            ', for example:'
            'or nft add rule inet nat prerouting udp dport'
            '=== ShadowTLS v3 (SS backend) ==='
            '(Use the SS profile with ShadowTLS. SS port'
            ', cipher'
            ', password in the SS link above)'
            '=== HTTP proxy ==='
            'Import /etc/sing-box/wireguard-client.conf into WireGuard.'
            'WireGuard client settings saved to /etc/sing-box/wireguard-client.conf'
            'Install qrencode to display QR codes (apt/apk/yum install qrencode).'
            'QR code:'
            'Service file'
            'Node links saved to'
            '/uris.txt. Run candies-sb to view them.'
            '🔧 Service commands (init:'
            'Service commands: systemctl start|stop|restart|status sing-box'
            'Logs: journalctl -u sing-box -f'
            'Service commands: rc-service sing-box start|stop|restart|status'
            'Logs: tail -f /var/log/sing-box.log'
            'Service commands: /etc/init.d/sing-box start|stop|restart'
            'Logs: logread | grep sing-box'
            'Service commands: sv up|down|restart|status sing-box'
            'Logs: tail -f /var/log/sing-box/current'
            'Service commands: /etc/init.d/sing-box start|stop|restart|status'
            'Sing-box deployment complete'
        ) ;;
    esac
}

load_saved_language() {
    local line
    [[ -f "$LIVE/.lang" && ! -L "$LIVE/.lang" ]] || return 0
    # Older installations wrote LANG_CODE=xx. Never execute the file.
    IFS= builtin read -r line < "$LIVE/.lang" || [[ -n "$line" ]] || return 0
    case "$line" in
        LANG_CODE=zh_CN|LANG_CODE=zh_TW|LANG_CODE=ja|LANG_CODE=en) set_language "${line#*=}" ;;
    esac
}

save_language() {
    local tmp
    tmp=$(mktemp "$1/.lang.XXXXXXXX")
    printf 'LANG_CODE=%s\n' "$LANG_CODE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$1/.lang"
}

choose_language() {
    local choice
    while :; do
        printf '\n1) 简体中文   2) 繁體中文   3) 日本語   4) English\n' >&2
        printf '语言 / 語言 / 言語 / Language [%s]: ' "$LANG_CODE" >&2
        IFS= builtin read -r choice || return 1
        if set_language "${choice:-$LANG_CODE}"; then
            language_explicit=1
            return 0
        fi
        printf '1 / 2 / 3 / 4\n' >&2
    done
}

language_usage() {
    local args=""
    case "$1" in
        installer) args=' [--panel-only]' ;;
        updater) args=' [install.sh]' ;;
    esac
    printf '%s%s [--lang zh_CN|zh_TW|ja|en]\n' "${0##*/}" "$args"
}

init_language() {
    local entry=$1 requested="${CANDIES_LANG:-${LANG_CODE:-}}" ask=0
    shift
    language_explicit=0
    language_only=0
    panel_only=0
    set_language zh_CN
    load_saved_language
    while (( $# )); do
        case "$1" in
            --panel-only) [[ "$entry" == installer || "$entry" == updater ]] || exit 2; panel_only=1 ;;
            --lang|--language)
                shift
                [[ -n "${1:-}" ]] || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
                requested=$1
                [[ "$entry" != panel ]] || language_only=1 ;;
            --lang=?*) requested=${1#*=}; [[ "$entry" != panel ]] || language_only=1 ;;
            --help|-h) language_usage "$entry"; exit 0 ;;
            *) err "$1"; language_usage "$entry" >&2; exit 2 ;;
        esac
        shift
    done
    if [[ "$entry" == relay && -z "$requested" ]]; then requested="${relay_language:-}"; fi
    if [[ -n "$requested" ]]; then
        set_language "$requested" || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
        language_explicit=1
    elif [[ "$entry" == installer && "$panel_only" == 0 && "$NONINTERACTIVE" != 1 ]]; then
        ask=1
        if (( ask )); then choose_language; fi
    fi
}
init_language installer "$@"
# 重跑守卫：已有配置时警告凭据重置，输入 yes 才继续（FORCE_REINSTALL=1 跳过）
guard_reinstall() {
    if [ -s /etc/sing-box/config.json ] && [ "${FORCE_REINSTALL:-0}" != "1" ]; then
        warn "${SB_TEXT[40]}"
        warn "${SB_TEXT[41]}"
        warn "${SB_TEXT[42]}"
        local confirm=""
        if [ "$NONINTERACTIVE" = "1" ]; then
            err "${SB_TEXT[43]}"
            exit 1
        fi
        prompt -p "${SB_TEXT[44]} " confirm
        if [ "$confirm" != "yes" ]; then
            info "${SB_TEXT[45]}"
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
        warn "${SB_TEXT[46]} ${diff} ${SB_TEXT[47]}"
        warn "${SB_TEXT[48]}"
    else
        info "${SB_TEXT[49]} ${diff} ${SB_TEXT[50]}"
    fi
}

# BBR 调优（询问或 ENABLE_BBR=1）
setup_bbr() {
    local want="${ENABLE_BBR:-}"
    if [ -z "$want" ]; then
        if [ "$NONINTERACTIVE" = "1" ]; then want=0; else
            local ans=""; prompt -p "${SB_TEXT[51]} " ans
            case "$ans" in [Yy]*) want=1 ;; *) want=0 ;; esac
        fi
    fi
    [ "$want" = "1" ] || return 0
    mkdir -p /etc/sysctl.d
    if [[ -e /etc/sysctl.d/99-candies-sb.conf ]]; then
        warn "${SB_TEXT[52]}"
        return 0
    fi
    cat > /etc/sysctl.d/99-candies-sb.conf <<'SYSCTL'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
    sha256sum /etc/sysctl.d/99-candies-sb.conf > "$LIVE/.managed-bbr"
    if sysctl --system >/dev/null 2>&1; then
        info "${SB_TEXT[53]} $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo bbr)"
    else
        warn "${SB_TEXT[54]}"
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
        info "${SB_TEXT[55]}"
    else
        warn "${SB_TEXT[56]}"
    fi
}

# -----------------------
# 检查 root 权限
check_root() {
    if [ "$(id -u)" != "0" ]; then
        err "${SB_TEXT[57]}"
        err "${SB_TEXT[58]} \"\$(curl -fsSL ...)\" ${SB_TEXT[59]}"
        exit 1
    fi
}

install_panel() {
# 创建 sb 管理脚本
SB_PATH="/usr/local/bin/candies-sb"
info "${SB_TEXT[60]} $SB_PATH"

mkdir -p /usr/local/bin
panel_tmp=$(mktemp "$SB_PATH.new.XXXXXXXX")
trap 'rm -f "$panel_tmp"' EXIT
if [[ -n "${panel_source:-}" ]]; then
    [[ -f "$panel_source" ]] || { err "${SB_TEXT[61]} $panel_source"; exit 1; }
    awk '/^cat .*<<.SB_SCRIPT.$/ {inside=1; next} /^SB_SCRIPT$/ && inside {exit} inside' "$panel_source" > "$panel_tmp"
    grep -q '^action_add_protocol()' "$panel_tmp" && grep -q '^show_menu()' "$panel_tmp" ||
        { err "${SB_TEXT[62]}"; exit 1; }
else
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
            err "${SB_TEXT[0]}"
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
    echo "${OS_PRETTY:-$OS_NAME} | ${SB_TEXT[1]} $ARCH | ${SB_TEXT[2]} $PKG_MGR | init $INIT_SYS | libc $LIBC"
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
            warn "${SB_TEXT[3]}"
            warn "${SB_TEXT[4]}"
            return 0 ;;
        *)
            warn "${SB_TEXT[5]}"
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
            else err "${SB_TEXT[6]} $action sing-box"; return 1; fi ;;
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
            prompt -p "${SB_TEXT[7]} $name ${SB_TEXT[8]} ${default:-${SB_TEXT[9]}}${SB_TEXT[10]} " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "${SB_TEXT[11]}"; return 1; }
        elif ! port_available "$value"; then
            warn "${SB_TEXT[12]} $value ${SB_TEXT[13]}"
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
        prompt -p "${SB_TEXT[14]} " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "${SB_TEXT[15]}"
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
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "${SB_TEXT[16]}"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "${SB_TEXT[17]}"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "${SB_TEXT[18]}"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "${SB_TEXT[19]}"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "${SB_TEXT[20]}"
    else
        info "${SB_TEXT[21]}"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names .lang)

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
        { err "${SB_TEXT[22]}"; return 1; }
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
    [[ -z "$TX" ]] || { err "${SB_TEXT[23]}"; return 1; }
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
        err "${SB_TEXT[24]} $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "${SB_TEXT[25]}"; fi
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
        "$CONFIG_PATH" >/dev/null || { err "${SB_TEXT[26]}"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "${SB_TEXT[27]}"; return 1; }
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
    err "${SB_TEXT[28]}"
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
    info "${SB_TEXT[29]}"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "${SB_TEXT[30]}"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "${SB_TEXT[31]}"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "${SB_TEXT[32]}"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "${SB_TEXT[33]}"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "${SB_TEXT[34]} $archive"; return 1; }
    info "${SB_TEXT[35]} $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "${SB_TEXT[36]}"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "${SB_TEXT[37]} $BIN"; return 1; fi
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
        { err "${SB_TEXT[38]}"; return 1; }
    info "${SB_TEXT[39]} $BIN $version"
}
# Shell-quoted UI tables are generated separately for each executable.
set_language() {
    case "$1" in
        1|zh_CN|zh-CN) LANG_CODE=zh_CN ;;
        2|zh_TW|zh-TW) LANG_CODE=zh_TW ;;
        3|ja|ja_JP) LANG_CODE=ja ;;
        4|en|en_US) LANG_CODE=en ;;
        *) return 1 ;;
    esac
    case "$LANG_CODE" in
        zh_CN) SB_TEXT=(
            '已有另一个安装器/面板实例在运行，请等它结束'
            '内核架构'
            '包管理器'
            'NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）'
            '未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash'
            '未知 init 系统，无法'
            '请输入'
            '端口（默认'
            '随机'
            '）:'
            '找不到可用端口，请检查 ss'
            '端口'
            '无效或已被占用'
            '监听地址（默认 ::）:'
            '请输入有效的 IPv4 或 IPv6 地址'
            '证书将在 30 天内过期'
            '无效的 TLS_SNI'
            '提供的证书与私钥或域名不匹配'
            '证书无效、过期或私钥不匹配，请更换证书'
            '兼容模式将关闭部分链接的证书验证，请仅在可信环境使用'
            '默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。'
            '配置中含链接或特殊文件，已停止'
            '已有配置变更'
            '恢复未完成，请检查服务和'
            '变更已撤销，已恢复原状态'
            '无效的配置或端口'
            '配置检查失败'
            '服务或监听端口检查失败，请检查 ss -tulnp 和服务日志'
            '配置已生效，服务及监听端口检查通过'
            '缺少可信 SHA-256 摘要'
            '下载文件 SHA-256 不匹配'
            '版本格式无效'
            '无法读取发布信息'
            '找不到发布包或摘要'
            '下载并验证'
            '版本不匹配'
            '拒绝覆盖符号链接'
            '安装路径或版本验证失败'
            '已验证'
            '（端口跳跃'
            '：需在防火墙/安全组放行该 UDP 范围，并把范围端口转发到'
            '，例如：'
            '或 nft add rule inet nat prerouting udp dport'
            '）'
            '=== ShadowTLS v3（后端 SS）==='
            '（客户端需把 SS 节点套在 ShadowTLS 上：SS 端口'
            '，方法'
            '，密码见上方 SS 链接）'
            '=== HTTP 代理 ==='
            '客户端配置: /etc/sing-box/wireguard-client.conf（导入 WireGuard App 即可）'
            '未找到配置文件:'
            '未找到端口'
            '输入'
            '新端口（回车保持'
            '端口未修改'
            '端口已更新'
            '更新完成'
            '没有可以备份的配置'
            '备份校验失败'
            '备份已验证'
            '（含私钥，请妥善保管）'
            '完整备份  2) 列表  3) 校验  4) 恢复  5) 加密导出  6) 删除指定备份'
            '备份编号:'
            '输入 DELETE 确认删除'
            '备份不完整或校验失败'
            '校验通过'
            '恢复并重启服务？输入 yes 确认:'
            '加密导出需要 GnuPG'
            '已加密导出'
            '确认卸载并移除托管配置？(y/N):'
            '移除脚本生成的'
            '卸载完成，保留系统软件包及备份'
            '正在生成并显示 URI...'
            '生成 URI 失败'
            '二维码:'
            '提示: 安装 qrencode 后可在此显示链接二维码（apt/apk/yum install qrencode）'
            '无 sing-box/wg，无法生成 WireGuard 密钥'
            '复用已有 Reality 密钥对'
            '复用缓存里的 Reality 密钥对'
            'sing-box 未安装,无法生成 Reality 密钥'
            '生成 Reality 密钥对...'
            '生成 Reality 密钥失败'
            '生成 Reality ShortID 失败'
            'Reality 密钥生成结果为空'
            '请输入 Reality 的 SNI(留空默认 addons.mozilla.org):'
            'SNI 格式无效:'
            'Reality 密钥已生成'
            '缺少 jq,请先安装 jq'
            '=== 添加新协议 ==='
            '已安装'
            '未安装'
            '经典 TLS 伪装'
            'WS 可套 CDN'
            'HTTP/2 伪装，需域名+真证书'
            '套 SS 后端握手伪装'
            '账号密码'
            'HTTP 代理        ['
            '整机组网 VPN'
            '请输入要添加的协议编号(多个用空格分隔,如: 1 3,回车取消):'
            '已取消'
            'SS 已安装,跳过'
            'HY2 已安装,跳过'
            'TUIC 已安装,跳过'
            '--- VLESS 变体（多个用空格分隔）---'
            'Reality + Vision（推荐）  ['
            'TLS（自签证书）          ['
            '请选择（回车跳过）:'
            'VLESS Reality 已安装,跳过'
            'VLESS TLS 已安装,跳过'
            '无效选项:'
            '--- AnyTLS 变体（多个用空格分隔）---'
            'Reality（推荐）  ['
            'TLS（自签证书）  ['
            'AnyTLS Reality 已安装,跳过'
            'AnyTLS TLS 已安装,跳过'
            '--- Trojan 变体（多个用空格分隔）---'
            'TLS（自签证书，经典 Trojan）  ['
            'Reality（抗主动探测）          ['
            'Trojan TLS 已安装,跳过'
            'Trojan Reality 已安装,跳过'
            '--- VMess 变体（多个用空格分隔）---'
            'WS + TLS（可套 CDN）  ['
            'Reality（抗主动探测）  ['
            'VMess WS 已安装,跳过'
            'VMess Reality 已安装,跳过'
            'NaiveProxy 已安装,跳过'
            'ShadowTLS 已安装,跳过'
            'ShadowTLS 需要 SS 后端，已一并添加 SS'
            'SOCKS5 已安装,跳过'
            'HTTP 代理已安装,跳过'
            'WireGuard 已安装,跳过'
            '没有可添加的协议'
            'SS 加密方式：1) 2022-blake3-aes-128-gcm(推荐) 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 [默认1]:'
            'HY2 混淆：1) 无混淆（推荐） 2) salamander（抗 UDP 指纹）[默认1]:'
            'HY2 上行带宽上限 Mbps（回车不限速；填了弱网 Brutal 发包更稳）:'
            'HY2 下行带宽上限 Mbps（回车不限速）:'
            'HY2 端口跳跃范围（如 20000-30000，UDP 被 QoS 时跳端口；回车不启用）:'
            '跳跃范围格式无效，不启用'
            'TUIC 拥塞控制：1) bbr（推荐） 2) cubic 3) new_reno [默认1]:'
            'TUIC 0-RTT：1) 关闭（推荐防重放） 2) 开启（首包更快）[默认1]:'
            'TUIC 心跳间隔秒（回车默认 10，保活 NAT）:'
            'VLESS flow：1) xtls-rprx-vision（推荐直连最快） 2) 无 flow（兼容老客户端）[默认1]:'
            'VLESS 传输：1) TCP（推荐） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[默认1]:'
            'WS 路径（回车默认 /vless）:'
            'gRPC service_name（回车默认 GunService）:'
            'AnyTLS padding：1) 关闭（默认省流量） 2) 开启填充方案（抗指纹）[默认1]:'
            'Trojan 传输：TCP（经典模式，WS/gRPC 请用 VLESS/VMess）'
            'VMess WS 路径（回车默认 /vmess，套 CDN 时与回源一致）:'
            'NaiveProxy 必须用域名 + 真证书（自签客户端会拒绝），没有域名将跳过'
            '请输入已解析到本机的域名（回车跳过 NaiveProxy）:'
            '未提供有效域名，跳过 NaiveProxy（其他协议不受影响）'
            '证书方式：1) ACME 自动签发（需 80/443 可达） 2) 已有证书文件 [默认1]:'
            '证书 fullchain 路径:'
            '私钥 key 路径:'
            'ACME 邮箱（回车用 admin@'
            '证书或私钥无效，跳过 NaiveProxy'
            'ShadowTLS 握手伪装 SNI（回车默认 www.microsoft.com）:'
            'HTTP 代理'
            'WireGuard 密钥生成失败'
            '生成 endpoint 配置失败'
            '生成入站配置失败'
            '写入配置失败,已恢复原配置'
            '新协议已添加'
            '未找到入站:'
            '备份写入失败:'
            '已备份'
            '到'
            '没有已安装的协议'
            '=== 卸载协议（会备份凭据，之后可原样恢复）==='
            '[端口'
            '请选择要卸载的编号(多个用空格分隔，回车取消):'
            '没有可卸载的协议'
            '备份'
            '失败，跳过'
            '删除'
            '失败'
            '已卸载'
            '（凭据已备份）'
            '✅ 卸载完成。备份在 /etc/sing-box/.removed/，用菜单里的“恢复已卸载协议”可原样装回（端口、密码、密钥都不变）。'
            '没有已卸载的协议备份（'
            '为空）'
            '=== 恢复已卸载协议（端口、密码、密钥原样恢复）==='
            '[已安装，跳过]'
            '，卸载于'
            '请选择要恢复的编号(多个用空格分隔，回车取消):'
            '没有可恢复的协议'
            '备份不存在:'
            '已安装，跳过'
            '已被占用，请输入'
            '的新端口（留空取消）:'
            '已跳过'
            '端口无效或已占用'
            '恢复'
            '已恢复'
            '（端口'
            '，凭据不变）'
            '✅ 恢复完成。'
            '=== 切换协议变体（端口、密码、密钥尽量保留）==='
            'VLESS Reality → VLESS TLS（端口'
            '不变，UUID 不变）'
            'VLESS TLS → VLESS Reality（端口'
            'AnyTLS Reality → AnyTLS TLS（端口'
            '不变，账号密码不变）'
            'AnyTLS TLS → AnyTLS Reality（端口'
            'HY2：去掉 salamander 混淆（端口、密码不变）'
            'HY2：加上 salamander 混淆（端口、密码不变）'
            'TUIC：切换拥塞控制（当前'
            '，端口、账号不变）'
            'SS：切换加密方式（当前'
            '，端口不变，密码会重新生成）'
            'Trojan TLS → Trojan Reality（端口'
            '不变，密码不变）'
            'Trojan Reality → Trojan TLS（端口'
            'VMess WS+TLS → VMess Reality（端口'
            'VMess Reality → VMess WS+TLS（端口'
            '没有可切换的协议'
            '请选择要切换的编号（回车取消）:'
            'VLESS TLS 已安装，不能切换（会重复）'
            'VLESS Reality 已安装，不能切换（会重复）'
            'AnyTLS TLS 已安装，不能切换（会重复）'
            'AnyTLS Reality 已安装，不能切换（会重复）'
            'Trojan TLS 已安装，不能切换（会重复）'
            'Trojan Reality 已安装，不能切换（会重复）'
            'VMess WS 已安装，不能切换（会重复）'
            'VMess Reality 已安装，不能切换（会重复）'
            '切换失败'
            '已切换：VLESS Reality → VLESS TLS（端口'
            '，UUID 不变）'
            '已切换：VLESS TLS → VLESS Reality（端口'
            '已切换：AnyTLS Reality → AnyTLS TLS（端口'
            '，账号密码不变）'
            '已切换：AnyTLS TLS → AnyTLS Reality（端口'
            '已切换：HY2 去掉 salamander 混淆'
            '已切换：HY2 加上 salamander 混淆'
            'TUIC 拥塞控制：1) bbr 2) cubic 3) new_reno（当前'
            '）[默认1]:'
            '已切换：TUIC 拥塞控制 →'
            'SS 加密方式：1) 2022-blake3-aes-128-gcm 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305（当前'
            '已切换：SS 加密方式 →'
            '（密码已重新生成，客户端需用新链接）'
            '已切换：Trojan TLS → Trojan Reality（端口'
            '，密码不变）'
            '已切换：Trojan Reality → Trojan TLS（端口'
            '已切换：VMess WS+TLS → VMess Reality（端口'
            'VMess WS 路径（回车默认 /vmess）:'
            '已切换：VMess Reality → VMess WS+TLS（端口'
            '未知切换目标:'
            '✅ 切换完成。'
            '未检测到 SS 协议,需要先部署 SS 作为入站'
            '是否现在部署 SS 协议?(y/N):'
            '开始部署 SS 协议...'
            '取消生成线路机脚本'
            '线路机脚本已保存'
            '，内含凭据，请安全传输并在使用后删除'
            '缺少 ss 命令（iproute2）'
            '=== 实时连接（sing-box 各协议端口）==='
            '：连接'
            '来源'
            'sing-box 进程连接明细（前 30 条）:'
            '（无）'
            '语言已保存'
            'Candies Sing-box 管理面板 (快捷指令candies-sb)'
            '查看协议链接'
            '查看配置文件路径'
            '编辑配置文件'
            '添加新协议'
            '卸载协议（备份凭据，可恢复）'
            '恢复已卸载协议（凭据不变）'
            '切换协议变体（保留端口凭据）'
            '重置'
            '启动服务'
            '停止服务'
            '重启服务'
            '查看状态'
            '更新 sing-box'
            '生成线路机脚本(出口为本机ss协议)'
            '卸载 sing-box'
            '查看实时连接'
            '完整备份、校验、恢复、加密导出'
            '切换语言'
            '退出'
            '请输入选项:'
            '已启动'
            '已停止'
            '已重启'
            '操作未完成'
        ) ;;
        zh_TW) SB_TEXT=(
            '已有另一個安裝程式/面板例項在執行，請等它結束'
            '核心架構'
            '包管理器'
            'NixOS 建議宣告式安裝：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '指令碼將改用官方 tar.gz 直裝二進位制到 /usr/local/bin（重啟/重建系統後可能需重灌）'
            '未知包管理器，略過依賴安裝，請確認已有 curl/openssl/jq/bash'
            '未知 init 系統，無法'
            '請輸入'
            '連接埠（預設'
            '隨機'
            '）:'
            '找不到可用連接埠，請檢查 ss'
            '連接埠'
            '無效或已被佔用'
            '監聽位址（預設 ::）:'
            '請輸入有效的 IPv4 或 IPv6 位址'
            '憑證將在 30 天內過期'
            '無效的 TLS_SNI'
            '提供的憑證與私鑰或網域名稱不匹配'
            '憑證無效、過期或私鑰不匹配，請更換憑證'
            '相容模式將關閉部分連結的憑證驗證，請僅在可信環境使用'
            '預設啟用憑證驗證。使用自簽憑證時，請在用戶端信任憑證或固定指紋。'
            '設定中含連結或特殊檔案，已停止'
            '已有設定變更'
            '還原未完成，請檢查服務和'
            '變更已撤銷，已還原原狀態'
            '無效的設定或連接埠'
            '設定檢查失敗'
            '服務或監聽連接埠檢查失敗，請檢查 ss -tulnp 和服務記錄'
            '設定已生效，服務及監聽連接埠檢查透過'
            '缺少可信 SHA-256 摘要'
            '下載檔案 SHA-256 不匹配'
            '版本格式無效'
            '無法讀取釋出資訊'
            '找不到釋出包或摘要'
            '下載並驗證'
            '版本不匹配'
            '拒絕覆蓋符號連結'
            '安裝路徑或版本驗證失敗'
            '已驗證'
            '（連接埠跳躍'
            '：需在防火牆/安全組放行該 UDP 範圍，並把範圍連接埠轉發到'
            '，例如：'
            '或 nft add rule inet nat prerouting udp dport'
            '）'
            '=== ShadowTLS v3（後端 SS）==='
            '（用戶端需把 SS 節點套在 ShadowTLS 上：SS 連接埠'
            '，方法'
            '，密碼見上方 SS 連結）'
            '=== HTTP 代理 ==='
            '用戶端設定: /etc/sing-box/wireguard-client.conf（匯入 WireGuard App 即可）'
            '未找到設定檔:'
            '未找到連接埠'
            '輸入'
            '新連接埠（按 Enter 保持'
            '連接埠未修改'
            '連接埠已更新'
            '更新完成'
            '沒有可以備份的設定'
            '備份驗證失敗'
            '備份已驗證'
            '（含私鑰，請妥善保管）'
            '完整備份 2) 列表 3) 驗證 4) 還原 5) 加密匯出 6) 刪除指定備份'
            '備份編號:'
            '輸入 DELETE 確認刪除'
            '備份不完整或驗證失敗'
            '驗證透過'
            '還原並重啟服務？輸入 yes 確認:'
            '加密匯出需要 GnuPG'
            '已加密匯出'
            '確認移除並移除託管設定？(y/N):'
            '移除指令碼產生的'
            '移除完成，保留系統軟體包及備份'
            '正在產生並顯示 URI...'
            '產生 URI 失敗'
            '二維碼:'
            '提示: 安裝 qrencode 後可在此顯示連結二維碼（apt/apk/yum install qrencode）'
            '無 sing-box/wg，無法產生 WireGuard 金鑰'
            '沿用已有 Reality 金鑰組'
            '沿用快取裡的 Reality 金鑰組'
            'sing-box 未安裝,無法產生 Reality 金鑰'
            '產生 Reality 金鑰組...'
            '產生 Reality 金鑰失敗'
            '產生 Reality ShortID 失敗'
            'Reality 金鑰產生結果為空'
            '請輸入 Reality 的 SNI(留空預設 addons.mozilla.org):'
            'SNI 格式無效:'
            'Reality 金鑰已產生'
            '缺少 jq,請先安裝 jq'
            '=== 新增協定 ==='
            '已安裝'
            '未安裝'
            '經典 TLS 偽裝'
            'WS 可套 CDN'
            'HTTP/2 偽裝，需網域名稱+受信任的憑證'
            '套 SS 後端握手偽裝'
            '帳號密碼'
            'HTTP 代理    ['
            '整機組網 VPN'
            '請輸入要新增的協定編號(多個用空白分隔,如: 1 3,按 Enter 取消):'
            '已取消'
            'SS 已安裝,略過'
            'HY2 已安裝,略過'
            'TUIC 已安裝,略過'
            '--- VLESS 變體（多個用空白分隔）---'
            'Reality + Vision（推薦） ['
            'TLS（自簽憑證）     ['
            '請選擇（按 Enter 略過）:'
            'VLESS Reality 已安裝,略過'
            'VLESS TLS 已安裝,略過'
            '無效選項:'
            '--- AnyTLS 變體（多個用空白分隔）---'
            'Reality（推薦） ['
            'TLS（自簽憑證） ['
            'AnyTLS Reality 已安裝,略過'
            'AnyTLS TLS 已安裝,略過'
            '--- Trojan 變體（多個用空白分隔）---'
            'TLS（自簽憑證，經典 Trojan） ['
            'Reality（抗主動探測）     ['
            'Trojan TLS 已安裝,略過'
            'Trojan Reality 已安裝,略過'
            '--- VMess 變體（多個用空白分隔）---'
            'WS + TLS（可套 CDN） ['
            'Reality（抗主動探測） ['
            'VMess WS 已安裝,略過'
            'VMess Reality 已安裝,略過'
            'NaiveProxy 已安裝,略過'
            'ShadowTLS 已安裝,略過'
            'ShadowTLS 需要 SS 後端，已一併新增 SS'
            'SOCKS5 已安裝,略過'
            'HTTP 代理已安裝,略過'
            'WireGuard 已安裝,略過'
            '沒有可新增的協定'
            'SS 加密方式：1) 2022-blake3-aes-128-gcm(推薦) 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 [預設1]:'
            'HY2 混淆：1) 無混淆（推薦） 2) salamander（抗 UDP 指紋）[預設1]:'
            'HY2 上行頻寬上限 Mbps（按 Enter 不限速；填了弱網 Brutal 發包更穩）:'
            'HY2 下行頻寬上限 Mbps（按 Enter 不限速）:'
            'HY2 連接埠跳躍範圍（如 20000-30000，UDP 被 QoS 時跳連接埠；按 Enter 不啟用）:'
            '跳躍範圍格式無效，不啟用'
            'TUIC 壅塞控制：1) bbr（推薦） 2) cubic 3) new_reno [預設1]:'
            'TUIC 0-RTT：1) 關閉（推薦防重放） 2) 開啟（首包更快）[預設1]:'
            'TUIC 心跳間隔秒（按 Enter 預設 10，保活 NAT）:'
            'VLESS flow：1) xtls-rprx-vision（推薦直連最快） 2) 無 flow（相容老用戶端）[預設1]:'
            'VLESS 傳輸：1) TCP（推薦） 2) WebSocket（可套 CDN） 3) gRPC（可套 CDN）[預設1]:'
            'WS 路徑（按 Enter 預設 /vless）:'
            'gRPC service_name（按 Enter 預設 GunService）:'
            'AnyTLS padding：1) 關閉（預設省流量） 2) 開啟填充方案（抗指紋）[預設1]:'
            'Trojan 傳輸：TCP（經典模式，WS/gRPC 請用 VLESS/VMess）'
            'VMess WS 路徑（按 Enter 預設 /vmess，套 CDN 時與回源一致）:'
            'NaiveProxy 必須用網域名稱 + 受信任的憑證（自簽用戶端會拒絕），沒有網域名稱將略過'
            '請輸入已解析到本機的網域名稱（按 Enter 略過 NaiveProxy）:'
            '未提供有效網域名稱，略過 NaiveProxy（其他協定不受影響）'
            '憑證方式：1) ACME 自動簽發（需 80/443 可達） 2) 已有憑證檔案 [預設1]:'
            '憑證 fullchain 路徑:'
            '私鑰 key 路徑:'
            'ACME 郵箱（按 Enter 用 admin@'
            '憑證或私鑰無效，略過 NaiveProxy'
            'ShadowTLS 握手偽裝 SNI（按 Enter 預設 www.microsoft.com）:'
            'HTTP 代理'
            'WireGuard 金鑰產生失敗'
            '產生 endpoint 設定失敗'
            '產生入站設定失敗'
            '寫入設定失敗,已還原原設定'
            '新協定已新增'
            '未找到入站:'
            '備份寫入失敗:'
            '已備份'
            '到'
            '沒有已安裝的協定'
            '=== 移除協定（會備份認證資訊，之後可原樣還原）==='
            '[連接埠'
            '請選擇要移除的編號(多個用空白分隔，按 Enter 取消):'
            '沒有可移除的協定'
            '備份'
            '失敗，略過'
            '刪除'
            '失敗'
            '已移除'
            '（認證資訊已備份）'
            '✅ 移除完成。備份在 /etc/sing-box/.removed/，用選單裡的“還原已移除協定”可原樣裝回（連接埠、密碼、金鑰都不變）。'
            '沒有已移除的協定備份（'
            '為空）'
            '=== 還原已移除協定（連接埠、密碼、金鑰原樣還原）==='
            '[已安裝，略過]'
            '，移除於'
            '請選擇要還原的編號(多個用空白分隔，按 Enter 取消):'
            '沒有可還原的協定'
            '備份不存在:'
            '已安裝，略過'
            '已被佔用，請輸入'
            '的新連接埠（留空取消）:'
            '已略過'
            '連接埠無效或已佔用'
            '還原'
            '已還原'
            '（連接埠'
            '，認證資訊不變）'
            '✅ 還原完成。'
            '=== 切換協定變體（連接埠、密碼、金鑰儘量保留）==='
            'VLESS Reality → VLESS TLS（連接埠'
            '不變，UUID 不變）'
            'VLESS TLS → VLESS Reality（連接埠'
            'AnyTLS Reality → AnyTLS TLS（連接埠'
            '不變，帳號密碼不變）'
            'AnyTLS TLS → AnyTLS Reality（連接埠'
            'HY2：去掉 salamander 混淆（連接埠、密碼不變）'
            'HY2：加上 salamander 混淆（連接埠、密碼不變）'
            'TUIC：切換壅塞控制（目前'
            '，連接埠、帳號不變）'
            'SS：切換加密方式（目前'
            '，連接埠不變，密碼會重新產生）'
            'Trojan TLS → Trojan Reality（連接埠'
            '不變，密碼不變）'
            'Trojan Reality → Trojan TLS（連接埠'
            'VMess WS+TLS → VMess Reality（連接埠'
            'VMess Reality → VMess WS+TLS（連接埠'
            '沒有可切換的協定'
            '請選擇要切換的編號（按 Enter 取消）:'
            'VLESS TLS 已安裝，不能切換（會重複）'
            'VLESS Reality 已安裝，不能切換（會重複）'
            'AnyTLS TLS 已安裝，不能切換（會重複）'
            'AnyTLS Reality 已安裝，不能切換（會重複）'
            'Trojan TLS 已安裝，不能切換（會重複）'
            'Trojan Reality 已安裝，不能切換（會重複）'
            'VMess WS 已安裝，不能切換（會重複）'
            'VMess Reality 已安裝，不能切換（會重複）'
            '切換失敗'
            '已切換：VLESS Reality → VLESS TLS（連接埠'
            '，UUID 不變）'
            '已切換：VLESS TLS → VLESS Reality（連接埠'
            '已切換：AnyTLS Reality → AnyTLS TLS（連接埠'
            '，帳號密碼不變）'
            '已切換：AnyTLS TLS → AnyTLS Reality（連接埠'
            '已切換：HY2 去掉 salamander 混淆'
            '已切換：HY2 加上 salamander 混淆'
            'TUIC 壅塞控制：1) bbr 2) cubic 3) new_reno（目前'
            '）[預設1]:'
            '已切換：TUIC 壅塞控制 →'
            'SS 加密方式：1) 2022-blake3-aes-128-gcm 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305（目前'
            '已切換：SS 加密方式 →'
            '（密碼已重新產生，用戶端需用新連結）'
            '已切換：Trojan TLS → Trojan Reality（連接埠'
            '，密碼不變）'
            '已切換：Trojan Reality → Trojan TLS（連接埠'
            '已切換：VMess WS+TLS → VMess Reality（連接埠'
            'VMess WS 路徑（按 Enter 預設 /vmess）:'
            '已切換：VMess Reality → VMess WS+TLS（連接埠'
            '未知切換目標:'
            '✅ 切換完成。'
            '未檢測到 SS 協定,需要先部署 SS 作為入站'
            '是否現在部署 SS 協定?(y/N):'
            '開始部署 SS 協定...'
            '取消產生中繼伺服器指令碼'
            '中繼伺服器指令碼已儲存'
            '，內含認證資訊，請安全傳輸並在使用後刪除'
            '缺少 ss 命令（iproute2）'
            '=== 即時連線（sing-box 各協定連接埠）==='
            '：連線'
            '來源'
            'sing-box 程序連線明細（前 30 條）:'
            '（無）'
            '語言已儲存'
            'Candies Sing-box 管理面板 (快捷指令candies-sb)'
            '檢視協定連結'
            '檢視設定檔路徑'
            '編輯設定檔'
            '新增協定'
            '移除協定（備份認證資訊，可還原）'
            '還原已移除協定（認證資訊不變）'
            '切換協定變體（保留連接埠認證資訊）'
            '重設'
            '啟動服務'
            '停止服務'
            '重啟服務'
            '檢視狀態'
            '更新 sing-box'
            '產生中繼伺服器指令碼(出口為本機ss協定)'
            '移除 sing-box'
            '檢視即時連線'
            '完整備份、驗證、還原、加密匯出'
            '切換語言'
            '退出'
            '請輸入選項:'
            '已啟動'
            '已停止'
            '已重啟'
            '操作未完成'
        ) ;;
        ja) SB_TEXT=(
            '別のインストーラーまたは管理パネルが実行中です。終了するまでお待ちください。'
            'アーキテクチャ'
            'パッケージ管理'
            'NixOS では environment.systemPackages に sing-box curl jq openssl を追加するか、nix-env -iA nixpkgs.sing-box を使用してください。'
            '公式 tar.gz を /usr/local/bin に配置します。再起動や再構築後は再インストールが必要な場合があります。'
            '不明なパッケージ管理システムです。curl、openssl、jq、Bash を確認してください。'
            '不明な init システムです。実行できません'
            '入力'
            'ポート（既定値'
            'ランダム'
            '）:'
            '空きポートが見つかりません。ss を確認してください。'
            'ポート'
            'は無効または使用中です'
            '待ち受けアドレス [::]:'
            '有効な IPv4 または IPv6 アドレスを入力してください'
            '証明書は 30 日以内に期限切れになります'
            'TLS_SNI が無効です'
            '証明書が秘密鍵またはドメインと一致しません'
            '証明書と秘密鍵の有効期限および組み合わせを確認し、交換してください。'
            '互換モードでは一部のリンクで証明書検証が無効になります。信頼できる環境でのみ使用してください。'
            '証明書検証は有効です。自己署名の場合、クライアントで証明書を信頼するかフィンガープリントを固定してください。'
            '設定にリンクまたは特殊ファイルがあるため中止します。'
            '設定変更が進行中です'
            '復旧が完了していません。サービスと次の場所を確認してください'
            '変更を取り消し、元の状態を復元しました。'
            '設定またはポートが無効です'
            '設定の検証に失敗しました'
            'サービスまたは待ち受けポートの確認に失敗しました。ss -tulnp とサービスログを確認してください。'
            '設定を適用し、サービスと待ち受けポートの動作を確認しました。'
            '信頼できる SHA-256 ハッシュがありません'
            'ダウンロードしたファイルの SHA-256 が一致しません'
            'バージョン形式が無効です'
            'リリース情報を取得できません'
            'リリースファイルまたはハッシュが見つかりません'
            'ダウンロードと検証中'
            'バージョンが一致しません'
            'シンボリックリンクは上書きできません'
            'インストール先またはバージョンの検証に失敗しました'
            '検証済み'
            '（ポートホッピング'
            ': この UDP 範囲を許可して転送してください。転送先ポート'
            '、例:'
            'または nft add rule inet nat prerouting udp dport'
            '）'
            '=== ShadowTLS v3（SS バックエンド）==='
            '（ShadowTLS で SS プロファイルを使用。SS ポート'
            '、暗号方式'
            '、パスワードは上記の SS リンクを参照）'
            '=== HTTP プロキシ ==='
            '/etc/sing-box/wireguard-client.conf を WireGuard にインポートしてください。'
            '設定ファイルが見つかりません:'
            'ポートが見つかりません'
            '入力'
            '新しいポート（Enter で維持'
            'ポートは変更されていません'
            'ポートを変更しました'
            '更新が完了しました'
            'バックアップする設定がありません'
            'バックアップの検証に失敗しました'
            '検証済みバックアップ'
            '（秘密鍵を含みます。安全に保管してください）'
            '完全バックアップ  2) 一覧  3) 検証  4) 復元  5) 暗号化エクスポート  6) 削除'
            'バックアップ番号:'
            '削除するには DELETE と入力してください。対象'
            'バックアップが不完全か検証に失敗しました'
            '検証に成功しました'
            '設定を復元して再起動しますか？ 確認のため yes と入力:'
            '暗号化エクスポートには GnuPG が必要です'
            '暗号化ファイルの保存先'
            'アンインストールして管理対象の設定を削除しますか？ (y/N):'
            '自動生成したファイルを削除しますか？'
            'アンインストールしました。システムパッケージは保持しました。バックアップ:'
            'リンクを生成中...'
            'リンクの生成に失敗しました'
            'QR コード:'
            'QR コードの表示には qrencode をインストールしてください（apt/apk/yum install qrencode）。'
            'WireGuard 鍵の生成には sing-box または wg が必要です'
            '既存の Reality 鍵ペアを再利用します'
            '保存済みの Reality 鍵ペアを再利用します'
            'Reality 鍵の生成には sing-box が必要です'
            'Reality 鍵ペアを生成中...'
            'Reality 鍵を生成できませんでした'
            'Reality ShortID を生成できませんでした'
            'Reality 鍵の生成結果が空です'
            'Reality SNI [addons.mozilla.org]:'
            '無効な SNI:'
            'Reality 鍵を生成しました'
            'jq が必要です。先にインストールしてください。'
            '=== プロトコルの追加 ==='
            'インストール済み'
            '未インストール'
            '標準の TLS'
            'CDN 対応の WS'
            'HTTP/2、ドメインと信頼できる証明書が必要'
            'SS をバックエンドとする TLS ハンドシェイク'
            'ユーザー名とパスワード'
            'HTTP プロキシ        ['
            '端末全体の VPN'
            '追加する番号をスペース区切りで入力してください（例 1 3、Enter でキャンセル）:'
            'キャンセルしました'
            'SS はインストール済みのためスキップします'
            'HY2 はインストール済みのためスキップします'
            'TUIC はインストール済みのためスキップします'
            '--- VLESS の種類（複数選択はスペース区切り）---'
            'Reality + Vision（推奨）  ['
            'TLS（自己署名）          ['
            '種類を選択してください（Enter でスキップ）:'
            'VLESS Reality はインストール済みのためスキップします'
            'VLESS TLS はインストール済みのためスキップします'
            '無効な選択:'
            '--- AnyTLS の種類（複数選択はスペース区切り）---'
            'Reality（推奨）  ['
            'TLS（自己署名）  ['
            'AnyTLS Reality はインストール済みのためスキップします'
            'AnyTLS TLS はインストール済みのためスキップします'
            '--- Trojan の種類（複数選択はスペース区切り）---'
            'TLS（自己署名、標準の Trojan）  ['
            'Reality          ['
            'Trojan TLS はインストール済みのためスキップします'
            'Trojan Reality はインストール済みのためスキップします'
            '--- VMess の種類（複数選択はスペース区切り）---'
            'WS + TLS（CDN 対応）  ['
            'Reality  ['
            'VMess WS はインストール済みのためスキップします'
            'VMess Reality はインストール済みのためスキップします'
            'NaiveProxy はインストール済みのためスキップします'
            'ShadowTLS はインストール済みのためスキップします'
            'ShadowTLS に必要な Shadowsocks も追加しました。'
            'SOCKS5 はインストール済みのためスキップします'
            'HTTP proxy已安装,跳过 はインストール済みのためスキップします'
            'WireGuard はインストール済みのためスキップします'
            '追加できるプロトコルはありません'
            'SS 暗号方式: 1) 2022-blake3-aes-128-gcm（推奨） 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 [1]:'
            'HY2 難読化: 1) なし（推奨） 2) salamander [1]:'
            'HY2 上り上限 Mbps（Enter で無制限）:'
            'HY2 下り上限 Mbps（Enter で無制限）:'
            'HY2 ポート範囲（例 20000-30000、Enter で無効）:'
            '範囲が無効なためポートホッピングを無効にしました。'
            'TUIC 輻輳制御: 1) bbr（推奨） 2) cubic 3) new_reno [1]:'
            'TUIC 0-RTT: 1) 無効（推奨） 2) 有効（リプレイのリスクあり） [1]:'
            'TUIC ハートビート間隔（秒）[10]:'
            'VLESS フロー: 1) xtls-rprx-vision（推奨） 2) なし（旧クライアント向け） [1]:'
            'VLESS トランスポート: 1) TCP（推奨） 2) WebSocket 3) gRPC [1]:'
            'WS パス [/vless]:'
            'gRPC サービス名 [GunService]:'
            'AnyTLS パディング: 1) 無効 2) 有効（通信量増加） [1]:'
            'Trojan は TCP を使用します。WS や gRPC には VLESS または VMess を使用してください。'
            'VMess WS パス（CDN 使用時はオリジンと合わせてください）[/vmess]:'
            'NaiveProxy にはドメインと信頼できる証明書が必要です。ない場合はスキップしてください。'
            'このサーバーを指すドメインを入力してください（Enter で NaiveProxy をスキップ）:'
            '有効なドメインがないため NaiveProxy のみスキップします。'
            '証明書: 1) ACME（80/443 番ポートへのアクセスが必要） 2) 既存のファイル [1]:'
            '証明書チェーンのパス:'
            '秘密鍵のパス:'
            'ACME メールアドレス（既定値 admin@'
            '証明書または鍵が無効なため NaiveProxy をスキップします。'
            'ShadowTLS ハンドシェイク SNI [www.microsoft.com]:'
            'HTTP プロキシ'
            'WireGuard の鍵を生成できませんでした'
            'エンドポイント設定を生成できませんでした'
            '受信設定を生成できませんでした'
            '設定の書き込みに失敗しました。元の設定を維持します。'
            'プロトコルを追加しました'
            '受信設定が見つかりません:'
            'バックアップの書き込みに失敗:'
            'バックアップ済み'
            '保存先'
            'インストール済みのプロトコルがありません'
            '=== プロトコルを削除し認証情報をバックアップ ==='
            '[ポート'
            '削除する番号をスペース区切りで入力してください（Enter でキャンセル）:'
            '削除できるプロトコルはありません'
            'バックアップ'
            'に失敗したためスキップします'
            '削除'
            'に失敗しました'
            '削除しました'
            '（認証情報を保存済み）'
            '✅ 削除しました。「プロトコルの復元」で /etc/sing-box/.removed/ から元のポートと認証情報を復元できます。'
            'プロトコルのバックアップがありません（'
            'は空です）'
            '=== 元のポートと認証情報でプロトコルを復元 ==='
            '[インストール済み、スキップ]'
            '、削除日時'
            '復元する番号をスペース区切りで入力してください（Enter でキャンセル）:'
            '復元できるプロトコルはありません'
            'バックアップが見つかりません:'
            'はインストール済みのためスキップします'
            'は使用中です。入力'
            'の新しいポート（空欄でキャンセル）:'
            'スキップしました'
            'ポートが無効または使用中です'
            '復元'
            '復元しました'
            '（ポート'
            '、認証情報は変更なし）'
            '✅ 復元しました。'
            '=== 認証情報を可能な限り保持して種類を変更 ==='
            'VLESS Reality → VLESS TLS（ポート'
            'と UUID を維持）'
            'VLESS TLS → VLESS Reality（ポート'
            'AnyTLS Reality → AnyTLS TLS（ポート'
            'と認証情報を維持）'
            'AnyTLS TLS → AnyTLS Reality（ポート'
            'HY2: salamander を解除（ポートとパスワードを維持）'
            'HY2: salamander を有効化（ポートとパスワードを維持）'
            'TUIC: 輻輳制御を変更（現在'
            '、ポートとアカウントを維持）'
            'SS: 暗号方式を変更（現在'
            '、ポートを維持、パスワードは再生成）'
            'Trojan TLS → Trojan Reality（ポート'
            'とパスワードを維持）'
            'Trojan Reality → Trojan TLS（ポート'
            'VMess WS+TLS → VMess Reality（ポート'
            'VMess Reality → VMess WS+TLS（ポート'
            '変更できる種類がありません'
            '番号を選択してください（Enter でキャンセル）:'
            'VLESS TLS はインストール済みのため変更できません。'
            'VLESS Reality はインストール済みのため変更できません。'
            'AnyTLS TLS はインストール済みのため変更できません。'
            'AnyTLS Reality はインストール済みのため変更できません。'
            'Trojan TLS はインストール済みのため変更できません。'
            'Trojan Reality はインストール済みのため変更できません。'
            'VMess WS はインストール済みのため変更できません。'
            'VMess Reality はインストール済みのため変更できません。'
            '種類の変更に失敗しました'
            '変更済み: VLESS Reality → VLESS TLS（ポート'
            '、UUID は変更なし）'
            '変更済み: VLESS TLS → VLESS Reality（ポート'
            '変更済み: AnyTLS Reality → AnyTLS TLS（ポート'
            '、認証情報は変更なし）'
            '変更済み: AnyTLS TLS → AnyTLS Reality（ポート'
            'HY2: salamander を無効にしました'
            'HY2: salamander を有効にしました'
            'TUIC 輻輳制御: 1) bbr 2) cubic 3) new_reno（現在'
            '）[1]:'
            'TUIC 輻輳制御を変更 →'
            'SS 暗号方式: 1) 2022-blake3-aes-128-gcm 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305（現在'
            'SS 暗号方式を変更 →'
            '(パスワードを再生成しました。クライアントのリンクを更新してください)'
            '変更済み: Trojan TLS → Trojan Reality（ポート'
            '、パスワードは変更なし）'
            '変更済み: Trojan Reality → Trojan TLS（ポート'
            '変更済み: VMess WS+TLS → VMess Reality（ポート'
            'VMess WS パス [/vmess]:'
            '変更済み: VMess Reality → VMess WS+TLS（ポート'
            '不明な切り替え先:'
            '✅ 種類を変更しました。'
            'SS の受信設定が必要です。まだインストールされていません。'
            '今すぐ SS をインストールしますか？ (y/N):'
            'SS をインストール中...'
            '中継用スクリプトの作成をキャンセルしました'
            '中継用スクリプトの保存先'
            '。認証情報を含みます。安全に転送し、使用後に削除してください。'
            'ss コマンドが必要です（iproute2）'
            '=== sing-box ポート別の現在の接続 ==='
            ': 接続数'
            '接続元'
            'sing-box 接続の詳細（先頭 30 行）:'
            '（なし）'
            '言語を保存しました'
            'Candies Sing-box 管理パネル（candies-sb）'
            '接続リンクを表示'
            '設定ファイルのパスを表示'
            '設定を編集'
            'プロトコルの追加'
            'プロトコルの削除と認証情報の保存'
            'プロトコルの復元（認証情報を維持）'
            'プロトコルの種類を変更'
            '変更'
            'サービスを開始'
            'サービスを停止'
            'サービスを再起動'
            'サービスの状態を表示'
            'sing-box を更新'
            '中継インストーラーを生成（このサーバーの SS を使用）'
            'sing-box をアンインストール'
            '現在の接続を表示'
            'バックアップ、検証、復元、暗号化エクスポート'
            '言語を変更'
            '終了'
            '番号を選択してください:'
            'サービスを開始しました'
            'サービスを停止しました'
            'サービスを再起動しました'
            '操作が完了しませんでした'
        ) ;;
        en) SB_TEXT=(
            'Another installer or panel is running. Wait for it to finish.'
            architecture
            packages
            'On NixOS, add sing-box curl jq openssl to environment.systemPackages or use nix-env -iA nixpkgs.sing-box.'
            'Installing the official tar.gz under /usr/local/bin. You may need to reinstall after reboot or rebuild.'
            'Unknown package manager. Check curl, openssl, jq and Bash manually.'
            'Unknown init system. Cannot run'
            Enter
            'port (default'
            random
            '):'
            'No available port found. Check ss.'
            port
            'is invalid or already in use'
            'Listen address [::]:'
            'Enter a valid IPv4 or IPv6 address'
            'Certificate expires within 30 days'
            'Invalid TLS_SNI'
            'Certificate does not match the key or domain'
            'Replace the invalid, expired or mismatched certificate and key.'
            'Compatibility mode disables verification for some links. Use only in a trusted environment.'
            'Verification is on. For self-signed certificates, trust the certificate or pin its fingerprint on the client.'
            'A symlink or special file was found in the configuration. Stopping.'
            'A configuration change is already in progress'
            'Recovery incomplete. Check the service and'
            'Changes reverted. Previous state restored.'
            'Invalid configuration or port'
            'Configuration check failed'
            'Service or listener check failed. Check ss -tulnp and service logs.'
            'Configuration applied. Service and listener checks passed.'
            'No trusted SHA-256 digest available'
            'Downloaded file failed SHA-256 verification'
            'Invalid version format'
            'Cannot read release metadata'
            'Missing release file or digest'
            'Downloading and verifying'
            'Version mismatch'
            'Refusing to overwrite symlink'
            'Installation path or version check failed'
            Verified
            '(Port hopping'
            ': allow this UDP range and forward it to port'
            ', for example:'
            'or nft add rule inet nat prerouting udp dport'
            ')'
            '=== ShadowTLS v3 (SS backend) ==='
            '(Use the SS profile with ShadowTLS. SS port'
            ', cipher'
            ', password in the SS link above)'
            '=== HTTP proxy ==='
            'Import /etc/sing-box/wireguard-client.conf into WireGuard.'
            'Configuration file not found:'
            'Port not found'
            Enter
            'new port (Enter to keep'
            'Port unchanged'
            'Port updated'
            'Update complete'
            'No configuration to back up'
            'Backup verification failed'
            'Verified backup'
            '(contains private keys, store securely)'
            'Full backup  2) List  3) Verify  4) Restore  5) Encrypted export  6) Delete backup'
            'Backup number:'
            'Type DELETE to confirm removal of'
            'Backup is incomplete or failed verification'
            'Verification passed'
            'Restore and restart the service? Type yes to confirm:'
            'Encrypted export requires GnuPG'
            'Encrypted export saved to'
            'Uninstall and remove managed settings? (y/N):'
            'Remove this generated file:'
            'Uninstalled. System packages retained. Backup:'
            'Generating links...'
            'Failed to generate links'
            'QR code:'
            'Install qrencode to display QR codes (apt/apk/yum install qrencode).'
            'WireGuard key generation requires sing-box or wg'
            'Reusing existing Reality key pair'
            'Reusing cached Reality key pair'
            'Install sing-box before generating Reality keys'
            'Generating Reality key pair...'
            'Could not generate Reality keys'
            'Could not generate Reality ShortID'
            'Empty Reality key material'
            'Reality SNI [addons.mozilla.org]:'
            'Invalid SNI:'
            'Reality keys generated'
            'jq is required. Install it first.'
            '=== Add protocols ==='
            Installed
            'Not installed'
            'Classic TLS'
            'WS with CDN support'
            'HTTP/2, requires a domain and trusted certificate'
            'TLS handshake with an SS backend'
            'Username and password'
            'HTTP proxy        ['
            'Device-wide VPN'
            'Enter protocol numbers to add (space-separated, e.g. 1 3, Enter to cancel):'
            Cancelled
            'SS already installed, skipping'
            'HY2 already installed, skipping'
            'TUIC already installed, skipping'
            '--- VLESS variants (separate numbers with spaces) ---'
            'Reality + Vision (recommended)  ['
            'TLS (self-signed)          ['
            'Select a variant (Enter to skip):'
            'VLESS Reality already installed, skipping'
            'VLESS TLS already installed, skipping'
            'Invalid choice:'
            '--- AnyTLS variants (separate numbers with spaces) ---'
            'Reality (recommended)  ['
            'TLS (self-signed)  ['
            'AnyTLS Reality already installed, skipping'
            'AnyTLS TLS already installed, skipping'
            '--- Trojan variants (separate numbers with spaces) ---'
            'TLS (self-signed, classic Trojan)  ['
            'Reality          ['
            'Trojan TLS already installed, skipping'
            'Trojan Reality already installed, skipping'
            '--- VMess variants (separate numbers with spaces) ---'
            'WS + TLS (CDN support)  ['
            'Reality  ['
            'VMess WS already installed, skipping'
            'VMess Reality already installed, skipping'
            'NaiveProxy already installed, skipping'
            'ShadowTLS already installed, skipping'
            'Added Shadowsocks as the required backend for ShadowTLS.'
            'SOCKS5 already installed, skipping'
            'HTTP proxy已安装,跳过 already installed, skipping'
            'WireGuard already installed, skipping'
            'No protocols to add'
            'SS cipher: 1) 2022-blake3-aes-128-gcm (recommended) 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 [1]:'
            'HY2 obfuscation: 1) None (recommended) 2) salamander [1]:'
            'HY2 upload limit in Mbps (Enter for unlimited):'
            'HY2 download limit in Mbps (Enter for unlimited):'
            'HY2 port range (e.g. 20000-30000, Enter to disable):'
            'Invalid range. Port hopping disabled.'
            'TUIC congestion control: 1) bbr (recommended) 2) cubic 3) new_reno [1]:'
            'TUIC 0-RTT: 1) Off (recommended) 2) On (replay risk) [1]:'
            'TUIC heartbeat interval in seconds [10]:'
            'VLESS flow: 1) xtls-rprx-vision (recommended) 2) None (older clients) [1]:'
            'VLESS transport: 1) TCP (recommended) 2) WebSocket 3) gRPC [1]:'
            'WS path [/vless]:'
            'gRPC service_name [GunService]:'
            'AnyTLS padding: 1) Off 2) On (more traffic) [1]:'
            'Trojan uses TCP. For WS or gRPC use VLESS or VMess.'
            'VMess WS path (match the origin if using a CDN) [/vmess]:'
            'NaiveProxy requires a domain and a trusted certificate. Skip if unavailable.'
            'Enter a domain pointing to this server (Enter to skip NaiveProxy):'
            'No valid domain. Skipping NaiveProxy only.'
            'Certificate: 1) ACME (ports 80/443 must be reachable) 2) Existing files [1]:'
            'Full certificate chain path:'
            'Private key path:'
            'ACME email (default admin@'
            'Certificate or key invalid. Skipping NaiveProxy.'
            'ShadowTLS handshake SNI [www.microsoft.com]:'
            'HTTP proxy'
            'Could not generate WireGuard keys'
            'Could not build endpoint configuration'
            'Could not build inbound configuration'
            'Configuration write failed. Original configuration preserved.'
            'Protocols added'
            'Inbound not found:'
            'Could not write backup:'
            'Backed up'
            to
            'No installed protocols'
            '=== Remove protocols and back up credentials for recovery ==='
            '[port'
            'Enter numbers to remove (space-separated, Enter to cancel):'
            'No protocols to remove'
            'Backup of'
            'failed, skipping'
            'Removal of'
            failed
            Removed
            '(credentials saved)'
            '✅ Removed. Use Restore protocols to recover the original ports and credentials from /etc/sing-box/.removed/.'
            'No protocol backups ('
            'is empty)'
            '=== Restore protocols with original ports and credentials ==='
            '[already installed, skipping]'
            ', removed on'
            'Enter numbers to restore (space-separated, Enter to cancel):'
            'No protocols to restore'
            'Backup not found:'
            'already installed, skipping'
            'is in use. Enter'
            'replacement port (blank to cancel):'
            Skipped
            'Invalid port or port in use'
            'Restore of'
            Restored
            '(port'
            ', credentials unchanged)'
            '✅ Restore complete.'
            '=== Switch protocol variants and retain credentials where possible ==='
            'VLESS Reality → VLESS TLS (port'
            'unchanged, same UUID)'
            'VLESS TLS → VLESS Reality (port'
            'AnyTLS Reality → AnyTLS TLS (port'
            'unchanged, same credentials)'
            'AnyTLS TLS → AnyTLS Reality (port'
            'HY2: remove salamander (retain port and password)'
            'HY2: enable salamander (retain port and password)'
            'TUIC: change congestion control (currently'
            ', same port and account)'
            'SS: change cipher (currently'
            ', same port, new password)'
            'Trojan TLS → Trojan Reality (port'
            'unchanged, same password)'
            'Trojan Reality → Trojan TLS (port'
            'VMess WS+TLS → VMess Reality (port'
            'VMess Reality → VMess WS+TLS (port'
            'No variants available'
            'Choose a number (Enter to cancel):'
            'VLESS TLS already installed. Cannot create a duplicate.'
            'VLESS Reality already installed. Cannot create a duplicate.'
            'AnyTLS TLS already installed. Cannot create a duplicate.'
            'AnyTLS Reality already installed. Cannot create a duplicate.'
            'Trojan TLS already installed. Cannot create a duplicate.'
            'Trojan Reality already installed. Cannot create a duplicate.'
            'VMess WS already installed. Cannot create a duplicate.'
            'VMess Reality already installed. Cannot create a duplicate.'
            'Could not switch variant'
            'Switched: VLESS Reality → VLESS TLS (port'
            ', UUID unchanged)'
            'Switched: VLESS TLS → VLESS Reality (port'
            'Switched: AnyTLS Reality → AnyTLS TLS (port'
            ', credentials unchanged)'
            'Switched: AnyTLS TLS → AnyTLS Reality (port'
            'HY2: disabled salamander'
            'HY2: enabled salamander'
            'TUIC congestion control: 1) bbr 2) cubic 3) new_reno (currently'
            ') [1]:'
            'TUIC congestion control changed to'
            'SS cipher: 1) 2022-blake3-aes-128-gcm 2) 2022-blake3-aes-256-gcm 3) aes-128-gcm 4) aes-256-gcm 5) chacha20-ietf-poly1305 (currently'
            'SS cipher changed to'
            '(new password generated, update the client link)'
            'Switched: Trojan TLS → Trojan Reality (port'
            ', password unchanged)'
            'Switched: Trojan Reality → Trojan TLS (port'
            'Switched: VMess WS+TLS → VMess Reality (port'
            'VMess WS path [/vmess]:'
            'Switched: VMess Reality → VMess WS+TLS (port'
            'Unknown target:'
            '✅ Variant changed.'
            'An SS inbound is required but is not installed.'
            'Install SS now? (y/N):'
            'Installing SS...'
            'Relay script creation cancelled'
            'Relay script saved to'
            '. Contains credentials. Transfer securely and delete after use.'
            'The ss command is required (iproute2)'
            '=== Live connections by sing-box port ==='
            ': connections'
            source
            'sing-box connections (first 30 rows):'
            '(none)'
            'Language saved'
            'Candies Sing-box control panel (candies-sb)'
            'View client links'
            'Show configuration path'
            'Edit configuration'
            'Add protocols'
            'Remove protocols and save credentials'
            'Restore protocols with saved credentials'
            'Switch protocol variant'
            Change
            'Start service'
            'Stop service'
            'Restart service'
            'Show service status'
            'Update sing-box'
            'Create relay installer (local SS outbound)'
            'Uninstall sing-box'
            'View live connections'
            'Back up, verify, restore or export'
            'Change language'
            Exit
            'Choose an option:'
            'Service started'
            'Service stopped'
            'Service restarted'
            'Operation not completed'
        ) ;;
    esac
}

load_saved_language() {
    local line
    [[ -f "$LIVE/.lang" && ! -L "$LIVE/.lang" ]] || return 0
    # Older installations wrote LANG_CODE=xx. Never execute the file.
    IFS= builtin read -r line < "$LIVE/.lang" || [[ -n "$line" ]] || return 0
    case "$line" in
        LANG_CODE=zh_CN|LANG_CODE=zh_TW|LANG_CODE=ja|LANG_CODE=en) set_language "${line#*=}" ;;
    esac
}

save_language() {
    local tmp
    tmp=$(mktemp "$1/.lang.XXXXXXXX")
    printf 'LANG_CODE=%s\n' "$LANG_CODE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$1/.lang"
}

choose_language() {
    local choice
    while :; do
        printf '\n1) 简体中文   2) 繁體中文   3) 日本語   4) English\n' >&2
        printf '语言 / 語言 / 言語 / Language [%s]: ' "$LANG_CODE" >&2
        IFS= builtin read -r choice || return 1
        if set_language "${choice:-$LANG_CODE}"; then
            language_explicit=1
            return 0
        fi
        printf '1 / 2 / 3 / 4\n' >&2
    done
}

language_usage() {
    local args=""
    case "$1" in
        installer) args=' [--panel-only]' ;;
        updater) args=' [install.sh]' ;;
    esac
    printf '%s%s [--lang zh_CN|zh_TW|ja|en]\n' "${0##*/}" "$args"
}

init_language() {
    local entry=$1 requested="${CANDIES_LANG:-${LANG_CODE:-}}" ask=0
    shift
    language_explicit=0
    language_only=0
    panel_only=0
    set_language zh_CN
    load_saved_language
    while (( $# )); do
        case "$1" in
            --panel-only) [[ "$entry" == installer || "$entry" == updater ]] || exit 2; panel_only=1 ;;
            --lang|--language)
                shift
                [[ -n "${1:-}" ]] || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
                requested=$1
                [[ "$entry" != panel ]] || language_only=1 ;;
            --lang=?*) requested=${1#*=}; [[ "$entry" != panel ]] || language_only=1 ;;
            --help|-h) language_usage "$entry"; exit 0 ;;
            *) err "$1"; language_usage "$entry" >&2; exit 2 ;;
        esac
        shift
    done
    if [[ "$entry" == relay && -z "$requested" ]]; then requested="${relay_language:-}"; fi
    if [[ -n "$requested" ]]; then
        set_language "$requested" || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
        language_explicit=1
    elif [[ "$entry" == installer && "$panel_only" == 0 && "$NONINTERACTIVE" != 1 ]]; then
        ask=0
        if (( ask )); then choose_language; fi
    fi
}
init_language panel "$@"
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
            echo "${SB_TEXT[40]} ${HY2_MPORT}${SB_TEXT[41]} ${PORT_HY2}${SB_TEXT[42]}"
            echo "  iptables -t nat -A PREROUTING -p udp --dport ${HY2_MPORT/-/:/} -j REDIRECT --to-ports ${PORT_HY2}"
            echo "  ${SB_TEXT[43]} ${HY2_MPORT} redirect to :${PORT_HY2} ${SB_TEXT[44]}"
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
        echo "${SB_TEXT[45]}"
        echo "shadowtls://$(url_encode "$PSK_SHADOWTLS")@${host}:${PORT_SHADOWTLS}?sni=${SHADOWTLS_SNI:-www.microsoft.com}&version=3#shadowtls${suffix}"
        echo "${SB_TEXT[46]} ${PORT_SS:-}${SB_TEXT[47]} ${SS_METHOD}${SB_TEXT[48]}"
        echo ""
    fi

    if $ENABLE_SOCKS; then
        echo "=== SOCKS5 ==="
        echo "socks5://$(url_encode "$SOCKS_USER"):$(url_encode "$SOCKS_PSK")@${host}:${PORT_SOCKS}#socks${suffix}"
        echo ""
    fi

    if $ENABLE_HTTP; then
        echo "${SB_TEXT[49]}"
        echo "http://$(url_encode "$HTTP_USER"):$(url_encode "$HTTP_PSK")@${host}:${PORT_HTTP}#http${suffix}"
        echo ""
    fi

    if $ENABLE_WIREGUARD; then
        echo "=== WireGuard ==="
        echo "${SB_TEXT[50]}"
        echo ""
    fi
}
read_config() {
    if [ ! -f "$CONFIG_PATH" ]; then
        err "${SB_TEXT[51]} $CONFIG_PATH"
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
    valid_port "$old" || { err "${SB_TEXT[52]}"; return 1; }
    read -r -p "${SB_TEXT[53]} $(tag_to_name "$tag") ${SB_TEXT[54]} $old${SB_TEXT[10]} " new
    if [[ -z "$new" || "$new" == "$old" ]]; then info "${SB_TEXT[55]}"; return 0; fi
    begin_change
    new=$(ask_port "$tag" "$new")
    jq --arg tag "$tag" --argjson port "$new" \
        '((.inbounds[]?,.endpoints[]?) | select(.tag==$tag) | .listen_port) = $port' \
        "$CONFIG_PATH" > "$TX/ports.json"
    mv "$TX/ports.json" "$CONFIG_PATH"
    key=$(tag_to_flag "$tag")
    set_cache_key "${key#ENABLE_}_PORT" "$new"
    commit_panel
    info "${SB_TEXT[56]} $old → $new"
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
    info "${SB_TEXT[57]} $(binary_version "$BIN")"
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
    [[ -s "$LIVE/config.json" ]] || { err "${SB_TEXT[58]}"; return 1; }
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
    verify_backup "$pending" || { err "${SB_TEXT[59]}"; return 1; }
    LAST_BACKUP="$BACKUPS/$(date +%Y%m%d-%H%M%S)-${pending##*.}"
    mv "$pending" "$LAST_BACKUP"
    info "${SB_TEXT[60]} $LAST_BACKUP${SB_TEXT[61]}"
}

backup_menu() {
    local choice n file confirm
    local -a copies=()
    echo "1) ${SB_TEXT[62]}"
    read -r choice
    if [[ "$choice" == 1 ]]; then full_backup; return; fi
    for file in "$BACKUPS"/[0-9]*; do
        [[ -d "$file" ]] || continue
        copies+=("$file")
        echo "${#copies[@]}) ${file##*/}"
    done
    case "$choice" in 3|4|5|6) ;; *) return 0 ;; esac
    read -r -p "${SB_TEXT[63]} " n
    valid_port "$n" && (( n <= ${#copies[@]} )) || return 1
    file=${copies[n-1]}
    if [[ "$choice" == 6 ]]; then
        read -r -p "${SB_TEXT[64]} $file: " confirm
        if [[ "$confirm" == DELETE ]]; then rm -rf -- "$file"; fi
        return 0
    fi
    verify_backup "$file" || { err "${SB_TEXT[65]}"; return 1; }
    info "${SB_TEXT[66]}"
    if [[ "$choice" == 4 ]]; then
        read -r -p "${SB_TEXT[67]} " confirm
        [[ "$confirm" == yes ]] || return 0
        full_backup
        begin_change
        copy_state "$file/data" "$TX/restore"
        use_state "$TX/restore"
        apply_change restore
    elif [[ "$choice" == 5 ]]; then
        command -v gpg >/dev/null || { err "${SB_TEXT[68]}"; return 1; }
        tar -czf - -C "$BACKUPS" "${file##*/}" | gpg --symmetric --output "$file.tar.gz.gpg"
        info "${SB_TEXT[69]} $file.tar.gz.gpg"
    fi
}

action_uninstall() {
    local confirm name path marker
    read -r -p "${SB_TEXT[70]} " confirm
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
            read -r -p "${SB_TEXT[71]} $path？(y/N): " confirm
            if [[ "$confirm" =~ ^[Yy]$ ]]; then rm -f "$path" "$marker"; fi
        fi
    done
    rm -f "$LIVE"/config.json.bak.20* /usr/local/bin/candies-sb /usr/bin/candies-sb
    info "${SB_TEXT[72]} $LAST_BACKUP"
}
# 服务控制（按 init 分发）
service_start() { svc_ctl start && wait_healthy; }
service_stop() { svc_ctl stop; }
service_restart() { svc_ctl restart && wait_healthy; }
service_status() { svc_ctl status; }
# 查看URI
action_view_uri() {
    info "${SB_TEXT[73]}"
    generate_uris || { err "${SB_TEXT[74]}"; return 1; }
    echo ""
    cat /etc/sing-box/uris.txt
    if command -v qrencode >/dev/null 2>&1; then
        local line
        { grep -E '^(ss|hy2|tuic|vless|anytls|trojan|vmess|naive\+https|shadowtls|socks5|http)://' /etc/sing-box/uris.txt || true; } | while IFS= read -r line; do
            echo "${SB_TEXT[75]} $line"
            qrencode -t ANSIUTF8 "$line" || true
        done
    else
        info "${SB_TEXT[76]}"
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
        err "${SB_TEXT[77]}"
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
        info "${SB_TEXT[78]}"
        return 0
    fi
    # 配置里没有，再看缓存里是否留有上次的密钥对（卸载/切换后保留，复用可保持订阅链接不变）
    if [ -n "${REALITY_PK:-}" ] && [ -n "${REALITY_PUB:-}" ] && [ -n "${REALITY_SID:-}" ]; then
        REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
        info "${SB_TEXT[79]}"
        return 0
    fi
    if ! command -v sing-box >/dev/null 2>&1; then
        err "${SB_TEXT[80]}"
        return 1
    fi
    info "${SB_TEXT[81]}"
    keys=$(sing-box generate reality-keypair) || { err "${SB_TEXT[82]}"; return 1; }
    REALITY_PK=$(echo "$keys" | grep "PrivateKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_PUB=$(echo "$keys" | grep "PublicKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_SID=$(sing-box generate rand 8 --hex) || { err "${SB_TEXT[83]}"; return 1; }
    if [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "${SB_TEXT[84]}"
        return 1
    fi
    read -p "${SB_TEXT[85]} " sni_input
    sni_input="$(echo "$sni_input" | tr -d '[:space:]')"
    if [[ -n "$sni_input" ]] && ! valid_domain "$sni_input"; then
        err "${SB_TEXT[86]} $sni_input"
        return 1
    fi
    REALITY_SNI="$(echo "${sni_input:-addons.mozilla.org}" | tr -d '[:space:]')"
    mkdir -p "$STATE"
    echo -n "$REALITY_PUB" > "$STATE/.reality_pub"
    echo -n "$REALITY_SID" > "$STATE/.reality_sid"
    info "${SB_TEXT[87]}"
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
        err "${SB_TEXT[88]}"
        return 1
    fi

    info "${SB_TEXT[89]}"
    echo "1) Shadowsocks (SS)   [ $([ "${ENABLE_SS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
    echo "2) Hysteria2 (HY2)   [ $([ "${ENABLE_HY2:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
    echo "3) TUIC              [ $([ "${ENABLE_TUIC:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
    echo "4) VLESS             [ Reality:$([ "${ENABLE_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") TLS:$([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
    echo "5) AnyTLS            [ Reality:$([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") TLS:$([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
    echo "6) Trojan            [ TLS:$([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") Reality:$([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[92]}"
    echo "7) VMess             [ WS+TLS:$([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") Reality:$([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[93]}"
    echo "8) NaiveProxy        [ $([ "${ENABLE_NAIVE:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[94]}"
    echo "9) ShadowTLS v3      [ $([ "${ENABLE_SHADOWTLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[95]}"
    echo "10) SOCKS5           [ $([ "${ENABLE_SOCKS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[96]}"
    echo "11) ${SB_TEXT[97]} $([ "${ENABLE_HTTP:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[96]}"
    echo "12) WireGuard        [ $([ "${ENABLE_WIREGUARD:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]  ${SB_TEXT[98]}"
    echo ""
    echo "${SB_TEXT[99]}"
    read -r add_input
    [ -z "${add_input:-}" ] && { info "${SB_TEXT[100]}"; return 0; }

    # 变体键：ss / hy2 / tuic / vless-reality / vless-tls / anytls-reality / anytls-tls
    local to_add="" n v
    for n in $add_input; do
        case "$n" in
            1)
                [ "${ENABLE_SS:-false}" = "true" ] && warn "${SB_TEXT[101]}" || to_add="$to_add ss"
                ;;
            2)
                [ "${ENABLE_HY2:-false}" = "true" ] && warn "${SB_TEXT[102]}" || to_add="$to_add hy2"
                ;;
            3)
                [ "${ENABLE_TUIC:-false}" = "true" ] && warn "${SB_TEXT[103]}" || to_add="$to_add tuic"
                ;;
            4)
                echo "${SB_TEXT[104]}"
                echo "1) ${SB_TEXT[105]} $([ "${ENABLE_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "2) ${SB_TEXT[106]} $([ "${ENABLE_VLESS_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "${SB_TEXT[107]}"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_REALITY:-false}" = "true" ] && warn "${SB_TEXT[108]}" || to_add="$to_add vless-reality" ;;
                        2) [ "${ENABLE_VLESS_TLS:-false}" = "true" ] && warn "${SB_TEXT[109]}" || to_add="$to_add vless-tls" ;;
                        *) warn "${SB_TEXT[110]} $v" ;;
                    esac
                done
                ;;
            5)
                echo "${SB_TEXT[111]}"
                echo "1) ${SB_TEXT[112]} $([ "${ENABLE_ANYTLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "2) ${SB_TEXT[113]} $([ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "${SB_TEXT[107]}"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_ANYTLS:-false}" = "true" ] && warn "${SB_TEXT[114]}" || to_add="$to_add anytls-reality" ;;
                        2) [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && warn "${SB_TEXT[115]}" || to_add="$to_add anytls-tls" ;;
                        *) warn "${SB_TEXT[110]} $v" ;;
                    esac
                done
                ;;
            6)
                echo "${SB_TEXT[116]}"
                echo "1) ${SB_TEXT[117]} $([ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "2) ${SB_TEXT[118]} $([ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "${SB_TEXT[107]}"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && warn "${SB_TEXT[119]}" || to_add="$to_add trojan-tls" ;;
                        2) [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && warn "${SB_TEXT[120]}" || to_add="$to_add trojan-reality" ;;
                        *) warn "${SB_TEXT[110]} $v" ;;
                    esac
                done
                ;;
            7)
                echo "${SB_TEXT[121]}"
                echo "1) ${SB_TEXT[122]} $([ "${ENABLE_VMESS_WS:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "2) ${SB_TEXT[123]} $([ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && echo "${SB_TEXT[90]}" || echo "${SB_TEXT[91]}") ]"
                echo "${SB_TEXT[107]}"
                read -r v
                [ -z "${v:-}" ] && continue
                for v in $v; do
                    case "$v" in
                        1) [ "${ENABLE_VMESS_WS:-false}" = "true" ] && warn "${SB_TEXT[124]}" || to_add="$to_add vmess-ws" ;;
                        2) [ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && warn "${SB_TEXT[125]}" || to_add="$to_add vmess-reality" ;;
                        *) warn "${SB_TEXT[110]} $v" ;;
                    esac
                done
                ;;
            8) [ "${ENABLE_NAIVE:-false}" = "true" ] && warn "${SB_TEXT[126]}" || to_add="$to_add naive" ;;
            9)
                if [ "${ENABLE_SHADOWTLS:-false}" = "true" ]; then
                    warn "${SB_TEXT[127]}"
                else
                    to_add="$to_add shadowtls"
                    if [ "${ENABLE_SS:-false}" != "true" ]; then
                        case " $to_add " in *" ss "*) ;; *) warn "${SB_TEXT[128]}"; to_add="ss $to_add" ;; esac
                    fi
                fi
                ;;
            10) [ "${ENABLE_SOCKS:-false}" = "true" ] && warn "${SB_TEXT[129]}" || to_add="$to_add socks" ;;
            11) [ "${ENABLE_HTTP:-false}" = "true" ] && warn "${SB_TEXT[130]}" || to_add="$to_add http" ;;
            12) [ "${ENABLE_WIREGUARD:-false}" = "true" ] && warn "${SB_TEXT[131]}" || to_add="$to_add wireguard" ;;
            *) warn "${SB_TEXT[110]} $n" ;;
        esac
    done
    [ -z "${to_add// /}" ] && { warn "${SB_TEXT[132]}"; return 1; }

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
                echo "${SB_TEXT[133]}"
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
                echo "${SB_TEXT[134]}"
                read -r m
                echo "${SB_TEXT[135]}"
                read -r up; up="${up:-0}"; [[ "$up" =~ ^[0-9]+$ ]] || up=0
                echo "${SB_TEXT[136]}"
                read -r down; down="${down:-0}"; [[ "$down" =~ ^[0-9]+$ ]] || down=0
                echo "${SB_TEXT[137]}"
                read -r mport; mport="$(echo "${mport:-}" | tr -d '[:space:]')"
                if [ -n "$mport" ] && ! valid_port_range "$mport"; then warn "${SB_TEXT[138]}"; mport=""; fi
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
                echo "${SB_TEXT[139]}"
                read -r m
                case "${m:-1}" in 1) cc="bbr" ;; 2) cc="cubic" ;; 3) cc="new_reno" ;; *) cc="bbr" ;; esac
                echo "${SB_TEXT[140]}"
                read -r m; zr=false; [ "${m:-1}" = "2" ] && zr=true
                echo "${SB_TEXT[141]}"
                read -r hb; hb="${hb:-10}"; [[ "$hb" =~ ^[0-9]+$ ]] || hb=10
                listen=$(ask_listen_addr)
                uuid=$(rand_uuid); psk=$(rand_pass)
                TUIC_PORT="$port"; TUIC_UUID="$uuid"; TUIC_PSK="$psk"; TUIC_CC="$cc"; TUIC_ZERO_RTT="$zr"; TUIC_HEARTBEAT="$hb"; TUIC_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg uuid "$uuid" --arg psk "$psk" --arg cc "$cc" --argjson zr "$zr" --arg hb "${hb}s" \
                    '{type:"tuic",tag:"tuic-in",listen:$listen,listen_port:$port,users:[{uuid:$uuid,password:$psk}],congestion_control:$cc,zero_rtt_handshake:$zr,heartbeat:$hb,tls:{enabled:true,alpn:["h3"],certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}' > "$one_file"
                ;;
            vless-reality)
                port=$(ask_port "VLESS Reality") || { rm -f "$new_inbounds_file" "$one_file"; return 1; }
                echo "${SB_TEXT[142]}"
                read -r m; flow="xtls-rprx-vision"; [ "${m:-1}" = "2" ] && flow=""
                echo "${SB_TEXT[143]}"
                read -r m; transport="tcp"; wspath="/vless"; grpcsvc="GunService"
                case "${m:-1}" in
                    2) transport="ws"; flow=""; echo "${SB_TEXT[144]}"; read -r wspath; wspath="${wspath:-/vless}" ;;
                    3) transport="grpc"; flow=""; echo "${SB_TEXT[145]}"; read -r grpcsvc; grpcsvc="${grpcsvc:-GunService}" ;;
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
                echo "${SB_TEXT[143]}"
                read -r m; transport="tcp"; wspath="/vless"; grpcsvc="GunService"
                case "${m:-1}" in
                    2) transport="ws"; echo "${SB_TEXT[144]}"; read -r wspath; wspath="${wspath:-/vless}" ;;
                    3) transport="grpc"; echo "${SB_TEXT[145]}"; read -r grpcsvc; grpcsvc="${grpcsvc:-GunService}" ;;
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
                echo "${SB_TEXT[146]}"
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
                echo "${SB_TEXT[146]}"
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
                echo "${SB_TEXT[147]}"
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
                echo "${SB_TEXT[148]}"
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
                warn "${SB_TEXT[149]}"
                echo "${SB_TEXT[150]}"
                read -r domain; domain="$(echo "${domain:-}" | tr -d '[:space:]')"
                if [ -z "$domain" ] || ! valid_domain "$domain"; then
                    warn "${SB_TEXT[151]}"
                    echo "null" > "$one_file"
                    NAIVE_SKIPPED=true
                else
                    echo "${SB_TEXT[152]}"
                    read -r m; certpath=""; keypath=""; email=""
                    if [ "${m:-1}" = "2" ]; then
                        echo "${SB_TEXT[153]}"; read -r certpath
                        echo "${SB_TEXT[154]}"; read -r keypath
                    else
                        echo "${SB_TEXT[155]}$domain${SB_TEXT[10]}"; read -r email; email="${email:-admin@$domain}"
                    fi
                    if [ "${m:-1}" = "2" ] && ! verify_cert "$certpath" "$keypath" "$domain"; then
                        warn "${SB_TEXT[156]}"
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
                echo "${SB_TEXT[157]}"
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
                port=$(ask_port "${SB_TEXT[158]}") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                listen=$(ask_listen_addr)
                user="http$(openssl rand -hex 3)"; psk=$(rand_pass)
                HTTP_PORT="$port"; HTTP_USER="$user"; HTTP_PSK="$psk"; HTTP_LISTEN="$listen"
                jq -n --argjson port "$port" --arg listen "$listen" --arg user "$user" --arg psk "$psk" \
                    '{type:"http",tag:"http-in",listen:$listen,listen_port:$port,users:[{username:$user,password:$psk}]}' > "$one_file"
                ;;
            wireguard)
                port=$(ask_port "WireGuard") || { rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
                generate_wg_keys || { err "${SB_TEXT[159]}"; rm -f "$new_inbounds_file" "$new_endpoints_file" "$one_file"; return 1; }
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
                err "${SB_TEXT[160]}"
                rm -f "$new_inbounds_file" "$new_endpoints_file" "${new_endpoints_file}.tmp" "$one_file"
                return 1
            fi
            mv "${new_endpoints_file}.tmp" "$new_endpoints_file"
            continue
        fi
        if ! jq --slurpfile one "$one_file" '. + $one' "$new_inbounds_file" > "${new_inbounds_file}.tmp"; then
            err "${SB_TEXT[161]}"
            rm -f "$new_inbounds_file" "${new_inbounds_file}.tmp" "$one_file"
            return 1
        fi
        mv "${new_inbounds_file}.tmp" "$new_inbounds_file"
    done
    rm -f "$one_file"

    # 把新入站追加进配置（已有入站原样保留）
    # 注意：new_inbounds_file 本身已是 JSON 数组，不能用 --slurpfile（会再包一层数组），改用 -s
    if ! jq -s '.[0].inbounds += .[1] | .[0].endpoints = ((.[0].endpoints // []) + .[2]) | if (.[0].endpoints|length)==0 then del(.[0].endpoints) else . end | .[0]' "$CONFIG_PATH" "$new_inbounds_file" "$new_endpoints_file" > "${CONFIG_PATH}.tmp"; then
        err "${SB_TEXT[162]}"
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
    info "${SB_TEXT[163]}"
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
        http-in) echo "${SB_TEXT[158]}" ;;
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
    [ -z "$inbound_json" ] || [ "$inbound_json" = "null" ] && { err "${SB_TEXT[164]} $tag"; return 1; }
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
        || { err "${SB_TEXT[165]} $tag"; return 1; }
    info "${SB_TEXT[166]} $name ${SB_TEXT[167]} $REMOVED_DIR/$tag.json"
}

# 卸载协议（备份凭据，之后可原样恢复）
action_uninstall_protocol() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "${SB_TEXT[88]}"
        return 1
    fi
    local tags_list
    tags_list=$(installed_tags)
    [ -z "$tags_list" ] && { warn "${SB_TEXT[168]}"; return 1; }
    info "${SB_TEXT[169]}"
    local i=1 tag name port
    local -a arr
    while IFS= read -r tag; do
        [ -z "$tag" ] && continue
        name=$(tag_to_name "$tag"); port=$(tag_port "$tag")
        echo "$i) $name  ${SB_TEXT[170]} $port]"
        arr[$i]="$tag"
        i=$((i+1))
    done <<< "$tags_list"
    echo "${SB_TEXT[171]}"
    read -r input
    [ -z "${input:-}" ] && { info "${SB_TEXT[100]}"; return 0; }
    local to_remove="" n
    for n in $input; do
        valid_port "$n" || continue
        tag="${arr[$n]:-}"
        [ -z "$tag" ] && { warn "${SB_TEXT[110]} $n"; continue; }
        to_remove="$to_remove $tag"
    done
    [ -z "${to_remove// /}" ] && { warn "${SB_TEXT[172]}"; return 1; }
    local flag keys k
    for tag in $to_remove; do
        name=$(tag_to_name "$tag")
        backup_inbound "$tag" || { warn "${SB_TEXT[173]} $name ${SB_TEXT[174]}"; continue; }
        if ! jq --arg t "$tag" 'del(.inbounds[] | select(.tag==$t)) | if .endpoints then del(.endpoints[] | select(.tag==$t)) | if (.endpoints|length)==0 then del(.endpoints) else . end else . end' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp"; then
            err "${SB_TEXT[175]} $name ${SB_TEXT[176]}"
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
        info "${SB_TEXT[177]} $name${SB_TEXT[178]}"
    done
    commit_panel
    info "${SB_TEXT[179]}"
}

# 恢复已卸载的协议（端口、密码、密钥原样恢复）
action_restore_protocol() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "${SB_TEXT[88]}"
        return 1
    fi
    mkdir -p "$REMOVED_DIR"
    local files
    files=$(ls "$REMOVED_DIR"/*.json 2>/dev/null)
    [ -z "$files" ] && { warn "${SB_TEXT[180]}$REMOVED_DIR ${SB_TEXT[181]}"; return 1; }
    info "${SB_TEXT[182]}"
    local i=1 f tag name port removed_at
    local -a arr
    for f in $files; do
        tag=$(jq -r '.tag // empty' "$f" 2>/dev/null)
        name=$(jq -r '.name // empty' "$f" 2>/dev/null)
        port=$(jq -r '.inbound.listen_port // empty' "$f" 2>/dev/null)
        removed_at=$(jq -r '.removed_at // empty' "$f" 2>/dev/null)
        [ -z "$tag" ] && continue
        if jq -e --arg t "$tag" '(.inbounds[] | select(.tag==$t)), ((.endpoints // [])[] | select(.tag==$t))' "$CONFIG_PATH" >/dev/null 2>&1; then
            echo "$i) $name  ${SB_TEXT[183]}"
        else
            echo "$i) $name  ${SB_TEXT[170]} $port${SB_TEXT[184]} $removed_at]"
        fi
        arr[$i]="$tag"
        i=$((i+1))
    done
    echo "${SB_TEXT[185]}"
    read -r input
    [ -z "${input:-}" ] && { info "${SB_TEXT[100]}"; return 0; }
    local to_restore="" n
    for n in $input; do
        valid_port "$n" || continue
        tag="${arr[$n]:-}"
        [ -z "$tag" ] && { warn "${SB_TEXT[110]} $n"; continue; }
        to_restore="$to_restore $tag"
    done
    [ -z "${to_restore// /}" ] && { warn "${SB_TEXT[186]}"; return 1; }
    local inbound new_port flag cache_keys k v
    for tag in $to_restore; do
        f="$REMOVED_DIR/$tag.json"
        [ ! -f "$f" ] && { warn "${SB_TEXT[187]} $tag"; continue; }
        if jq -e --arg t "$tag" '(.inbounds[] | select(.tag==$t)), ((.endpoints // [])[] | select(.tag==$t))' "$CONFIG_PATH" >/dev/null 2>&1; then
            warn "$(tag_to_name "$tag") ${SB_TEXT[188]}"
            continue
        fi
        inbound=$(jq -c '.inbound' "$f")
        port=$(echo "$inbound" | jq -r '.listen_port // empty')
        # 端口被占则提示换端口
        if [[ -n "$port" ]] && ! port_available "$port"; then
            warn "${SB_TEXT[12]} $port ${SB_TEXT[189]} $(tag_to_name "$tag") ${SB_TEXT[190]}"
            read -r new_port
            [ -z "${new_port:-}" ] && { warn "${SB_TEXT[191]} $(tag_to_name "$tag")"; continue; }
            port_available "$new_port" || { warn "${SB_TEXT[192]}"; continue; }
            inbound=$(echo "$inbound" | jq --argjson p "$new_port" '.listen_port = $p')
            port="$new_port"
        fi
        if [ "$tag" = "wireguard-in" ]; then
            jq --argjson ib "$inbound" '.endpoints = ((.endpoints // []) + [$ib])' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" || { err "${SB_TEXT[193]} $(tag_to_name "$tag") ${SB_TEXT[176]}"; return 1; }
        elif ! jq --argjson ib "$inbound" '.inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp"; then
            err "${SB_TEXT[193]} $(tag_to_name "$tag") ${SB_TEXT[176]}"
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
        info "${SB_TEXT[194]} $(tag_to_name "$tag")${SB_TEXT[195]} $port${SB_TEXT[196]}"
    done
    commit_panel
    info "${SB_TEXT[197]}"
}

# 切换已安装节点的变体（保留端口与凭据；SS 换加密方式会重新生成密码）
action_switch_variant() {
    begin_change
    read_config || return 1
    if ! command -v jq >/dev/null 2>&1; then
        err "${SB_TEXT[88]}"
        return 1
    fi
    info "${SB_TEXT[198]}"
    local i=1
    local -a arr kinds
    if [ "${ENABLE_REALITY:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[199]} $(tag_port vless-in) ${SB_TEXT[200]}"
        arr[$i]="vless-in"; kinds[$i]="vless-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_VLESS_TLS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[201]} $(tag_port vless-tls-in) ${SB_TEXT[200]}"
        arr[$i]="vless-tls-in"; kinds[$i]="vless-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_ANYTLS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[202]} $(tag_port anytls-in) ${SB_TEXT[203]}"
        arr[$i]="anytls-in"; kinds[$i]="anytls-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[204]} $(tag_port anytls-tls-in) ${SB_TEXT[203]}"
        arr[$i]="anytls-tls-in"; kinds[$i]="anytls-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_HY2:-false}" = "true" ]; then
        if [ "${HY2_OBFS:-none}" = "salamander" ]; then
            echo "$i) ${SB_TEXT[205]}"
        else
            echo "$i) ${SB_TEXT[206]}"
        fi
        arr[$i]="hy2-in"; kinds[$i]="hy2-obfs"; i=$((i+1))
    fi
    if [ "${ENABLE_TUIC:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[207]} ${TUIC_CC:-bbr}${SB_TEXT[208]}"
        arr[$i]="tuic-in"; kinds[$i]="tuic-cc"; i=$((i+1))
    fi
    if [ "${ENABLE_SS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[209]} ${SS_METHOD}${SB_TEXT[210]}"
        arr[$i]="ss-in"; kinds[$i]="ss-method"; i=$((i+1))
    fi
    if [ "${ENABLE_TROJAN_TLS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[211]} $(tag_port trojan-tls-in) ${SB_TEXT[212]}"
        arr[$i]="trojan-tls-in"; kinds[$i]="trojan-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[213]} $(tag_port trojan-reality-in) ${SB_TEXT[212]}"
        arr[$i]="trojan-reality-in"; kinds[$i]="trojan-tls"; i=$((i+1))
    fi
    if [ "${ENABLE_VMESS_WS:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[214]} $(tag_port vmess-ws-in) ${SB_TEXT[200]}"
        arr[$i]="vmess-ws-in"; kinds[$i]="vmess-reality"; i=$((i+1))
    fi
    if [ "${ENABLE_VMESS_REALITY:-false}" = "true" ]; then
        echo "$i) ${SB_TEXT[215]} $(tag_port vmess-reality-in) ${SB_TEXT[200]}"
        arr[$i]="vmess-reality-in"; kinds[$i]="vmess-ws"; i=$((i+1))
    fi
    [ "$i" = "1" ] && { warn "${SB_TEXT[216]}"; return 1; }
    echo "${SB_TEXT[217]}"
    read -r input
    [ -z "${input:-}" ] && { info "${SB_TEXT[100]}"; return 0; }
    valid_port "$input" || return 1
    local from="${arr[$input]:-}" target="${kinds[$input]:-}"
    [ -z "$from" ] && { warn "${SB_TEXT[110]} $input"; return 1; }
    case "$target" in
        vless-tls) [ "${ENABLE_VLESS_TLS:-false}" = "true" ] && { warn "${SB_TEXT[218]}"; return 1; } ;;
        vless-reality) [ "${ENABLE_REALITY:-false}" = "true" ] && { warn "${SB_TEXT[219]}"; return 1; } ;;
        anytls-tls) [ "${ENABLE_ANYTLS_TLS:-false}" = "true" ] && { warn "${SB_TEXT[220]}"; return 1; } ;;
        anytls-reality) [ "${ENABLE_ANYTLS:-false}" = "true" ] && { warn "${SB_TEXT[221]}"; return 1; } ;;
        trojan-tls) [ "${ENABLE_TROJAN_TLS:-false}" = "true" ] && { warn "${SB_TEXT[222]}"; return 1; } ;;
        trojan-reality) [ "${ENABLE_TROJAN_REALITY:-false}" = "true" ] && { warn "${SB_TEXT[223]}"; return 1; } ;;
        vmess-ws) [ "${ENABLE_VMESS_WS:-false}" = "true" ] && { warn "${SB_TEXT[224]}"; return 1; } ;;
        vmess-reality) [ "${ENABLE_VMESS_REALITY:-false}" = "true" ] && { warn "${SB_TEXT[225]}"; return 1; } ;;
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
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_REALITY=false; ENABLE_VLESS_TLS=true
            del_cache_key REALITY_PORT; del_cache_key REALITY_UUID
            # Reality 密钥对保留在缓存里，之后切回 Reality 时复用
            set_cache_key VLESS_TLS_PORT "$port"
            set_cache_key VLESS_TLS_UUID "$uuid"
            info "${SB_TEXT[227]} $port${SB_TEXT[228]}"
            ;;
        vless-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port vless-tls-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vless-tls-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"vless",tag:"vless-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,flow:"xtls-rprx-vision"}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vless-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VLESS_TLS=false; ENABLE_REALITY=true
            del_cache_key VLESS_TLS_PORT; del_cache_key VLESS_TLS_UUID
            set_cache_key REALITY_PORT "$port"
            set_cache_key REALITY_UUID "$uuid"
            set_cache_key REALITY_PK "$REALITY_PK"
            set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"
            set_cache_key REALITY_SNI "$REALITY_SNI"
            info "${SB_TEXT[229]} $port${SB_TEXT[228]}"
            ;;
        anytls-tls)
            ensure_cert || { return 1; }
            port=$(tag_port anytls-in)
            user=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].name // empty' "$CONFIG_PATH")
            psk=$(jq -r '.inbounds[] | select(.tag=="anytls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg user "$user" --arg psk "$psk" \
                '{type:"anytls",tag:"anytls-tls-in",listen:"::",listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:[],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="anytls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_ANYTLS=false; ENABLE_ANYTLS_TLS=true
            del_cache_key ANYTLS_PORT; del_cache_key ANYTLS_USER; del_cache_key ANYTLS_PSK
            # Reality 密钥对保留在缓存里，之后切回 Reality 时复用
            set_cache_key ANYTLS_TLS_PORT "$port"
            set_cache_key ANYTLS_TLS_USER "$user"
            set_cache_key ANYTLS_TLS_PSK "$psk"
            info "${SB_TEXT[230]} $port${SB_TEXT[231]}"
            ;;
        anytls-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port anytls-tls-in)
            user=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].name // empty' "$CONFIG_PATH")
            psk=$(jq -r '.inbounds[] | select(.tag=="anytls-tls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg user "$user" --arg psk "$psk" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"anytls",tag:"anytls-in",listen:"::",listen_port:$port,users:[{name:$user,password:$psk}],padding_scheme:[],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="anytls-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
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
            info "${SB_TEXT[232]} $port${SB_TEXT[231]}"
            ;;
        hy2-obfs)
            if [ "${HY2_OBFS:-none}" = "salamander" ]; then
                jq '(.inbounds[] | select(.tag=="hy2-in")) |= del(.obfs)' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                    || { err "${SB_TEXT[226]}"; return 1; }
                mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
                set_cache_key HY2_OBFS "none"
                set_cache_key HY2_OBFS_PSK ""
                info "${SB_TEXT[233]}"
            else
                obfs_psk=$(rand_pass)
                jq --arg obfs_psk "$obfs_psk" '(.inbounds[] | select(.tag=="hy2-in")) |= . + {obfs:{type:"salamander",password:$obfs_psk}}' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                    || { err "${SB_TEXT[226]}"; return 1; }
                mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
                set_cache_key HY2_OBFS "salamander"
                set_cache_key HY2_OBFS_PSK "$obfs_psk"
                info "${SB_TEXT[234]}"
            fi
            ;;
        tuic-cc)
            echo "${SB_TEXT[235]} ${TUIC_CC:-bbr}${SB_TEXT[236]}"
            read -r m
            case "${m:-1}" in
                1) cc="bbr" ;;
                2) cc="cubic" ;;
                3) cc="new_reno" ;;
                *) cc="bbr" ;;
            esac
            jq --arg cc "$cc" '(.inbounds[] | select(.tag=="tuic-in")) |= .congestion_control = $cc' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            set_cache_key TUIC_CC "$cc"
            info "${SB_TEXT[237]} $cc"
            ;;
        ss-method)
            echo "${SB_TEXT[238]} ${SS_METHOD}${SB_TEXT[236]}"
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
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            set_cache_key SS_METHOD "$method"
            set_cache_key SS_PSK "$psk"
            info "${SB_TEXT[239]} $method${SB_TEXT[240]}"
            ;;
        trojan-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port trojan-tls-in)
            psk=$(jq -r '.inbounds[] | select(.tag=="trojan-tls-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg psk "$psk" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"trojan",tag:"trojan-reality-in",listen:"::",listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="trojan-tls-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_TROJAN_TLS=false; ENABLE_TROJAN_REALITY=true
            del_cache_key TROJAN_TLS_PORT; del_cache_key TROJAN_TLS_PSK
            set_cache_key TROJAN_REALITY_PORT "$port"; set_cache_key TROJAN_REALITY_PSK "$psk"
            set_cache_key REALITY_PK "$REALITY_PK"; set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"; set_cache_key REALITY_SNI "$REALITY_SNI"
            info "${SB_TEXT[241]} $port${SB_TEXT[242]}"
            ;;
        trojan-tls)
            ensure_cert || { return 1; }
            port=$(tag_port trojan-reality-in)
            psk=$(jq -r '.inbounds[] | select(.tag=="trojan-reality-in") | .users[0].password // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg psk "$psk" \
                '{type:"trojan",tag:"trojan-tls-in",listen:"::",listen_port:$port,users:[{password:$psk}],tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="trojan-reality-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_TROJAN_REALITY=false; ENABLE_TROJAN_TLS=true
            del_cache_key TROJAN_REALITY_PORT; del_cache_key TROJAN_REALITY_PSK
            set_cache_key TROJAN_TLS_PORT "$port"; set_cache_key TROJAN_TLS_PSK "$psk"
            info "${SB_TEXT[243]} $port${SB_TEXT[242]}"
            ;;
        vmess-reality)
            ensure_reality_keys || { return 1; }
            port=$(tag_port vmess-ws-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vmess-ws-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg sni "$REALITY_SNI" --arg pk "$REALITY_PK" --arg sid "$REALITY_SID" \
                '{type:"vmess",tag:"vmess-reality-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,alterId:0}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$pk,short_id:[$sid]}}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vmess-ws-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VMESS_WS=false; ENABLE_VMESS_REALITY=true
            del_cache_key VMESS_WS_PORT; del_cache_key VMESS_WS_UUID
            set_cache_key VMESS_REALITY_PORT "$port"; set_cache_key VMESS_REALITY_UUID "$uuid"
            set_cache_key REALITY_PK "$REALITY_PK"; set_cache_key REALITY_SID "$REALITY_SID"
            set_cache_key REALITY_PUB "$REALITY_PUB"; set_cache_key REALITY_SNI "$REALITY_SNI"
            info "${SB_TEXT[244]} $port${SB_TEXT[228]}"
            ;;
        vmess-ws)
            ensure_cert || { return 1; }
            port=$(tag_port vmess-reality-in)
            uuid=$(jq -r '.inbounds[] | select(.tag=="vmess-reality-in") | .users[0].uuid // empty' "$CONFIG_PATH")
            echo "${SB_TEXT[245]}"
            read -r wspath; wspath="${wspath:-/vmess}"
            new_inbound=$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg path "$wspath" \
                '{type:"vmess",tag:"vmess-ws-in",listen:"::",listen_port:$port,users:[{uuid:$uuid,alterId:0}],transport:{type:"ws",path:$path},tls:{enabled:true,server_name:"www.bing.com",certificate_path:"/etc/sing-box/certs/fullchain.pem",key_path:"/etc/sing-box/certs/privkey.pem"}}')
            jq --argjson ib "$new_inbound" 'del(.inbounds[] | select(.tag=="vmess-reality-in")) | .inbounds += [$ib]' "$CONFIG_PATH" > "${CONFIG_PATH}.tmp" \
                || { err "${SB_TEXT[226]}"; return 1; }
            mv "${CONFIG_PATH}.tmp" "$CONFIG_PATH"
            ENABLE_VMESS_REALITY=false; ENABLE_VMESS_WS=true
            del_cache_key VMESS_REALITY_PORT; del_cache_key VMESS_REALITY_UUID
            set_cache_key VMESS_WS_PORT "$port"; set_cache_key VMESS_WS_UUID "$uuid"; set_cache_key VMESS_WS_PATH "$wspath"
            info "${SB_TEXT[246]} $port${SB_TEXT[228]}"
            ;;
        *)
            err "${SB_TEXT[247]} $target"
            return 1
            ;;
    esac
    commit_panel
    info "${SB_TEXT[248]}"
}
# 生成线路机脚本
action_generate_relay() {
    read_config || return 1

    # 检查是否启用了SS
    if [ "${ENABLE_SS:-false}" != "true" ]; then
        warn "${SB_TEXT[249]}"
        read -p "${SB_TEXT[250]} " deploy_ss
        if [[ "$deploy_ss" =~ ^[Yy]$ ]]; then
            info "${SB_TEXT[251]}"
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
            err "${SB_TEXT[252]}"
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
            err "${SB_TEXT[0]}"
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
    echo "${OS_PRETTY:-$OS_NAME} | ${SB_TEXT[1]} $ARCH | ${SB_TEXT[2]} $PKG_MGR | init $INIT_SYS | libc $LIBC"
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
            warn "${SB_TEXT[3]}"
            warn "${SB_TEXT[4]}"
            return 0 ;;
        *)
            warn "${SB_TEXT[5]}"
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
            else err "${SB_TEXT[6]} $action sing-box"; return 1; fi ;;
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
            prompt -p "${SB_TEXT[7]} $name ${SB_TEXT[8]} ${default:-${SB_TEXT[9]}}${SB_TEXT[10]} " value || return 1
            value=${value:-$default}
        fi
        if [[ -z "$value" ]]; then
            for ((attempt=0; attempt<30; attempt++)); do
                value=$(rand_port)
                if port_available "$value"; then break; fi
            done
            (( attempt < 30 )) || { err "${SB_TEXT[11]}"; return 1; }
        elif ! port_available "$value"; then
            warn "${SB_TEXT[12]} $value ${SB_TEXT[13]}"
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
        prompt -p "${SB_TEXT[14]} " input || return 1
        if valid_ip "${input:-::}"; then printf '%s\n' "${input:-::}"; return; fi
        warn "${SB_TEXT[15]}"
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
    openssl x509 -in "$crt" -noout -checkend 2592000 >/dev/null || warn "${SB_TEXT[16]}"
}

ensure_cert() {
    local crt="$STATE/certs/fullchain.pem" key="$STATE/certs/privkey.pem"
    mkdir -p "$STATE/certs" || return 1
    valid_domain "$TLS_SNI" || { err "${SB_TEXT[17]}"; return 1; }
    if [[ -n "${TLS_CERT:-}${TLS_KEY:-}" ]]; then
        verify_cert "${TLS_CERT:-}" "${TLS_KEY:-}" "$TLS_SNI" || { err "${SB_TEXT[18]}"; return 1; }
        cp "$TLS_CERT" "$crt" && cp "$TLS_KEY" "$key" || return 1
    elif [[ ! -e "$crt" && ! -e "$key" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$key" -out "$crt" \
            -days 365 -subj "/CN=$TLS_SNI" -addext "subjectAltName=DNS:$TLS_SNI" 2>/dev/null || return 1
    fi
    verify_cert "$crt" "$key" "$TLS_SNI" || { err "${SB_TEXT[19]}"; return 1; }
    if [[ "$ALLOW_INSECURE" == 1 ]]; then
        warn "${SB_TEXT[20]}"
    else
        info "${SB_TEXT[21]}"
    fi
    openssl x509 -in "$crt" -noout -fingerprint -sha256 >&2
}
# Runtime paths. Only these files belong to a configuration transaction.
LIVE=/etc/sing-box
BACKUPS=/root/candies-sb-backup
BIN=/usr/local/bin/sing-box
TX=""
MANAGED=(config.json .config_cache .protocols .reality_pub .reality_sid
    .removed certs uris.txt wireguard-client.conf relay_uri.txt .node_names .lang)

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
        { err "${SB_TEXT[22]}"; return 1; }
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
    [[ -z "$TX" ]] || { err "${SB_TEXT[23]}"; return 1; }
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
        err "${SB_TEXT[24]} $TX"
        exit 1
    fi
    if (( APPLYING || REPLACING || RESTARTED )); then warn "${SB_TEXT[25]}"; fi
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
        "$CONFIG_PATH" >/dev/null || { err "${SB_TEXT[26]}"; return 1; }
    # Resolve managed certificates against the staged files.
    jq --arg old "$LIVE/certs/" --arg new "$STATE/certs/" '
        (.inbounds[]?.tls | objects | (.certificate_path,.key_path) |
        strings | select(startswith($old))) |= ($new + .[($old|length):])' \
        "$CONFIG_PATH" > "$TX/check.json" || return 1
    "$binary" check -c "$TX/check.json" || { err "${SB_TEXT[27]}"; return 1; }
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
    err "${SB_TEXT[28]}"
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
    info "${SB_TEXT[29]}"
}
# Use GitHub's release metadata over HTTPS instead of executing a remote installer.
download() {
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 180 \
        --proto '=https' --proto-redir '=https' -o "$2" "$1" && [[ -s "$2" ]]
}

verify_digest() {
    local actual
    [[ "$2" =~ ^sha256:[a-f0-9]{64}$ ]] || { err "${SB_TEXT[30]}"; return 1; }
    actual=$(sha256sum "$1") || return 1
    [[ "sha256:${actual%% *}" == "$2" ]] || { err "${SB_TEXT[31]}"; return 1; }
}

binary_version() {
    "$1" version | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'
}

install_singbox_any() {
    local version="$SINGBOX_VERSION" tag suffix="" archive digest candidate temp
    local api=https://api.github.com/repos/SagerNet/sing-box/releases
    case "$version" in
        latest) tag=latest ;;
        *) [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { err "${SB_TEXT[32]}"; return 1; }
           tag="tags/v$version" ;;
    esac
    download "$api/$tag" "$TX/release.json" || { err "${SB_TEXT[33]}"; return 1; }
    tag=$(jq -er '.tag_name' "$TX/release.json")
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$version" == latest || "$tag" == "v$version" ]] || return 1
    version=${tag#v}
    [[ "$LIBC" != musl ]] || suffix=-musl
    archive="sing-box-$version-linux-$SB_ARCH$suffix.tar.gz"
    digest=$(jq -er --arg name "$archive" '.assets[] | select(.name==$name) | .digest' "$TX/release.json") ||
        { err "${SB_TEXT[34]} $archive"; return 1; }
    info "${SB_TEXT[35]} $archive"
    download "https://github.com/SagerNet/sing-box/releases/download/$tag/$archive" "$TX/sb.tar.gz"
    verify_digest "$TX/sb.tar.gz" "$digest"
    candidate="$TX/sing-box"
    tar -xzOf "$TX/sb.tar.gz" "${archive%.tar.gz}/sing-box" > "$candidate"
    chmod 700 "$candidate"
    [[ "$(binary_version "$candidate")" == "$version" ]] || { err "${SB_TEXT[36]}"; return 1; }
    if [[ "${1:-}" == update ]]; then validate_candidate "$candidate"; fi
    mkdir -p /usr/local/bin
    if [[ -L "$BIN" ]]; then err "${SB_TEXT[37]} $BIN"; return 1; fi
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
        { err "${SB_TEXT[38]}"; return 1; }
    info "${SB_TEXT[39]} $BIN $version"
}
# Shell-quoted UI tables are generated separately for each executable.
set_language() {
    case "$1" in
        1|zh_CN|zh-CN) LANG_CODE=zh_CN ;;
        2|zh_TW|zh-TW) LANG_CODE=zh_TW ;;
        3|ja|ja_JP) LANG_CODE=ja ;;
        4|en|en_US) LANG_CODE=en ;;
        *) return 1 ;;
    esac
    case "$LANG_CODE" in
        zh_CN) SB_TEXT=(
            '已有另一个安装器/面板实例在运行，请等它结束'
            '内核架构'
            '包管理器'
            'NixOS 建议声明式安装：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '脚本将改用官方 tar.gz 直装二进制到 /usr/local/bin（重启/重建系统后可能需重装）'
            '未知包管理器，跳过依赖安装，请确认已有 curl/openssl/jq/bash'
            '未知 init 系统，无法'
            '请输入'
            '端口（默认'
            '随机'
            '）:'
            '找不到可用端口，请检查 ss'
            '端口'
            '无效或已被占用'
            '监听地址（默认 ::）:'
            '请输入有效的 IPv4 或 IPv6 地址'
            '证书将在 30 天内过期'
            '无效的 TLS_SNI'
            '提供的证书与私钥或域名不匹配'
            '证书无效、过期或私钥不匹配，请更换证书'
            '兼容模式将关闭部分链接的证书验证，请仅在可信环境使用'
            '默认启用证书验证。使用自签证书时，请在客户端信任证书或固定指纹。'
            '配置中含链接或特殊文件，已停止'
            '已有配置变更'
            '恢复未完成，请检查服务和'
            '变更已撤销，已恢复原状态'
            '无效的配置或端口'
            '配置检查失败'
            '服务或监听端口检查失败，请检查 ss -tulnp 和服务日志'
            '配置已生效，服务及监听端口检查通过'
            '缺少可信 SHA-256 摘要'
            '下载文件 SHA-256 不匹配'
            '版本格式无效'
            '无法读取发布信息'
            '找不到发布包或摘要'
            '下载并验证'
            '版本不匹配'
            '拒绝覆盖符号链接'
            '安装路径或版本验证失败'
            '已验证'
            '检测到已有配置 /etc/sing-box/config.json'
            '重跑安装会重置全部密码/UUID/密钥，现有节点链接将全部作废！'
            '只想加协议请用 candies-sb 面板的「添加新协议」，不要重跑安装器。'
            '非交互模式下拒绝覆盖已有配置（确需重装请设 FORCE_REINSTALL=1）'
            '确认重装并作废现有链接？输入 yes 继续:'
            '已取消，未做任何修改'
            '必须以 root 运行'
            '线路机安装完成，链接已保存到'
        ) ;;
        zh_TW) SB_TEXT=(
            '已有另一個安裝程式/面板例項在執行，請等它結束'
            '核心架構'
            '包管理器'
            'NixOS 建議宣告式安裝：environment.systemPackages 加入 sing-box curl jq openssl，或 nix-env -iA nixpkgs.sing-box'
            '指令碼將改用官方 tar.gz 直裝二進位制到 /usr/local/bin（重啟/重建系統後可能需重灌）'
            '未知包管理器，略過依賴安裝，請確認已有 curl/openssl/jq/bash'
            '未知 init 系統，無法'
            '請輸入'
            '連接埠（預設'
            '隨機'
            '）:'
            '找不到可用連接埠，請檢查 ss'
            '連接埠'
            '無效或已被佔用'
            '監聽位址（預設 ::）:'
            '請輸入有效的 IPv4 或 IPv6 位址'
            '憑證將在 30 天內過期'
            '無效的 TLS_SNI'
            '提供的憑證與私鑰或網域名稱不匹配'
            '憑證無效、過期或私鑰不匹配，請更換憑證'
            '相容模式將關閉部分連結的憑證驗證，請僅在可信環境使用'
            '預設啟用憑證驗證。使用自簽憑證時，請在用戶端信任憑證或固定指紋。'
            '設定中含連結或特殊檔案，已停止'
            '已有設定變更'
            '還原未完成，請檢查服務和'
            '變更已撤銷，已還原原狀態'
            '無效的設定或連接埠'
            '設定檢查失敗'
            '服務或監聽連接埠檢查失敗，請檢查 ss -tulnp 和服務記錄'
            '設定已生效，服務及監聽連接埠檢查透過'
            '缺少可信 SHA-256 摘要'
            '下載檔案 SHA-256 不匹配'
            '版本格式無效'
            '無法讀取釋出資訊'
            '找不到釋出包或摘要'
            '下載並驗證'
            '版本不匹配'
            '拒絕覆蓋符號連結'
            '安裝路徑或版本驗證失敗'
            '已驗證'
            '檢測到已有設定 /etc/sing-box/config.json'
            '重跑安裝會重設全部密碼/UUID/金鑰，現有節點連結將全部作廢！'
            '只想加協定請用 candies-sb 面板的「新增協定」，不要重跑安裝程式。'
            '非互動模式下拒絕覆蓋已有設定（確需重灌請設 FORCE_REINSTALL=1）'
            '確認重灌並作廢現有連結？輸入 yes 繼續:'
            '已取消，未做任何修改'
            '必須以 root 執行'
            '中繼伺服器安裝完成，連結已儲存到'
        ) ;;
        ja) SB_TEXT=(
            '別のインストーラーまたは管理パネルが実行中です。終了するまでお待ちください。'
            'アーキテクチャ'
            'パッケージ管理'
            'NixOS では environment.systemPackages に sing-box curl jq openssl を追加するか、nix-env -iA nixpkgs.sing-box を使用してください。'
            '公式 tar.gz を /usr/local/bin に配置します。再起動や再構築後は再インストールが必要な場合があります。'
            '不明なパッケージ管理システムです。curl、openssl、jq、Bash を確認してください。'
            '不明な init システムです。実行できません'
            '入力'
            'ポート（既定値'
            'ランダム'
            '）:'
            '空きポートが見つかりません。ss を確認してください。'
            'ポート'
            'は無効または使用中です'
            '待ち受けアドレス [::]:'
            '有効な IPv4 または IPv6 アドレスを入力してください'
            '証明書は 30 日以内に期限切れになります'
            'TLS_SNI が無効です'
            '証明書が秘密鍵またはドメインと一致しません'
            '証明書と秘密鍵の有効期限および組み合わせを確認し、交換してください。'
            '互換モードでは一部のリンクで証明書検証が無効になります。信頼できる環境でのみ使用してください。'
            '証明書検証は有効です。自己署名の場合、クライアントで証明書を信頼するかフィンガープリントを固定してください。'
            '設定にリンクまたは特殊ファイルがあるため中止します。'
            '設定変更が進行中です'
            '復旧が完了していません。サービスと次の場所を確認してください'
            '変更を取り消し、元の状態を復元しました。'
            '設定またはポートが無効です'
            '設定の検証に失敗しました'
            'サービスまたは待ち受けポートの確認に失敗しました。ss -tulnp とサービスログを確認してください。'
            '設定を適用し、サービスと待ち受けポートの動作を確認しました。'
            '信頼できる SHA-256 ハッシュがありません'
            'ダウンロードしたファイルの SHA-256 が一致しません'
            'バージョン形式が無効です'
            'リリース情報を取得できません'
            'リリースファイルまたはハッシュが見つかりません'
            'ダウンロードと検証中'
            'バージョンが一致しません'
            'シンボリックリンクは上書きできません'
            'インストール先またはバージョンの検証に失敗しました'
            '検証済み'
            '既存の設定 /etc/sing-box/config.json が見つかりました'
            '再インストールするとすべてのパスワード、UUID、鍵が変わり、既存のリンクが無効になります。'
            'プロトコルの追加には candies-sb の「プロトコルの追加」を使用してください。'
            '無人実行では上書きしません。認証情報を再生成する場合のみ FORCE_REINSTALL=1 を指定してください。'
            '再インストールして既存リンクを無効にしますか？ 続行するには yes と入力:'
            'キャンセルしました。変更はありません。'
            'root で実行してください'
            '中継サーバーの設定が完了しました。リンクの保存先'
        ) ;;
        en) SB_TEXT=(
            'Another installer or panel is running. Wait for it to finish.'
            architecture
            packages
            'On NixOS, add sing-box curl jq openssl to environment.systemPackages or use nix-env -iA nixpkgs.sing-box.'
            'Installing the official tar.gz under /usr/local/bin. You may need to reinstall after reboot or rebuild.'
            'Unknown package manager. Check curl, openssl, jq and Bash manually.'
            'Unknown init system. Cannot run'
            Enter
            'port (default'
            random
            '):'
            'No available port found. Check ss.'
            port
            'is invalid or already in use'
            'Listen address [::]:'
            'Enter a valid IPv4 or IPv6 address'
            'Certificate expires within 30 days'
            'Invalid TLS_SNI'
            'Certificate does not match the key or domain'
            'Replace the invalid, expired or mismatched certificate and key.'
            'Compatibility mode disables verification for some links. Use only in a trusted environment.'
            'Verification is on. For self-signed certificates, trust the certificate or pin its fingerprint on the client.'
            'A symlink or special file was found in the configuration. Stopping.'
            'A configuration change is already in progress'
            'Recovery incomplete. Check the service and'
            'Changes reverted. Previous state restored.'
            'Invalid configuration or port'
            'Configuration check failed'
            'Service or listener check failed. Check ss -tulnp and service logs.'
            'Configuration applied. Service and listener checks passed.'
            'No trusted SHA-256 digest available'
            'Downloaded file failed SHA-256 verification'
            'Invalid version format'
            'Cannot read release metadata'
            'Missing release file or digest'
            'Downloading and verifying'
            'Version mismatch'
            'Refusing to overwrite symlink'
            'Installation path or version check failed'
            Verified
            'Existing configuration found at /etc/sing-box/config.json'
            'Reinstalling replaces all passwords, UUIDs and keys. Existing links will stop working.'
            'To add a protocol, choose Add protocols in candies-sb.'
            'Refusing unattended overwrite. To replace credentials explicitly, set FORCE_REINSTALL=1.'
            'Reinstall and invalidate existing links? Type yes to proceed:'
            'Cancelled. No changes made.'
            'Run as root'
            'Relay installed. Link saved to'
        ) ;;
    esac
}

load_saved_language() {
    local line
    [[ -f "$LIVE/.lang" && ! -L "$LIVE/.lang" ]] || return 0
    # Older installations wrote LANG_CODE=xx. Never execute the file.
    IFS= builtin read -r line < "$LIVE/.lang" || [[ -n "$line" ]] || return 0
    case "$line" in
        LANG_CODE=zh_CN|LANG_CODE=zh_TW|LANG_CODE=ja|LANG_CODE=en) set_language "${line#*=}" ;;
    esac
}

save_language() {
    local tmp
    tmp=$(mktemp "$1/.lang.XXXXXXXX")
    printf 'LANG_CODE=%s\n' "$LANG_CODE" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$1/.lang"
}

choose_language() {
    local choice
    while :; do
        printf '\n1) 简体中文   2) 繁體中文   3) 日本語   4) English\n' >&2
        printf '语言 / 語言 / 言語 / Language [%s]: ' "$LANG_CODE" >&2
        IFS= builtin read -r choice || return 1
        if set_language "${choice:-$LANG_CODE}"; then
            language_explicit=1
            return 0
        fi
        printf '1 / 2 / 3 / 4\n' >&2
    done
}

language_usage() {
    local args=""
    case "$1" in
        installer) args=' [--panel-only]' ;;
        updater) args=' [install.sh]' ;;
    esac
    printf '%s%s [--lang zh_CN|zh_TW|ja|en]\n' "${0##*/}" "$args"
}

init_language() {
    local entry=$1 requested="${CANDIES_LANG:-${LANG_CODE:-}}" ask=0
    shift
    language_explicit=0
    language_only=0
    panel_only=0
    set_language zh_CN
    load_saved_language
    while (( $# )); do
        case "$1" in
            --panel-only) [[ "$entry" == installer || "$entry" == updater ]] || exit 2; panel_only=1 ;;
            --lang|--language)
                shift
                [[ -n "${1:-}" ]] || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
                requested=$1
                [[ "$entry" != panel ]] || language_only=1 ;;
            --lang=?*) requested=${1#*=}; [[ "$entry" != panel ]] || language_only=1 ;;
            --help|-h) language_usage "$entry"; exit 0 ;;
            *) err "$1"; language_usage "$entry" >&2; exit 2 ;;
        esac
        shift
    done
    if [[ "$entry" == relay && -z "$requested" ]]; then requested="${relay_language:-}"; fi
    if [[ -n "$requested" ]]; then
        set_language "$requested" || { err "--lang zh_CN|zh_TW|ja|en"; exit 2; }
        language_explicit=1
    elif [[ "$entry" == installer && "$panel_only" == 0 && "$NONINTERACTIVE" != 1 ]]; then
        ask=0
        if (( ask )); then choose_language; fi
    fi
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
# 重跑守卫：已有配置时警告凭据重置，输入 yes 才继续（FORCE_REINSTALL=1 跳过）
guard_reinstall() {
    if [ -s /etc/sing-box/config.json ] && [ "${FORCE_REINSTALL:-0}" != "1" ]; then
        warn "${SB_TEXT[40]}"
        warn "${SB_TEXT[41]}"
        warn "${SB_TEXT[42]}"
        local confirm=""
        if [ "$NONINTERACTIVE" = "1" ]; then
            err "${SB_TEXT[43]}"
            exit 1
        fi
        prompt -p "${SB_TEXT[44]} " confirm
        if [ "$confirm" != "yes" ]; then
            info "${SB_TEXT[45]}"
            exit 0
        fi
    fi
}

install_relay() {
    local data
    [ "$(id -u)" != "0" ] && err "${SB_TEXT[46]}" && exit 1
    data=$(printf '%s' "$1" | base64 -d)
    detect_os
    acquire_lock
    guard_reinstall
    install_deps_by_pkg
    begin_change
    save_language "$STATE"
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
    info "${SB_TEXT[47]} $LIVE/relay_uri.txt"
    if [[ "$SHOW_SECRETS" == 1 ]]; then echo "$RELAY_URI"; fi
}
RELAY_EOF
    printf 'relay_language=%s\n' "$LANG_CODE" >> "$RELAY_SCRIPT"
    printf 'init_language relay "$@"\n' >> "$RELAY_SCRIPT"
    printf 'install_relay "%s"\n' "$payload" >> "$RELAY_SCRIPT"
    bash -n "$RELAY_SCRIPT"
    chmod 700 "$RELAY_SCRIPT"
    info "${SB_TEXT[253]} $RELAY_SCRIPT${SB_TEXT[254]}"
    if [[ "$SHOW_SECRETS" == 1 ]]; then cat "$RELAY_SCRIPT"; fi
}
# 查看实时连接：按协议端口汇总连接数与来源 IP
action_connections() {
    read_config || return 1
    if ! command -v ss >/dev/null 2>&1; then
        err "${SB_TEXT[255]}"
        return 1
    fi
    info "${SB_TEXT[256]}"
    local tag port name lines count
    for tag in $(installed_tags); do
        port=$(tag_port "$tag"); name=$(tag_to_name "$tag")
        [ -n "$port" ] || continue
        lines=$( { ss -tnp 2>/dev/null; ss -unp 2>/dev/null; } | grep -E ":${port}[[:space:]]" | grep -v LISTEN || true)
        count=$(printf "%s" "$lines" | grep -c . || true)
        [ -z "$lines" ] && count=0
        echo "$name ${SB_TEXT[12]} $port${SB_TEXT[257]} $count"
        if [ "$count" -gt 0 ]; then
            printf "%s\n" "$lines" | awk '{print $5}' | sed 's/:[0-9]*$//; s/^\[//; s/\]$//' | sort | uniq -c | sort -rn | head -10 | sed "s/^/    ${SB_TEXT[258]} /"
        fi
    done
    echo ""
    info "${SB_TEXT[259]}"
    { ss -tnp 2>/dev/null; ss -unp 2>/dev/null; } | grep -i sing-box | head -30 || echo "${SB_TEXT[260]}"
}

acquire_lock
if [[ "$language_explicit" == 1 ]]; then save_language "$LIVE"; fi
if [[ "$language_only" == 1 ]]; then info "${SB_TEXT[261]}"; exit 0; fi

show_menu() {
    read_config 2>/dev/null || true

    cat <<MENU

==========================
 ${SB_TEXT[262]}
==========================
1) ${SB_TEXT[263]}
2) ${SB_TEXT[264]}
3) ${SB_TEXT[265]}
MENU

    # 构建协议重置选项映射
    declare -g -A MENU_MAP=()
    local option=4

    # 添加新协议（固定选项）
    MENU_MAP[$option]="add_protocol"
    echo "$option) ${SB_TEXT[266]}"
    option=$((option + 1))

    # 卸载协议（固定选项）
    MENU_MAP[$option]="uninstall_protocol"
    echo "$option) ${SB_TEXT[267]}"
    option=$((option + 1))

    # 恢复已卸载协议（有备份时才显示）
    if [ -n "$(ls /etc/sing-box/.removed/*.json 2>/dev/null)" ]; then
        MENU_MAP[$option]="restore_protocol"
        echo "$option) ${SB_TEXT[268]}"
        option=$((option + 1))
    fi

    # 切换协议变体（固定选项）
    MENU_MAP[$option]="switch_variant"
    echo "$option) ${SB_TEXT[269]}"
    option=$((option + 1))

    local tag
    for tag in $(installed_tags); do
        MENU_MAP[$option]="reset_$tag"
        echo "$option) ${SB_TEXT[270]} $(tag_to_name "$tag") ${SB_TEXT[12]}"
        option=$((option+1))
    done
    # 固定功能选项
    MENU_MAP[$option]="start"
    echo "$option) ${SB_TEXT[271]}"
    option=$((option + 1))

    MENU_MAP[$option]="stop"
    echo "$((option))) ${SB_TEXT[272]}"
    option=$((option + 1))

    MENU_MAP[$option]="restart"
    echo "$((option))) ${SB_TEXT[273]}"
    option=$((option + 1))

    MENU_MAP[$option]="status"
    echo "$((option))) ${SB_TEXT[274]}"
    option=$((option + 1))

    MENU_MAP[$option]="update"
    echo "$((option))) ${SB_TEXT[275]}"
    option=$((option + 1))

    MENU_MAP[$option]="relay"
    echo "$((option))) ${SB_TEXT[276]}"
    option=$((option + 1))

    MENU_MAP[$option]="uninstall"
    echo "$((option))) ${SB_TEXT[277]}"
    option=$((option + 1))

    MENU_MAP[$option]="connections"
    echo "$((option))) ${SB_TEXT[278]}"
    option=$((option+1))
    MENU_MAP[$option]="backup"
    echo "$option) ${SB_TEXT[279]}"

    option=$((option+1))
    MENU_MAP[$option]="language"
    echo "$option) ${SB_TEXT[280]} / Language"
    cat <<MENU2
0) ${SB_TEXT[281]}
==========================
MENU2
}

# 主循环
while true; do
    show_menu
    read -r -p "${SB_TEXT[282]} " opt || break
    [[ "$opt" =~ ^[0-9]+$ ]] || continue
    if [[ "$opt" == 0 ]]; then break; fi
    if [[ "${MENU_MAP[$opt]:-}" == language ]]; then
        choose_language
        save_language "$LIVE"
        info "${SB_TEXT[261]}"
        continue
    fi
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
                start) service_start && info "${SB_TEXT[283]}" ;;
                stop) service_stop && info "${SB_TEXT[284]}" ;;
                restart) service_restart && info "${SB_TEXT[285]}" ;;
                status) service_status ;;
                update) action_update ;;
                relay) action_generate_relay ;;
                uninstall) action_uninstall; exit 0 ;;
                connections) action_connections ;;
                *) warn "${SB_TEXT[110]} $opt" ;;
            esac
            ;;
    esac

    )
    rc=$?
    if [[ $rc == 0 && "${MENU_MAP[$opt]:-}" == backup ]]; then
        load_saved_language
    fi
    set -e
    if [[ "$rc" != 0 ]]; then warn "${SB_TEXT[286]}"; fi
    [[ -x /usr/local/bin/candies-sb ]] || break
done
SB_SCRIPT
fi
bash -n "$panel_tmp"
if [[ -f "$SB_PATH" ]]; then
    old_panel=$(mktemp "$SB_PATH.bak.XXXXXXXX")
    cp "$SB_PATH" "$old_panel" || { err "${SB_TEXT[63]}"; exit 1; }
    chmod 700 "$old_panel"
    info "${SB_TEXT[64]} $old_panel"
fi
chmod 700 "$panel_tmp"
mv -f "$panel_tmp" "$SB_PATH"
trap - EXIT
ln -sf /usr/local/bin/candies-sb /usr/bin/candies-sb || warn "${SB_TEXT[65]} $SB_PATH"
info "${SB_TEXT[66]}"
}
panel_source=""

check_root
detect_os
info "${SB_TEXT[67]} $(os_summary)"
acquire_lock
if (( panel_only )); then
    [[ -s "$CONFIG_PATH" ]] || { err "${SB_TEXT[68]}"; exit 1; }
    for dep in sing-box jq openssl ss; do
        command -v "$dep" >/dev/null || { err "${SB_TEXT[69]} $dep"; exit 1; }
    done
    install_panel
    if [[ "$language_explicit" == 1 ]]; then save_language "$LIVE"; fi
    exit 0
fi
guard_reinstall
check_system_time

# -----------------------
# 安装依赖
install_deps() {
    info "${SB_TEXT[70]} $PKG_MGR${SB_TEXT[71]}..."
    if ! install_deps_by_pkg; then
        err "${SB_TEXT[72]}"
        exit 1
    fi
    info "${SB_TEXT[73]}"
}

install_deps

for dep in jq curl openssl ss sha256sum tar; do
    command -v "$dep" >/dev/null || { err "${SB_TEXT[69]} $dep"; exit 1; }
done
begin_change
save_language "$STATE"
# Reinstall starts with fresh protocol metadata, preserving managed certificates.
rm -f "$CONFIG_PATH" "$CACHE_FILE" "$STATE/wireguard-client.conf" "$STATE/uris.txt" \
    "$STATE/.reality_pub" "$STATE/.reality_sid" "$STATE/relay_uri.txt"
: > "$STATE/.node_names"
# -----------------------
# 配置节点名称后缀
echo "${SB_TEXT[74]}"
user_name="${NODE_NAME:-}"
[ -n "$user_name" ] || prompt user_name
if [[ -n "$user_name" && ! "$user_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    err "${SB_TEXT[75]}"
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
        info "${SB_TEXT[76]} $PROTOCOLS"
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
                *) warn "${SB_TEXT[77]} $tok" ;;
            esac
        done
    else
        info "${SB_TEXT[78]}"
        echo "1) ${SB_TEXT[79]}"
        echo "2) ${SB_TEXT[80]}"
        echo "3) ${SB_TEXT[81]}"
        echo "4) ${SB_TEXT[82]}"
        echo "5) ${SB_TEXT[83]}"
        echo "6) ${SB_TEXT[84]}"
        echo "7) ${SB_TEXT[85]}"
        echo "8) ${SB_TEXT[86]}"
        echo "9) ${SB_TEXT[87]}"
        echo "10) ${SB_TEXT[88]}"
        echo "11) ${SB_TEXT[89]}"
        echo "12) ${SB_TEXT[90]}"
        echo ""
        echo "${SB_TEXT[91]}"
        prompt protocol_input
        local num v
        for num in $protocol_input; do
            case "$num" in
                1) ENABLE_SS=true ;;
                2) ENABLE_HY2=true ;;
                3) ENABLE_TUIC=true ;;
                4)
                    echo "${SB_TEXT[92]}"
                    echo "1) ${SB_TEXT[93]}"
                    echo "2) ${SB_TEXT[94]}"
                    echo "${SB_TEXT[95]}"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_REALITY=true ;;
                        2) ENABLE_VLESS_TLS=true ;;
                        *) warn "${SB_TEXT[96]} $v" ;;
                    esac; done
                    ;;
                5)
                    echo "${SB_TEXT[97]}"
                    echo "1) ${SB_TEXT[98]}"
                    echo "2) ${SB_TEXT[99]}"
                    echo "${SB_TEXT[95]}"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_ANYTLS=true ;;
                        2) ENABLE_ANYTLS_TLS=true ;;
                        *) warn "${SB_TEXT[96]} $v" ;;
                    esac; done
                    ;;
                6)
                    echo "${SB_TEXT[100]}"
                    echo "1) ${SB_TEXT[101]}"
                    echo "2) ${SB_TEXT[102]}"
                    echo "${SB_TEXT[95]}"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_TROJAN_TLS=true ;;
                        2) ENABLE_TROJAN_REALITY=true ;;
                        *) warn "${SB_TEXT[96]} $v" ;;
                    esac; done
                    ;;
                7)
                    echo "${SB_TEXT[103]}"
                    echo "1) ${SB_TEXT[104]}"
                    echo "2) ${SB_TEXT[102]}"
                    echo "${SB_TEXT[95]}"
                    prompt v; v="${v:-1}"
                    for v in $v; do case "$v" in
                        1) ENABLE_VMESS_WS=true ;;
                        2) ENABLE_VMESS_REALITY=true ;;
                        *) warn "${SB_TEXT[96]} $v" ;;
                    esac; done
                    ;;
                8) ENABLE_NAIVE=true ;;
                9) ENABLE_SHADOWTLS=true ;;
                10) ENABLE_SOCKS=true ;;
                11) ENABLE_HTTP=true ;;
                12) ENABLE_WIREGUARD=true ;;
                *) warn "${SB_TEXT[96]} $num" ;;
            esac
        done
    fi

    # ShadowTLS 需要 SS 后端：没选 SS 时自动一并添加
    if $ENABLE_SHADOWTLS && ! $ENABLE_SS; then
        warn "${SB_TEXT[105]}"
        ENABLE_SS=true
    fi

    if ! $ENABLE_SS && ! $ENABLE_HY2 && ! $ENABLE_TUIC && ! $ENABLE_REALITY && ! $ENABLE_VLESS_TLS \
       && ! $ENABLE_ANYTLS && ! $ENABLE_ANYTLS_TLS && ! $ENABLE_TROJAN_TLS && ! $ENABLE_TROJAN_REALITY \
       && ! $ENABLE_VMESS_WS && ! $ENABLE_VMESS_REALITY && ! $ENABLE_NAIVE && ! $ENABLE_SHADOWTLS \
       && ! $ENABLE_SOCKS && ! $ENABLE_HTTP && ! $ENABLE_WIREGUARD; then
        err "${SB_TEXT[106]}"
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

    info "${SB_TEXT[107]}"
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
    $ENABLE_HTTP && echo "  ${SB_TEXT[108]}"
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

    info "${SB_TEXT[109]}"
    echo "1) ${SB_TEXT[110]}"
    echo "2) 2022-blake3-aes-256-gcm"
    echo "3) aes-128-gcm"
    echo "4) aes-256-gcm"
    echo "5) chacha20-ietf-poly1305"
    echo ""
    echo "${SB_TEXT[111]}"
    prompt ss_method_choice

    case "${ss_method_choice:-1}" in
        1) SS_METHOD="2022-blake3-aes-128-gcm" ;;
        2) SS_METHOD="2022-blake3-aes-256-gcm" ;;
        3) SS_METHOD="aes-128-gcm" ;;
        4) SS_METHOD="aes-256-gcm" ;;
        5) SS_METHOD="chacha20-ietf-poly1305" ;;
        *)
            warn "${SB_TEXT[112]}"
            SS_METHOD="2022-blake3-aes-128-gcm"
            ;;
    esac

    info "${SB_TEXT[113]} $SS_METHOD"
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
    info "${SB_TEXT[114]}"
    echo "1) ${SB_TEXT[115]}"
    echo "2) ${SB_TEXT[116]}"
    echo ""
    echo "${SB_TEXT[111]}"
    prompt hy2_obfs_choice
    case "${hy2_obfs_choice:-1}" in
        2)
            HY2_OBFS="salamander"
            HY2_OBFS_PSK=$(rand_pass)
            info "${SB_TEXT[117]}"
            ;;
        *) HY2_OBFS="none" ;;
    esac
    echo "${SB_TEXT[118]}"
    prompt HY2_UP_MBPS; HY2_UP_MBPS="${HY2_UP_MBPS:-0}"
    echo "${SB_TEXT[119]}"
    prompt HY2_DOWN_MBPS; HY2_DOWN_MBPS="${HY2_DOWN_MBPS:-0}"
    [[ "$HY2_UP_MBPS" =~ ^[0-9]+$ ]] || HY2_UP_MBPS=0
    [[ "$HY2_DOWN_MBPS" =~ ^[0-9]+$ ]] || HY2_DOWN_MBPS=0
    echo "${SB_TEXT[120]}"
    prompt HY2_MPORT; HY2_MPORT="$(echo "${HY2_MPORT:-}" | tr -d '[:space:]')"
    if [ -n "$HY2_MPORT" ] && ! valid_port_range "$HY2_MPORT"; then
        warn "${SB_TEXT[121]}"; HY2_MPORT=""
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
    info "${SB_TEXT[122]}"
    echo "1) ${SB_TEXT[123]}"
    echo "2) cubic"
    echo "3) new_reno"
    echo ""
    echo "${SB_TEXT[111]}"
    prompt tuic_cc_choice
    case "${tuic_cc_choice:-1}" in
        1) TUIC_CC="bbr" ;;
        2) TUIC_CC="cubic" ;;
        3) TUIC_CC="new_reno" ;;
        *)
            warn "${SB_TEXT[124]}"
            TUIC_CC="bbr"
            ;;
    esac
    info "${SB_TEXT[125]} $TUIC_CC"
    echo "${SB_TEXT[126]}"
    prompt tuic_0rtt_choice
    TUIC_ZERO_RTT=false; [ "${tuic_0rtt_choice:-1}" = "2" ] && TUIC_ZERO_RTT=true
    echo "${SB_TEXT[127]}"
    prompt TUIC_HEARTBEAT; TUIC_HEARTBEAT="${TUIC_HEARTBEAT:-10}"
    [[ "$TUIC_HEARTBEAT" =~ ^[0-9]+$ ]] || TUIC_HEARTBEAT=10
    export TUIC_CC TUIC_ZERO_RTT TUIC_HEARTBEAT
}

select_tuic_cc

# VLESS flow / 传输子菜单
VLESS_FLOW="xtls-rprx-vision"; VLESS_TRANSPORT="tcp"; VLESS_WS_PATH="/vless"; VLESS_GRPC_SERVICE="GunService"
if $ENABLE_REALITY || $ENABLE_VLESS_TLS; then
    info "${SB_TEXT[128]}"
    echo "${SB_TEXT[129]}"
    prompt _c; [ "${_c:-1}" = "2" ] && VLESS_FLOW=""
    echo "${SB_TEXT[130]}"
    prompt _c
    case "${_c:-1}" in
        2) VLESS_TRANSPORT="ws"; VLESS_FLOW=""
           echo "${SB_TEXT[131]}"; prompt _p; VLESS_WS_PATH="${_p:-/vless}" ;;
        3) VLESS_TRANSPORT="grpc"; VLESS_FLOW=""
           echo "${SB_TEXT[132]}"; prompt _p; VLESS_GRPC_SERVICE="${_p:-GunService}" ;;
        *) VLESS_TRANSPORT="tcp" ;;
    esac
fi

# AnyTLS padding 子菜单
ANYTLS_PADDING="off"
if $ENABLE_ANYTLS || $ENABLE_ANYTLS_TLS; then
    info "${SB_TEXT[133]}"
    echo "${SB_TEXT[134]}"
    prompt _c; [ "${_c:-1}" = "2" ] && ANYTLS_PADDING="on"
fi

# VMess WS 路径
VMESS_WS_PATH="${VMESS_WS_PATH:-/vmess}"
if $ENABLE_VMESS_WS; then
    echo "${SB_TEXT[135]}"
    prompt _p; VMESS_WS_PATH="${_p:-$VMESS_WS_PATH}"
fi

# NaiveProxy：需域名+真证书
NAIVE_DOMAIN="${NAIVE_DOMAIN:-}"; NAIVE_CERT=""; NAIVE_KEY=""; NAIVE_ACME_EMAIL="${NAIVE_ACME_EMAIL:-}"
if $ENABLE_NAIVE; then
    info "${SB_TEXT[136]}"
    warn "${SB_TEXT[137]}"
    if [ -z "$NAIVE_DOMAIN" ]; then
        echo "${SB_TEXT[138]}"
        prompt NAIVE_DOMAIN; NAIVE_DOMAIN="$(echo "${NAIVE_DOMAIN:-}" | tr -d '[:space:]')"
    fi
    if [ -z "$NAIVE_DOMAIN" ]; then
        warn "${SB_TEXT[139]}"
        ENABLE_NAIVE=false
    elif ! valid_domain "$NAIVE_DOMAIN"; then
        warn "${SB_TEXT[140]}"; ENABLE_NAIVE=false; NAIVE_DOMAIN=""
    else
        echo "${SB_TEXT[141]}"
        prompt _c
        if [ "${_c:-1}" = "2" ]; then
            echo "${SB_TEXT[142]}"; prompt NAIVE_CERT
            echo "${SB_TEXT[143]}"; prompt NAIVE_KEY
            if ! verify_cert "$NAIVE_CERT" "$NAIVE_KEY" "$NAIVE_DOMAIN"; then
                warn "${SB_TEXT[144]}"; ENABLE_NAIVE=false
            fi
        else
            if [ -z "$NAIVE_ACME_EMAIL" ]; then
                echo "${SB_TEXT[145]}$NAIVE_DOMAIN${SB_TEXT[10]}"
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
    echo "${SB_TEXT[146]}"
    prompt _p; SHADOWTLS_SNI="$(echo "${_p:-$SHADOWTLS_SNI}" | tr -d '[:space:]')"
    valid_domain "$SHADOWTLS_SNI" || SHADOWTLS_SNI="www.microsoft.com"
fi

# -----------------------
# 在获取公网 IP 之前，询问连接ip和sni配置
echo ""
echo "${SB_TEXT[147]}"
CUSTOM_IP="${CUSTOM_IP:-}"
[ -n "$CUSTOM_IP" ] || prompt CUSTOM_IP
CUSTOM_IP="$(echo "$CUSTOM_IP" | tr -d '[:space:]')"
if [[ -n "$CUSTOM_IP" ]] && ! valid_ip "$CUSTOM_IP" && ! valid_domain "$CUSTOM_IP"; then
    err "${SB_TEXT[148]} $CUSTOM_IP"
    exit 1
fi

# 如果用户选择了 Reality 协议，询问 server_name(SNI)
REALITY_SNI="${REALITY_SNI:-}"
if $ENABLE_REALITY || $ENABLE_ANYTLS || $ENABLE_TROJAN_REALITY || $ENABLE_VMESS_REALITY; then
    echo ""
    echo "${SB_TEXT[149]}"
    [ -n "$REALITY_SNI" ] || prompt REALITY_SNI
    REALITY_SNI="$(echo "${REALITY_SNI:-addons.mozilla.org}" | tr -d '[:space:]')"
    if ! valid_domain "$REALITY_SNI"; then
        err "${SB_TEXT[150]} $REALITY_SNI"
        exit 1
    fi
else
    # 也设默认，方便后续统一处理（若未选 reality，也写入缓存以便 sb 读取）
    REALITY_SNI="${REALITY_SNI:-addons.mozilla.org}"
fi


if ! $ENABLE_NAIVE && ! grep -q '=true$' "$PROTOCOL_FILE"; then err "${SB_TEXT[151]}"; exit 1; fi
get_config() {
    info "${SB_TEXT[152]}"

    if $ENABLE_SS; then
        info "${SB_TEXT[153]}"
        PORT_SS=$(ask_port "SS" "${SINGBOX_PORT_SS:-}")
        PSK_SS=$(ss_psk_for_method "$SS_METHOD")
        info "${SB_TEXT[154]} $PORT_SS"
        info "${SB_TEXT[155]} $SS_METHOD"
        LISTEN_SS=$(ask_listen_addr)
        info "${SB_TEXT[156]}"
    fi

    if $ENABLE_HY2; then
        info "${SB_TEXT[157]}"
        PORT_HY2=$(ask_port "HY2" "${SINGBOX_PORT_HY2:-}")
        PSK_HY2=$(rand_pass)
        info "${SB_TEXT[158]} $PORT_HY2"
        LISTEN_HY2=$(ask_listen_addr)
        info "${SB_TEXT[159]}"
    fi

    if $ENABLE_TUIC; then
        info "${SB_TEXT[160]}"
        PORT_TUIC=$(ask_port "TUIC" "${SINGBOX_PORT_TUIC:-}")
        PSK_TUIC=$(rand_pass)
        UUID_TUIC=$(rand_uuid)
        info "${SB_TEXT[161]} $PORT_TUIC"
        LISTEN_TUIC=$(ask_listen_addr)
        info "${SB_TEXT[162]}"
    fi

    if $ENABLE_REALITY; then
        info "${SB_TEXT[163]}"
        PORT_REALITY=$(ask_port "REALITY" "${SINGBOX_PORT_REALITY:-}")
        UUID=$(rand_uuid)
        info "${SB_TEXT[164]} $PORT_REALITY"
        LISTEN_REALITY=$(ask_listen_addr)
        info "${SB_TEXT[165]}"
    fi

    if $ENABLE_VLESS_TLS; then
        info "${SB_TEXT[166]}"
        PORT_VLESS_TLS=$(ask_port "VLESS_TLS" "${SINGBOX_PORT_VLESS_TLS:-}")
        UUID_VLESS_TLS=$(rand_uuid)
        info "${SB_TEXT[167]} $PORT_VLESS_TLS"
        LISTEN_VLESS_TLS=$(ask_listen_addr)
        info "${SB_TEXT[168]}"
    fi

    if $ENABLE_ANYTLS; then
        info "${SB_TEXT[169]}"
        PORT_ANYTLS=$(ask_port "ANYTLS" "${SINGBOX_PORT_ANYTLS:-}")
        ANYTLS_USER=$(openssl rand -hex 4)
        ANYTLS_PSK=$(openssl rand -base64 16)

        info "${SB_TEXT[170]} $PORT_ANYTLS"

        LISTEN_ANYTLS=$(ask_listen_addr)
        info "${SB_TEXT[171]}"
    fi

    if $ENABLE_ANYTLS_TLS; then
        info "${SB_TEXT[172]}"
        PORT_ANYTLS_TLS=$(ask_port "ANYTLS_TLS" "${SINGBOX_PORT_ANYTLS_TLS:-}")
        ANYTLS_TLS_USER=$(openssl rand -hex 4)
        ANYTLS_TLS_PSK=$(openssl rand -base64 16)
        info "${SB_TEXT[173]} $PORT_ANYTLS_TLS"

        LISTEN_ANYTLS_TLS=$(ask_listen_addr)
        info "${SB_TEXT[174]}"
    fi

    if $ENABLE_TROJAN_TLS; then
        info "${SB_TEXT[175]}"
        PORT_TROJAN_TLS=$(ask_port "TROJAN_TLS" "${SINGBOX_PORT_TROJAN_TLS:-}")
        PSK_TROJAN_TLS=$(rand_pass); LISTEN_TROJAN_TLS=$(ask_listen_addr)
        info "${SB_TEXT[176]} $PORT_TROJAN_TLS${SB_TEXT[177]}"
    fi
    if $ENABLE_TROJAN_REALITY; then
        info "${SB_TEXT[178]}"
        PORT_TROJAN_REALITY=$(ask_port "TROJAN_REALITY" "${SINGBOX_PORT_TROJAN_REALITY:-}")
        PSK_TROJAN_REALITY=$(rand_pass); LISTEN_TROJAN_REALITY=$(ask_listen_addr)
        info "${SB_TEXT[179]} $PORT_TROJAN_REALITY${SB_TEXT[177]}"
    fi
    if $ENABLE_VMESS_WS; then
        info "${SB_TEXT[180]}"
        PORT_VMESS_WS=$(ask_port "VMESS_WS" "${SINGBOX_PORT_VMESS_WS:-}")
        UUID_VMESS_WS=$(rand_uuid); LISTEN_VMESS_WS=$(ask_listen_addr)
        info "${SB_TEXT[181]} $PORT_VMESS_WS${SB_TEXT[182]} $VMESS_WS_PATH"
    fi
    if $ENABLE_VMESS_REALITY; then
        info "${SB_TEXT[183]}"
        PORT_VMESS_REALITY=$(ask_port "VMESS_REALITY" "${SINGBOX_PORT_VMESS_REALITY:-}")
        UUID_VMESS_REALITY=$(rand_uuid); LISTEN_VMESS_REALITY=$(ask_listen_addr)
        info "${SB_TEXT[184]} $PORT_VMESS_REALITY${SB_TEXT[185]}"
    fi
    if $ENABLE_NAIVE; then
        info "${SB_TEXT[186]}"
        PORT_NAIVE=$(ask_port "NAIVE" "${SINGBOX_PORT_NAIVE:-}" 443)
        NAIVE_USER="naive$(openssl rand -hex 3)"; NAIVE_PSK=$(rand_pass); LISTEN_NAIVE=$(ask_listen_addr)
        info "${SB_TEXT[187]} $PORT_NAIVE${SB_TEXT[188]} $NAIVE_DOMAIN${SB_TEXT[189]}"
    fi
    if $ENABLE_SHADOWTLS; then
        info "${SB_TEXT[190]}"
        PORT_SHADOWTLS=$(ask_port "SHADOWTLS" "${SINGBOX_PORT_SHADOWTLS:-}")
        PSK_SHADOWTLS=$(rand_pass); LISTEN_SHADOWTLS=$(ask_listen_addr)
        info "${SB_TEXT[191]} $PORT_SHADOWTLS${SB_TEXT[192]} ${PORT_SS:-}"
    fi
    if $ENABLE_SOCKS; then
        info "${SB_TEXT[193]}"
        PORT_SOCKS=$(ask_port "SOCKS" "${SINGBOX_PORT_SOCKS:-}")
        SOCKS_USER="socks$(openssl rand -hex 3)"; SOCKS_PSK=$(rand_pass); LISTEN_SOCKS=$(ask_listen_addr)
        info "${SB_TEXT[194]} $PORT_SOCKS${SB_TEXT[189]}"
    fi
    if $ENABLE_HTTP; then
        info "${SB_TEXT[195]}"
        PORT_HTTP=$(ask_port "HTTP" "${SINGBOX_PORT_HTTP:-}")
        HTTP_USER="http$(openssl rand -hex 3)"; HTTP_PSK=$(rand_pass); LISTEN_HTTP=$(ask_listen_addr)
        info "${SB_TEXT[196]} $PORT_HTTP${SB_TEXT[189]}"
    fi
    if $ENABLE_WIREGUARD; then
        info "${SB_TEXT[197]}"
        PORT_WIREGUARD=$(ask_port "WIREGUARD" "${SINGBOX_PORT_WIREGUARD:-}" 51820)
        info "${SB_TEXT[198]} $PORT_WIREGUARD${SB_TEXT[199]}"
    fi
    info "${SB_TEXT[200]}"
}

get_config

# -----------------------
# 安装 sing-box
install_singbox() {
    info "${SB_TEXT[201]}"

    if command -v sing-box >/dev/null 2>&1; then
        CURRENT_VERSION=$(sing-box version 2>/dev/null | head -1 || echo "unknown")
        warn "${SB_TEXT[202]} $CURRENT_VERSION"
        REINSTALL=y
        if [[ "$SINGBOX_VERSION" != latest && "$(binary_version "$(command -v sing-box)")" == "$SINGBOX_VERSION" ]]; then
            prompt -p "${SB_TEXT[203]} " REINSTALL
            if [[ ! "$REINSTALL" =~ ^[Yy]$ ]]; then
                info "${SB_TEXT[204]}"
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
        info "${SB_TEXT[205]}"
        return 0
    fi

    info "${SB_TEXT[206]}"

    if ! command -v sing-box >/dev/null 2>&1; then
        err "${SB_TEXT[207]}"
        exit 1
    fi

    REALITY_KEYS=$(sing-box generate reality-keypair) || {
        err "${SB_TEXT[208]}"
        exit 1
    }

    REALITY_PK=$(echo "$REALITY_KEYS" | grep "PrivateKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_PUB=$(echo "$REALITY_KEYS" | grep "PublicKey" | awk '{print $NF}' | tr -d '\r')
    REALITY_SID=$(sing-box generate rand 8 --hex) || {
        err "${SB_TEXT[209]}"
        exit 1
    }

    if [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "${SB_TEXT[210]}"
        exit 1
    fi

    mkdir -p "$STATE"
    echo -n "$REALITY_PUB" > "$STATE/.reality_pub"
    echo -n "$REALITY_SID" > "$STATE/.reality_sid"

    info "${SB_TEXT[211]}"
}

generate_reality_keys

generate_cert() {
    if ! $ENABLE_HY2 && ! $ENABLE_TUIC && ! $ENABLE_VLESS_TLS && ! $ENABLE_ANYTLS_TLS && ! $ENABLE_TROJAN_TLS && ! $ENABLE_VMESS_WS; then
        info "${SB_TEXT[212]}"
        return 0
    fi
    ensure_cert
}
generate_cert
create_config() {
    info "${SB_TEXT[213]} $CONFIG_PATH"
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
        generate_wg_keys || { err "${SB_TEXT[214]}"; exit 1; }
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
    info "${SB_TEXT[215]} $STATE/.config_cache"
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
        err "${SB_TEXT[216]}"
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
    info "${SB_TEXT[217]} $PUB_IP"
else
    PUB_IP=$(get_public_ip || echo "YOUR_SERVER_IP")
    if [ "$PUB_IP" = "YOUR_SERVER_IP" ]; then
        warn "${SB_TEXT[218]}"
    else
        info "${SB_TEXT[219]} $PUB_IP"
    fi
fi

# -----------------------
# IPv6 公网地址探测（仅提示，不改变节点链接；有 IPv6 时客户端可用它直连）
PUB_IP6=$(curl -6 -s --max-time 5 https://api6.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
if [[ "$PUB_IP6" == *:* ]]; then
    info "${SB_TEXT[220]} $PUB_IP6${SB_TEXT[221]}$PUB_IP6]${SB_TEXT[71]}"
fi

# 防火墙/安全组提醒
warn "${SB_TEXT[222]}"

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
            echo "${SB_TEXT[223]} ${HY2_MPORT}${SB_TEXT[224]} ${PORT_HY2}${SB_TEXT[225]}"
            echo "  iptables -t nat -A PREROUTING -p udp --dport ${HY2_MPORT/-/:/} -j REDIRECT --to-ports ${PORT_HY2}"
            echo "  ${SB_TEXT[226]} ${HY2_MPORT} redirect to :${PORT_HY2} ${SB_TEXT[71]}"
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
        echo "${SB_TEXT[227]}"
        echo "shadowtls://$(url_encode "$PSK_SHADOWTLS")@${host}:${PORT_SHADOWTLS}?sni=${SHADOWTLS_SNI:-www.microsoft.com}&version=3#shadowtls${suffix}"
        echo "${SB_TEXT[228]} ${PORT_SS:-}${SB_TEXT[229]} ${SS_METHOD}${SB_TEXT[230]}"
        echo ""
    fi

    if $ENABLE_SOCKS; then
        echo "=== SOCKS5 ==="
        echo "socks5://$(url_encode "$SOCKS_USER"):$(url_encode "$SOCKS_PSK")@${host}:${PORT_SOCKS}#socks${suffix}"
        echo ""
    fi

    if $ENABLE_HTTP; then
        echo "${SB_TEXT[231]}"
        echo "http://$(url_encode "$HTTP_USER"):$(url_encode "$HTTP_PSK")@${host}:${PORT_HTTP}#http${suffix}"
        echo ""
    fi

    if $ENABLE_WIREGUARD; then
        echo "=== WireGuard ==="
        echo "${SB_TEXT[232]}"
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
    info "${SB_TEXT[233]}"
}

# 终端二维码（qrencode 存在时）
show_qr_codes() {
    if ! command -v qrencode >/dev/null 2>&1; then
        info "${SB_TEXT[234]}"
        return 0
    fi
    local line
    { render_links | grep -E '^(ss|hy2|tuic|vless|anytls|trojan|vmess|naive\+https|shadowtls|socks5|http)://' || true; } | while IFS= read -r line; do
        echo "${SB_TEXT[235]} $line"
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
info "${SB_TEXT[236]} $SERVICE_PATH"
info "${SB_TEXT[237]} $LIVE${SB_TEXT[238]}"
echo ""
info "${SB_TEXT[239]} $INIT_SYS${SB_TEXT[10]}"
case "$INIT_SYS" in
    systemd)
        echo "   ${SB_TEXT[240]}"
        echo "   ${SB_TEXT[241]}" ;;
    openrc)
        echo "   ${SB_TEXT[242]}"
        echo "   ${SB_TEXT[243]}" ;;
    procd)
        echo "   ${SB_TEXT[244]}"
        echo "   ${SB_TEXT[245]}" ;;
    runit)
        echo "   ${SB_TEXT[246]}"
        echo "   ${SB_TEXT[247]}" ;;
    *)
        echo "   ${SB_TEXT[248]}"
        echo "   ${SB_TEXT[243]}" ;;
esac
echo ""
echo "=========================================="

# -----------------------
install_panel
info "${SB_TEXT[249]}"
