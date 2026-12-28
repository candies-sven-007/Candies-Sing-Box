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


# include: system
# include: input
# include: state
# include: download
