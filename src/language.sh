# Shell-quoted UI tables are generated separately for each executable.
set_language() {
    case "$1" in
        1|zh_CN|zh-CN) LANG_CODE=zh_CN ;;
        2|zh_TW|zh-TW) LANG_CODE=zh_TW ;;
        3|ja|ja_JP) LANG_CODE=ja ;;
        4|en|en_US) LANG_CODE=en ;;
        *) return 1 ;;
    esac
    # generated: messages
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
        ask=0 # generated: language prompt
        if (( ask )); then choose_language; fi
    fi
}
