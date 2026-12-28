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
