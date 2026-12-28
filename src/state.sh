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
