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
# include: relay
RELAY_EOF
    printf 'relay_language=%s\n' "$LANG_CODE" >> "$RELAY_SCRIPT"
    printf 'init_language relay "$@"\n' >> "$RELAY_SCRIPT"
    printf 'install_relay "%s"\n' "$payload" >> "$RELAY_SCRIPT"
    bash -n "$RELAY_SCRIPT"
    chmod 700 "$RELAY_SCRIPT"
    info "线路机脚本已保存 $RELAY_SCRIPT，内含凭据，请安全传输并在使用后删除"
    if [[ "$SHOW_SECRETS" == 1 ]]; then cat "$RELAY_SCRIPT"; fi
}
