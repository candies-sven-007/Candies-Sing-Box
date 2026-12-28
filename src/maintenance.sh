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
