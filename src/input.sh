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
