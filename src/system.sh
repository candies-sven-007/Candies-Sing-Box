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
