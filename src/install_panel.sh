install_panel() {
# 创建 sb 管理脚本
SB_PATH="/usr/local/bin/candies-sb"
info "正在创建 candies-sb 管理面板: $SB_PATH"

mkdir -p /usr/local/bin
panel_tmp=$(mktemp "$SB_PATH.new.XXXXXXXX")
trap 'rm -f "$panel_tmp"' EXIT
if [[ -n "${panel_source:-}" ]]; then
    [[ -f "$panel_source" ]] || { err "Missing installer: $panel_source"; exit 1; }
    awk '/^cat .*<<.SB_SCRIPT.$/ {inside=1; next} /^SB_SCRIPT$/ && inside {exit} inside' "$panel_source" > "$panel_tmp"
    grep -q '^action_add_protocol()' "$panel_tmp" && grep -q '^show_menu()' "$panel_tmp" ||
        { err "Invalid panel source"; exit 1; }
else
cat > "$panel_tmp" <<'SB_SCRIPT'
# include: panel
SB_SCRIPT
fi
bash -n "$panel_tmp"
if [[ -f "$SB_PATH" ]]; then
    old_panel=$(mktemp "$SB_PATH.bak.XXXXXXXX")
    cp "$SB_PATH" "$old_panel" || { err "管理面板备份失败"; exit 1; }
    chmod 700 "$old_panel"
    info "旧面板备份 $old_panel"
fi
chmod 700 "$panel_tmp"
mv -f "$panel_tmp" "$SB_PATH"
trap - EXIT
ln -sf /usr/local/bin/candies-sb /usr/bin/candies-sb || warn "可直接使用 $SB_PATH"
info "✅ 管理面板已创建,可输入 candies-sb 打开管理面板"
}
