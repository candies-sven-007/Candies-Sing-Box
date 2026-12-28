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
