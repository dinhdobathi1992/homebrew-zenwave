#!/usr/bin/env bash
# Copyright 2026, Command Line Inc.
# SPDX-License-Identifier: Apache-2.0
#
# ZenWave installer for macOS (Apple Silicon) and Linux (x64 / arm64).
# Safe under `curl -fsSL https://wave.zens.vn/install.sh | bash` and
# compatible with macOS /bin/bash 3.2.
set -euo pipefail

# Defaults and constants
REPO_SLUG="dinhdobathi1992/homebrew-zenwave"
DEFAULT_BASE_URL="https://github.com/${REPO_SLUG}/releases/download"
LATEST_PAGE_URL="https://github.com/${REPO_SLUG}/releases/latest"
LATEST_API_URL="https://api.github.com/repos/${REPO_SLUG}/releases/latest"
ISSUES_URL="https://github.com/${REPO_SLUG}/issues"
INSTALLER_URL="https://wave.zens.vn/install.sh"
MIN_GLIBC_MAJOR=2
MIN_GLIBC_MINOR=28

# CLI option state
OPT_VERSION="${ZENWAVE_VERSION:-}"
OPT_USER=0
OPT_METHOD=""
OPT_METHOD_FORCED=0
OPT_YES=0
OPT_FORCE=0
OPT_NO_LAUNCH=0
OPT_QUIET=0

# Terminal capability state
IS_TTY=0
USE_COLOR=0
USE_TRUECOLOR=0
USE_UNICODE=0
TERM_COLS=80
BOX_INNER=68

# ANSI style strings (empty in plain mode)
C_RESET=""
C_BOLD=""
C_DIM=""
C_CYAN=""
C_GREEN=""
C_YELLOW=""
C_RED=""
C_BORDER=""
C_GRAD1=""
C_GRAD2=""
C_GRAD3=""
C_GRAD4=""
C_GRAD5=""

# Glyph strings (ASCII fallbacks when non-UTF-8)
G_OK="+"
G_FAIL="x"
G_ARROW="->"
G_DOT="-"
G_TL="+"
G_TR="+"
G_BL="+"
G_BR="+"
G_H="-"
G_V="|"
G_BAR_FILL="#"
G_BAR_HEAD=">"
G_BAR_EMPTY="-"

# Runtime / cleanup state
TMP_DIR=""
KEEP_TMP=0
SPINNER_PID=""
CURL_PID=""
CURSOR_HIDDEN=0
AFTER_BLANK_LINE=0

# Detected platform / release state
OS_KIND=""
OS_PRETTY=""
ARCH=""
GLIBC_VER=""
DISTRO_ID=""
DISTRO_LIKE=""
METHOD=""
INSTALL_LOCATION=""
USER_DIR=""
APP_DIR=""
APP_PATH=""
INSTALLED_VERSION=""
EXISTING_METHOD=""
TARGET_VERSION=""
IS_LATEST=0
ASSET_NAME=""
BASE_URL=""
ASSET_URL=""
SUMS_URL=""
TEST_FEED_NOTICE=""
SUDO_FALLBACK_NOTICE=""
TAR_SANDBOX_WARNING=""
LINUX_RUNNING_WARNING=0
SUDO_CMD=""
RPM_TOOL=""
DOWNLOAD_PATH=""
TOTAL_STEPS=6
CUR_STEP=0

# ---------------------------------------------------------------------------
# Usage & CLI parsing
# ---------------------------------------------------------------------------

usage() {
    cat <<'EOF'
ZenWave Installer

Usage:
  curl -fsSL https://wave.zens.vn/install.sh | bash
  curl -fsSL https://wave.zens.vn/install.sh | bash -s -- [options]

Options:
  --version <ver>       Install a specific version (e.g. 0.19.0)
  --user                Install Linux tarball into ~/.local/opt/zenwave (no root)
  --method <m>          Force Linux install method: deb, rpm, or tar
  -y, --yes             Answer yes to prompts
  --force               Reinstall even if already up to date
  --no-launch           Do not open ZenWave after installing on macOS
  -q, --quiet           Steps only (skip the banner)
  -h, --help            Show this help message

Environment variables:
  ZENWAVE_VERSION       Same as --version
  ZENWAVE_APP_DIR       macOS destination directory (default /Applications; implies --no-launch)
  ZENWAVE_USER_DIR      Linux tar install directory (default ~/.local/opt/zenwave)
  NO_COLOR              Disable colour and animation
EOF
}

valid_version() {
    local v="$1"
    local ver_re='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'
    [[ $v =~ $ver_re ]]
}

tty_ok() {
    ( : </dev/tty ) 2>/dev/null
}

run_curl() {
    if [ "${ZENWAVE_INSTALL_ALLOW_HTTP:-0}" = "1" ]; then
        curl "$@"
    else
        curl --proto '=https' --proto-redir '=https' "$@"
    fi
}

# Compare two versions (supports Debian/RPM ~ or semver - pre-release).
# Returns 0 if $1 < $2, 1 otherwise.
ver_lt() {
    awk -v a="$1" -v b="$2" '
        function split_pre(v, out,    p) {
            gsub(/-/, "~", v)
            p = index(v, "~")
            if (p > 0) {
                out[1] = substr(v, 1, p - 1)
                out[2] = substr(v, p + 1)
                out[3] = 1
            } else {
                out[1] = v
                out[2] = ""
                out[3] = 0
            }
        }
        function cmp_dotted(x, y,    na, nb, xa, yb, n, i, ai, bi) {
            na = split(x, xa, ".")
            nb = split(y, yb, ".")
            n = (na > nb ? na : nb)
            for (i = 1; i <= n; i++) {
                ai = (i <= na ? xa[i] : "")
                bi = (i <= nb ? yb[i] : "")
                if (ai == bi) continue
                if (ai ~ /^[0-9]+$/ && bi ~ /^[0-9]+$/) {
                    return (ai + 0 < bi + 0) ? -1 : 1
                }
                return (ai < bi) ? -1 : 1
            }
            return 0
        }
        BEGIN {
            split_pre(a, pa)
            split_pre(b, pb)
            c = cmp_dotted(pa[1], pb[1])
            if (c != 0) exit (c < 0 ? 0 : 1)
            if (pa[3] != pb[3]) exit (pa[3] > pb[3] ? 0 : 1)
            if (pa[3] == 0) exit 1
            c = cmp_dotted(pa[2], pb[2])
            exit (c < 0 ? 0 : 1)
        }
    '
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --version)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                printf 'Error: --version requires a value\n\n' >&2
                usage >&2
                exit 1
            fi
            OPT_VERSION="$2"
            shift 2
            ;;
        --version=*)
            OPT_VERSION="${1#--version=}"
            if [ -z "$OPT_VERSION" ]; then
                printf 'Error: --version requires a value\n\n' >&2
                usage >&2
                exit 1
            fi
            shift
            ;;
        --user)
            OPT_USER=1
            shift
            ;;
        --method)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                printf 'Error: --method requires deb, rpm, or tar\n\n' >&2
                usage >&2
                exit 1
            fi
            OPT_METHOD="$2"
            OPT_METHOD_FORCED=1
            shift 2
            ;;
        --method=*)
            OPT_METHOD="${1#--method=}"
            OPT_METHOD_FORCED=1
            shift
            ;;
        -y|--yes)
            OPT_YES=1
            shift
            ;;
        --force)
            OPT_FORCE=1
            shift
            ;;
        --no-launch)
            OPT_NO_LAUNCH=1
            shift
            ;;
        -q|--quiet)
            OPT_QUIET=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Error: unknown option: %s\n\n' "$1" >&2
            usage >&2
            exit 1
            ;;
        esac
    done

    if [ -n "$OPT_METHOD" ]; then
        case "$OPT_METHOD" in
        deb|rpm|tar) ;;
        *)
            printf 'Error: invalid --method "%s" (expected deb, rpm, or tar)\n\n' "$OPT_METHOD" >&2
            usage >&2
            exit 1
            ;;
        esac
    fi

    if [ -n "$OPT_VERSION" ]; then
        OPT_VERSION="${OPT_VERSION#zw-v}"
        OPT_VERSION="${OPT_VERSION#v}"
        if ! valid_version "$OPT_VERSION"; then
            printf 'Error: invalid version "%s" (expected X.Y.Z or X.Y.Z-rc.N)\n' "$OPT_VERSION" >&2
            exit 1
        fi
    fi

    if [ -n "${ZENWAVE_APP_DIR:-}" ]; then
        OPT_NO_LAUNCH=1
    fi
}

# ---------------------------------------------------------------------------
# Terminal capabilities & formatting helpers
# ---------------------------------------------------------------------------

init_ui() {
    if [ -t 1 ]; then
        IS_TTY=1
    else
        IS_TTY=0
    fi

    local term_val="${TERM:-}"
    if [ "$IS_TTY" -eq 1 ] && [ -z "${NO_COLOR+x}" ] && [ "$term_val" != "dumb" ]; then
        USE_COLOR=1
    else
        USE_COLOR=0
    fi

    local colorterm="${COLORTERM:-}"
    if [ "$USE_COLOR" -eq 1 ] && { [ "$colorterm" = "truecolor" ] || [ "$colorterm" = "24bit" ]; }; then
        USE_TRUECOLOR=1
    else
        USE_TRUECOLOR=0
    fi

    local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    case "$loc" in
    *UTF-8*|*utf-8*|*utf8*|*UTF8*)
        USE_UNICODE=1
        ;;
    *)
        USE_UNICODE=0
        ;;
    esac

    TERM_COLS=80
    if [ "$IS_TTY" -eq 1 ]; then
        local c=""
        if command -v stty >/dev/null 2>&1; then
            c="$({ stty size <&1; } 2>/dev/null | awk '{print $2}' || true)"
            if [ -z "$c" ] && tty_ok; then
                c="$({ stty size </dev/tty; } 2>/dev/null | awk '{print $2}' || true)"
            fi
        fi
        if [ -z "$c" ] && command -v tput >/dev/null 2>&1; then
            c="$(tput cols 2>/dev/null || true)"
        fi
        if [ -z "$c" ] && [ -n "${COLUMNS:-}" ]; then
            c="$COLUMNS"
        fi
        case "$c" in
        ''|*[!0-9]*) TERM_COLS=80 ;;
        *)
            if [ "$c" -gt 0 ]; then
                TERM_COLS="$c"
            fi
            ;;
        esac
    fi

    # Keep boxes comfortably inside terminal width with 2-space left margin
    # (74 inner fits full 64-hex SHA-256 lines at 80 cols; 84 inner looks crisp at 100 cols)
    BOX_INNER=$((TERM_COLS - 6))
    if [ "$BOX_INNER" -gt 84 ]; then
        BOX_INNER=84
    fi
    if [ "$BOX_INNER" -lt 52 ]; then
        BOX_INNER=52
    fi

    if [ "$USE_COLOR" -eq 1 ]; then
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        if [ "$USE_TRUECOLOR" -eq 1 ]; then
            C_CYAN=$'\033[38;2;56;189;248m'
            C_GREEN=$'\033[38;2;74;222;128m'
            C_YELLOW=$'\033[38;2;250;204;21m'
            C_RED=$'\033[38;2;248;113;113m'
            C_BORDER=$'\033[38;2;96;116;148m'
            C_GRAD1=$'\033[38;2;56;189;248m'
            C_GRAD2=$'\033[38;2;96;165;250m'
            C_GRAD3=$'\033[38;2;129;140;248m'
            C_GRAD4=$'\033[38;2;167;139;250m'
            C_GRAD5=$'\033[38;2;192;132;252m'
        else
            C_CYAN=$'\033[38;5;39m'
            C_GREEN=$'\033[38;5;77m'
            C_YELLOW=$'\033[38;5;221m'
            C_RED=$'\033[38;5;203m'
            C_BORDER=$'\033[38;5;67m'
            C_GRAD1=$'\033[38;5;39m'
            C_GRAD2=$'\033[38;5;75m'
            C_GRAD3=$'\033[38;5;105m'
            C_GRAD4=$'\033[38;5;141m'
            C_GRAD5=$'\033[38;5;177m'
        fi
    fi

    if [ "$USE_UNICODE" -eq 1 ]; then
        G_OK="✓"
        G_FAIL="✗"
        G_ARROW="→"
        G_DOT="·"
        G_TL="╭"
        G_TR="╮"
        G_BL="╰"
        G_BR="╯"
        G_H="─"
        G_V="│"
        G_BAR_FILL="━"
        G_BAR_HEAD="╸"
        G_BAR_EMPTY="─"
    fi
}

repeat_char() {
    local ch="$1"
    local count="$2"
    if [ "$count" -le 0 ]; then
        return 0
    fi
    awk -v c="$ch" -v n="$count" 'BEGIN { for (i = 0; i < n; i++) printf "%s", c }'
}

# Character count (Unicode-aware via awk length on UTF-8 locale or wc -m)
str_len() {
    printf '%s' "$1" | wc -m | tr -d ' '
}

truncate_text() {
    local s="$1"
    local max="$2"
    local len
    len="$(str_len "$s")"
    if [ "$len" -le "$max" ]; then
        printf '%s' "$s"
        return 0
    fi
    if [ "$max" -le 3 ]; then
        awk -v s="$s" -v m="$max" 'BEGIN { print substr(s, 1, m) }'
        return 0
    fi
    local ell="..."
    local keep=$((max - 3))
    if [ "$USE_UNICODE" -eq 1 ]; then
        ell="…"
        keep=$((max - 1))
    fi
    awk -v s="$s" -v k="$keep" -v e="$ell" 'BEGIN { printf "%s%s", substr(s, 1, k), e }'
}

box_top() {
    local title="$1"
    local color="$2"
    AFTER_BLANK_LINE=0
    if [ "$USE_COLOR" -eq 0 ]; then
        printf '  %s\n' "--- ${title} ---"
        return 0
    fi
    local tlen
    tlen="$(str_len "$title")"
    local rem=$((BOX_INNER - tlen - 1))
    if [ "$rem" -lt 1 ]; then
        rem=1
    fi
    local right_bar
    right_bar="$(repeat_char "$G_H" "$rem")"
    printf '  %s%s%s %s%s%s%s %s%s%s\n' \
        "$color" "$G_TL" "$G_H" \
        "$C_BOLD" "$title" "$C_RESET" \
        "$color" "$right_bar" "$G_TR" "$C_RESET"
}

box_bottom() {
    local color="$1"
    if [ "$USE_COLOR" -eq 0 ]; then
        return 0
    fi
    local bar
    bar="$(repeat_char "$G_H" "$((BOX_INNER + 2))")"
    printf '  %s%s%s%s%s\n' "$color" "$G_BL" "$bar" "$G_BR" "$C_RESET"
}

box_blank() {
    local color="$1"
    if [ "$USE_COLOR" -eq 0 ]; then
        return 0
    fi
    local pad
    pad="$(repeat_char " " "$((BOX_INNER + 2))")"
    printf '  %s%s%s%s%s%s\n' "$color" "$G_V" "$C_RESET" "$pad" "$color$G_V" "$C_RESET"
}

# Single line inside box: box_line <border_color> <text_color> <plain_text>
box_line() {
    local bcol="$1"
    local tcol="$2"
    local raw="$3"
    if [ "$USE_COLOR" -eq 0 ]; then
        printf '  %s\n' "$raw"
        return 0
    fi
    local text
    text="$(truncate_text "$raw" "$BOX_INNER")"
    local len
    len="$(str_len "$text")"
    local pad_n=$((BOX_INNER - len))
    local pad=""
    if [ "$pad_n" -gt 0 ]; then
        pad="$(repeat_char " " "$pad_n")"
    fi
    printf '  %s%s%s %s%s%s%s %s%s%s\n' \
        "$bcol" "$G_V" "$C_RESET" \
        "$tcol" "$text" "$C_RESET" \
        "$pad" "$bcol" "$G_V" "$C_RESET"
}

# Two-column key/value row inside box (wraps long values onto indented continuation lines)
box_kv() {
    local bcol="$1"
    local label="$2"
    local val="$3"
    local vcol="${4:-}"
    local key_w=15
    if [ "$USE_COLOR" -eq 0 ]; then
        printf '  %-15s %s\n' "$label" "$val"
        return 0
    fi
    local max_val=$((BOX_INNER - key_w - 1))
    local vlen
    vlen="$(str_len "$val")"
    if [ "$vlen" -le "$max_val" ]; then
        local llen lpad_n rpad_n lpad rpad
        llen="$(str_len "$label")"
        lpad_n=$((key_w - llen))
        [ "$lpad_n" -lt 0 ] && lpad_n=0
        lpad="$(repeat_char " " "$lpad_n")"
        rpad_n=$((max_val - vlen))
        [ "$rpad_n" -lt 0 ] && rpad_n=0
        rpad="$(repeat_char " " "$rpad_n")"
        printf '  %s%s%s %s%s%s%s %s%s%s%s %s%s%s\n' \
            "$bcol" "$G_V" "$C_RESET" \
            "$C_DIM" "$label" "$C_RESET" "$lpad" \
            "$vcol" "$val" "$C_RESET" "$rpad" \
            "$bcol" "$G_V" "$C_RESET"
        return 0
    fi

    # Wrap value across multiple lines aligned under the value column
    local first=1
    local line=""
    local word
    for word in $val; do
        if [ -z "$line" ]; then
            line="$word"
        else
            local cand="${line} ${word}"
            if [ "$(str_len "$cand")" -le "$max_val" ]; then
                line="$cand"
            else
                if [ "$first" -eq 1 ]; then
                    box_kv "$bcol" "$label" "$(truncate_text "$line" "$max_val")" "$vcol"
                    first=0
                else
                    box_kv "$bcol" "" "$(truncate_text "$line" "$max_val")" "$vcol"
                fi
                line="$word"
            fi
        fi
    done
    if [ -n "$line" ]; then
        if [ "$first" -eq 1 ]; then
            box_kv "$bcol" "$label" "$(truncate_text "$line" "$max_val")" "$vcol"
        else
            box_kv "$bcol" "" "$(truncate_text "$line" "$max_val")" "$vcol"
        fi
    fi
}

# Wrapped text lines inside a box (word-wraps at BOX_INNER)
box_wrap() {
    local bcol="$1"
    local tcol="$2"
    local text="$3"
    local line=""
    local word
    for word in $text; do
        if [ -z "$line" ]; then
            line="$word"
        else
            local cand="${line} ${word}"
            local clen
            clen="$(str_len "$cand")"
            if [ "$clen" -le "$BOX_INNER" ]; then
                line="$cand"
            else
                box_line "$bcol" "$tcol" "$line"
                line="$word"
            fi
        fi
    done
    if [ -n "$line" ]; then
        box_line "$bcol" "$tcol" "$line"
    fi
}

print_banner() {
    if [ "$OPT_QUIET" -eq 1 ]; then
        return 0
    fi
    local tag_mode="latest"
    if [ -n "$OPT_VERSION" ]; then
        tag_mode="v${OPT_VERSION}"
    fi
    if [ "$USE_COLOR" -eq 0 ]; then
        printf '  ZenWave\n'
        printf '  installer - %s %s - %s\n\n' "$OS_KIND" "$ARCH" "$tag_mode"
        return 0
    fi
    if [ "$USE_UNICODE" -eq 1 ]; then
        printf '  %s%s███████╗███████╗███╗   ██╗██╗    ██╗ █████╗ ██╗   ██╗███████╗%s\n' "$C_BOLD" "$C_GRAD1" "$C_RESET"
        printf '  %s%s╚══███╔╝██╔════╝████╗  ██║██║    ██║██╔══██╗██║   ██║██╔════╝%s\n' "$C_BOLD" "$C_GRAD2" "$C_RESET"
        printf '  %s%s  ███╔╝ █████╗  ██╔██╗ ██║██║ █╗ ██║███████║██║   ██║█████╗  %s\n' "$C_BOLD" "$C_GRAD3" "$C_RESET"
        printf '  %s%s ███╔╝  ██╔══╝  ██║╚██╗██║██║███╗██║██╔══██║╚██╗ ██╔╝██╔══╝  %s\n' "$C_BOLD" "$C_GRAD4" "$C_RESET"
        printf '  %s%s███████╗███████╗██║ ╚████║╚███╔███╔╝██║  ██║ ╚████╔╝ ███████╗%s\n' "$C_BOLD" "$C_GRAD5" "$C_RESET"
    else
        printf '  %s%s_____         _    _                 %s\n' "$C_BOLD" "$C_GRAD1" "$C_RESET"
        printf '  %s%s|__  /___ _ _ | |  | |__ ___ _____    %s\n' "$C_BOLD" "$C_GRAD2" "$C_RESET"
        printf '  %s%s /_// -_) '\'' \\| |/\\| / _` \\ V / -_)   %s\n' "$C_BOLD" "$C_GRAD4" "$C_RESET"
        printf '  %s%s/___\\___|_||_|__/\\__/\\__,_|\\_/\\___|   %s\n' "$C_BOLD" "$C_GRAD5" "$C_RESET"
    fi
    printf '  %sinstaller %s %s %s %s %s%s\n\n' \
        "$C_DIM" "$G_DOT" "$OS_KIND" "$ARCH" "$G_DOT" "$tag_mode" "$C_RESET"
}

print_system_card() {
    local method_label="$METHOD"
    case "$METHOD" in
    macos) method_label="macOS app (zip)" ;;
    deb) method_label="deb (apt-get)" ;;
    rpm) method_label="rpm (${RPM_TOOL:-dnf})" ;;
    tar) method_label="tar.gz (user)" ;;
    esac

    local ver_label="$TARGET_VERSION"
    if is_already_up_to_date; then
        if [ "$IS_LATEST" -eq 1 ]; then
            ver_label="${TARGET_VERSION} (latest, installed)"
        else
            ver_label="${TARGET_VERSION} (installed)"
        fi
    elif is_same_version_installed; then
        ver_label="${TARGET_VERSION} (reinstall)"
    else
        if [ -n "$INSTALLED_VERSION" ]; then
            ver_label="${INSTALLED_VERSION} ${G_ARROW} ${TARGET_VERSION}"
        fi
        if [ "$IS_LATEST" -eq 1 ]; then
            ver_label="${ver_label} (latest)"
        fi
    fi

    box_top "System" "$C_BORDER"
    box_kv "$C_BORDER" "System" "$OS_PRETTY"
    box_kv "$C_BORDER" "Architecture" "$ARCH"
    box_kv "$C_BORDER" "Install method" "$method_label"
    box_kv "$C_BORDER" "Version" "$ver_label" "$C_CYAN"
    box_kv "$C_BORDER" "Location" "$INSTALL_LOCATION"
    if [ -n "$TEST_FEED_NOTICE" ]; then
        box_kv "$C_BORDER" "Test feed" "$TEST_FEED_NOTICE" "$C_YELLOW"
    fi
    if [ -n "$SUDO_FALLBACK_NOTICE" ]; then
        box_kv "$C_BORDER" "Notice" "$SUDO_FALLBACK_NOTICE" "$C_YELLOW"
    fi
    box_bottom "$C_BORDER"
    printf '\n'
    AFTER_BLANK_LINE=1
}

# ---------------------------------------------------------------------------
# Spinner, step reporting, error box, cleanup
# ---------------------------------------------------------------------------

hide_cursor() {
    if [ "$USE_COLOR" -eq 1 ] && [ "$CURSOR_HIDDEN" -eq 0 ]; then
        printf '\033[?25l'
        CURSOR_HIDDEN=1
    fi
}

show_cursor() {
    if [ "$CURSOR_HIDDEN" -eq 1 ]; then
        printf '\033[?25h'
        CURSOR_HIDDEN=0
    fi
}

stop_spinner() {
    if [ -n "$SPINNER_PID" ]; then
        kill "$SPINNER_PID" >/dev/null 2>&1 || true
        wait "$SPINNER_PID" >/dev/null 2>&1 || true
        SPINNER_PID=""
        if [ "$USE_COLOR" -eq 1 ]; then
            printf '\r\033[K'
        fi
    fi
    show_cursor
}

start_spinner() {
    local title="$1"
    if [ "$USE_COLOR" -eq 0 ]; then
        return 0
    fi
    hide_cursor
    local step_tag="[${CUR_STEP}/${TOTAL_STEPS}]"
    local start_s
    start_s="$(date +%s)"
    (
        local i=0
        local frames
        if [ "$USE_UNICODE" -eq 1 ]; then
            frames="⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏"
        else
            frames="| / - \\"
        fi
        # shellcheck disable=SC2086
        set -- $frames
        local n="$#"
        while :; do
            local idx=$(((i % n) + 1))
            local f
            eval "f=\${$idx}"
            local now elapsed
            now="$(date +%s)"
            elapsed=$((now - start_s))
            if [ "$elapsed" -gt 0 ]; then
                printf '\r\033[K  %s%s%s %s%s%s %s%s%s %s(%ds)%s' \
                    "$C_CYAN" "$f" "$C_RESET" \
                    "$C_DIM" "$step_tag" "$C_RESET" \
                    "$C_BOLD" "$title" "$C_RESET" \
                    "$C_DIM" "$elapsed" "$C_RESET"
            else
                printf '\r\033[K  %s%s%s %s%s%s %s%s%s' \
                    "$C_CYAN" "$f" "$C_RESET" \
                    "$C_DIM" "$step_tag" "$C_RESET" \
                    "$C_BOLD" "$title" "$C_RESET"
            fi
            i=$((i + 1))
            sleep 0.1
        done
    ) &
    SPINNER_PID="$!"
}

step_begin() {
    CUR_STEP=$((CUR_STEP + 1))
    local title="$1"
    local with_spinner="${2:-1}"
    if [ "$with_spinner" -eq 1 ]; then
        start_spinner "$title"
    elif [ "$USE_COLOR" -eq 1 ]; then
        printf '  %s%s%s %s[%d/%d]%s %s%s%s\n' \
            "$C_CYAN" "$G_DOT" "$C_RESET" \
            "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
            "$C_BOLD" "$title" "$C_RESET"
        AFTER_BLANK_LINE=0
    fi
}

step_ok() {
    local title="$1"
    local detail="${2:-}"
    stop_spinner
    AFTER_BLANK_LINE=0
    if [ "$USE_COLOR" -eq 1 ]; then
        if [ -n "$detail" ]; then
            printf '  %s%s%s %s[%d/%d]%s %s%s%s  %s%s%s\n' \
                "$C_GREEN" "$G_OK" "$C_RESET" \
                "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
                "$C_BOLD" "$title" "$C_RESET" \
                "$C_DIM" "$detail" "$C_RESET"
        else
            printf '  %s%s%s %s[%d/%d]%s %s%s%s\n' \
                "$C_GREEN" "$G_OK" "$C_RESET" \
                "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
                "$C_BOLD" "$title" "$C_RESET"
        fi
    else
        if [ -n "$detail" ]; then
            printf '  [%d/%d] OK %s - %s\n' "$CUR_STEP" "$TOTAL_STEPS" "$title" "$detail"
        else
            printf '  [%d/%d] OK %s\n' "$CUR_STEP" "$TOTAL_STEPS" "$title"
        fi
    fi
}

step_fail() {
    local title="$1"
    local detail="${2:-}"
    stop_spinner
    AFTER_BLANK_LINE=0
    if [ "$USE_COLOR" -eq 1 ]; then
        if [ -n "$detail" ]; then
            printf '  %s%s%s %s[%d/%d]%s %s%s%s  %s%s%s\n' \
                "$C_RED" "$G_FAIL" "$C_RESET" \
                "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
                "$C_BOLD" "$title" "$C_RESET" \
                "$C_RED" "$detail" "$C_RESET"
        else
            printf '  %s%s%s %s[%d/%d]%s %s%s%s\n' \
                "$C_RED" "$G_FAIL" "$C_RESET" \
                "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
                "$C_BOLD" "$title" "$C_RESET"
        fi
    else
        if [ -n "$detail" ]; then
            printf '  [%d/%d] FAIL %s - %s\n' "$CUR_STEP" "$TOTAL_STEPS" "$title" "$detail" >&2
        else
            printf '  [%d/%d] FAIL %s\n' "$CUR_STEP" "$TOTAL_STEPS" "$title" >&2
        fi
    fi
}

# Red-bordered error box + exit 1
# die_box <cause> <hint> [extra_line_1] [extra_line_2]
die_box() {
    local cause="$1"
    local hint="$2"
    local extra1="${3:-}"
    local extra2="${4:-}"
    stop_spinner
    if [ "$AFTER_BLANK_LINE" -eq 0 ]; then
        printf '\n' >&2
    fi
    {
        box_top "Error" "$C_RED"
        box_wrap "$C_RED" "${C_BOLD}${C_RED}" "$cause"
        if [ -n "$extra1" ]; then
            box_line "$C_RED" "" "$extra1"
        fi
        if [ -n "$extra2" ]; then
            box_line "$C_RED" "" "$extra2"
        fi
        if [ -n "$hint" ]; then
            box_blank "$C_RED"
            box_wrap "$C_RED" "$C_YELLOW" "$hint"
        fi
        box_blank "$C_RED"
        box_kv "$C_RED" "Issues" "$ISSUES_URL" "$C_DIM"
        box_bottom "$C_RED"
    } >&2
    exit 1
}

cleanup() {
    stop_spinner
    if [ -n "$CURL_PID" ]; then
        kill "$CURL_PID" >/dev/null 2>&1 || true
        wait "$CURL_PID" >/dev/null 2>&1 || true
        CURL_PID=""
    fi
    show_cursor
    if [ "$KEEP_TMP" -eq 0 ] && [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}

on_int() {
    cleanup
    printf '\n  Cancelled\n' >&2
    exit 130
}

on_term() {
    cleanup
    exit 143
}

# ---------------------------------------------------------------------------
# Feed URL validation
# ---------------------------------------------------------------------------

check_http_policy() {
    local url="$1"
    case "$url" in
    http://*)
        if [ "${ZENWAVE_INSTALL_ALLOW_HTTP:-0}" != "1" ]; then
            die_box \
                "Refusing insecure http:// URL: ${url}" \
                "Use https:// or set ZENWAVE_INSTALL_ALLOW_HTTP=1 for local testing."
        fi
        ;;
    https://*) ;;
    *)
        die_box \
            "Invalid URL scheme: ${url}" \
            "Expected an https:// URL."
        ;;
    esac
}

init_feed_urls() {
    if [ -n "${ZENWAVE_INSTALL_BASE_URL:-}" ]; then
        BASE_URL="${ZENWAVE_INSTALL_BASE_URL%/}"
        check_http_policy "$BASE_URL"
        TEST_FEED_NOTICE="using test feed ${BASE_URL}"
    else
        BASE_URL="$DEFAULT_BASE_URL"
    fi

    if [ -n "${ZENWAVE_INSTALL_LATEST_URL:-}" ]; then
        check_http_policy "$ZENWAVE_INSTALL_LATEST_URL"
        if [ -z "$TEST_FEED_NOTICE" ]; then
            TEST_FEED_NOTICE="using test feed ${ZENWAVE_INSTALL_LATEST_URL}"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Step 1: Detect system, glibc, existing install, install method
# ---------------------------------------------------------------------------

read_os_release_field() {
    local key="$1"
    if [ ! -r /etc/os-release ]; then
        return 0
    fi
    awk -F= -v k="$key" '$1 == k {
        v = substr($0, index($0, "=") + 1)
        gsub(/^["'\'']|["'\'']$/, "", v)
        print v
        exit
    }' /etc/os-release
}

check_glibc_floor() {
    local raw
    raw="$(getconf GNU_LIBC_VERSION 2>/dev/null || true)"
    case "$raw" in
    glibc\ *)
        GLIBC_VER="${raw#glibc }"
        ;;
    *)
        die_box \
            "Unsupported C library on Linux (glibc ${MIN_GLIBC_MAJOR}.${MIN_GLIBC_MINOR}+ is required)." \
            "ZenWave Linux packages do not support musl (such as Alpine Linux)."
        ;;
    esac

    local maj min
    maj="$(printf '%s' "$GLIBC_VER" | awk -F. '{print $1 + 0}')"
    min="$(printf '%s' "$GLIBC_VER" | awk -F. '{print $2 + 0}')"
    if [ "$maj" -lt "$MIN_GLIBC_MAJOR" ] || { [ "$maj" -eq "$MIN_GLIBC_MAJOR" ] && [ "$min" -lt "$MIN_GLIBC_MINOR" ]; }; then
        die_box \
            "glibc ${GLIBC_VER} is too old; ZenWave requires glibc ${MIN_GLIBC_MAJOR}.${MIN_GLIBC_MINOR} or newer." \
            "Upgrade to a supported Linux distribution (Ubuntu 22.04+, Debian 12+, Fedora 40+)."
    fi
}

detect_existing_install() {
    INSTALLED_VERSION=""
    EXISTING_METHOD=""
    if [ "$OS_KIND" = "macos" ]; then
        APP_DIR="${ZENWAVE_APP_DIR:-/Applications}"
        case "$APP_DIR" in
        /*) ;;
        *) APP_DIR="${PWD}/${APP_DIR}" ;;
        esac
        APP_DIR="${APP_DIR%/}"
        APP_PATH="${APP_DIR}/ZenWave.app"
        if [ -f "${APP_PATH}/Contents/Info.plist" ]; then
            INSTALLED_VERSION="$(defaults read "${APP_PATH}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)"
            EXISTING_METHOD="macos"
        fi
        return 0
    fi

    USER_DIR="${ZENWAVE_USER_DIR:-$HOME/.local/opt/zenwave}"
    while [ "$USER_DIR" != "/" ] && [ "${USER_DIR%/}" != "$USER_DIR" ]; do
        USER_DIR="${USER_DIR%/}"
    done
    local data_dir="${HOME%/}/.local/share/zenwave"
    if [ "$USER_DIR" = "$data_dir" ]; then
        die_box \
            "ZENWAVE_USER_DIR cannot be ~/.local/share/zenwave (that is ZenWave's data directory)." \
            "Unset ZENWAVE_USER_DIR or point it at ~/.local/opt/zenwave."
    fi

    if command -v dpkg >/dev/null 2>&1; then
        local dpkg_status
        dpkg_status="$(dpkg-query -W -f='${Status}\t${Version}\n' zenwave 2>/dev/null || true)"
        case "$dpkg_status" in
        "install ok installed"*)
            EXISTING_METHOD="deb"
            INSTALLED_VERSION="$(printf '%s' "$dpkg_status" | awk -F'\t' '{print $2}')"
            return 0
            ;;
        esac
    fi

    if command -v rpm >/dev/null 2>&1 && rpm -q zenwave >/dev/null 2>&1; then
        EXISTING_METHOD="rpm"
        INSTALLED_VERSION="$(rpm -q --qf '%{VERSION}\n' zenwave 2>/dev/null || true)"
        return 0
    fi

    if [ -L "${USER_DIR}/current" ]; then
        EXISTING_METHOD="tar"
        local cur_target
        cur_target="$(readlink "${USER_DIR}/current" 2>/dev/null || true)"
        INSTALLED_VERSION="$(basename "$cur_target")"
        return 0
    fi
}

detect_system() {
    if ! command -v curl >/dev/null 2>&1; then
        die_box \
            "curl is required to install ZenWave." \
            "Install curl with your package manager and re-run."
    fi

    local raw_os
    raw_os="$(uname -s)"
    case "$raw_os" in
    Darwin)
        OS_KIND="macos"
        local is_arm64
        is_arm64="$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)"
        if [ "$is_arm64" != "1" ]; then
            die_box \
                "ZenWave builds for Apple Silicon only." \
                "Intel Macs are not supported."
        fi
        ARCH="arm64"
        local mac_ver
        mac_ver="$(sw_vers -productVersion 2>/dev/null || echo "")"
        if [ -n "$mac_ver" ]; then
            OS_PRETTY="macOS ${mac_ver}"
        else
            OS_PRETTY="macOS"
        fi
        METHOD="macos"
        detect_existing_install
        INSTALL_LOCATION="$APP_PATH"
        ;;
    Linux)
        OS_KIND="linux"
        local raw_arch=""
        if command -v dpkg >/dev/null 2>&1; then
            raw_arch="$(dpkg --print-architecture 2>/dev/null || true)"
        fi
        if [ -z "$raw_arch" ]; then
            raw_arch="$(uname -m)"
        fi
        case "$raw_arch" in
        x86_64|amd64) ARCH="x64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *)
            die_box \
                "Unsupported Linux architecture: ${raw_arch}." \
                "ZenWave supports 64-bit x64 (amd64) and arm64 (aarch64) only."
            ;;
        esac

        check_glibc_floor

        DISTRO_ID="$(read_os_release_field ID | tr '[:upper:]' '[:lower:]')"
        DISTRO_LIKE="$(read_os_release_field ID_LIKE | tr '[:upper:]' '[:lower:]')"
        OS_PRETTY="$(read_os_release_field PRETTY_NAME)"
        if [ -z "$OS_PRETTY" ]; then
            OS_PRETTY="Linux (${DISTRO_ID:-unknown})"
        fi

        detect_existing_install

        if [ "$OPT_METHOD_FORCED" -eq 1 ]; then
            METHOD="$OPT_METHOD"
        elif [ "$OPT_USER" -eq 1 ]; then
            METHOD="tar"
        elif [ -n "$EXISTING_METHOD" ]; then
            METHOD="$EXISTING_METHOD"
        else
            local distro_tokens=" ${DISTRO_ID} ${DISTRO_LIKE} "
            case "$distro_tokens" in
            *" debian "*|*" ubuntu "*)
                METHOD="deb"
                ;;
            *" fedora "*|*" rhel "*|*" centos "*)
                METHOD="rpm"
                ;;
            *)
                METHOD="tar"
                ;;
            esac
        fi

        if [ "$METHOD" = "rpm" ]; then
            if command -v dnf >/dev/null 2>&1; then
                RPM_TOOL="dnf"
            elif command -v yum >/dev/null 2>&1; then
                RPM_TOOL="yum"
            else
                if [ "$OPT_METHOD_FORCED" -eq 1 ]; then
                    die_box \
                        "Neither dnf nor yum is installed." \
                        "Re-run with --user to install the tarball instead."
                fi
                METHOD="tar"
            fi
        fi

        # If deb/rpm needs sudo, check whether sudo is missing or unusable without a TTY -> fallback to tar
        # (unless ZenWave is already installed as a deb/rpm package, which must not create a second install)
        if { [ "$METHOD" = "deb" ] || [ "$METHOD" = "rpm" ]; } && [ "$(id -u)" -ne 0 ]; then
            if ! command -v sudo >/dev/null 2>&1; then
                if [ "$EXISTING_METHOD" = "deb" ] || [ "$EXISTING_METHOD" = "rpm" ]; then
                    die_box \
                        "ZenWave is installed as a ${EXISTING_METHOD} package, and updating it needs administrator access." \
                        "Run the installer again from a terminal where sudo works."
                fi
                if [ "$OPT_METHOD_FORCED" -eq 1 ]; then
                    die_box \
                        "sudo is not installed, but --method ${METHOD} requires administrator access." \
                        "Install sudo or re-run with --user to install without administrator access."
                fi
                METHOD="tar"
                SUDO_FALLBACK_NOTICE="sudo not found; falling back to user tar.gz install"
            elif [ -z "${SUDO_ASKPASS:-}" ] && ! sudo -n true >/dev/null 2>&1 && ! tty_ok; then
                if [ "$EXISTING_METHOD" = "deb" ] || [ "$EXISTING_METHOD" = "rpm" ]; then
                    die_box \
                        "ZenWave is installed as a ${EXISTING_METHOD} package, and updating it needs administrator access." \
                        "Run the installer again from a terminal where sudo works."
                fi
                if [ "$OPT_METHOD_FORCED" -eq 1 ]; then
                    die_box \
                        "No interactive terminal for sudo, and --method ${METHOD} requires administrator access." \
                        "Run interactively, configure passwordless sudo, or re-run with --user."
                fi
                METHOD="tar"
                SUDO_FALLBACK_NOTICE="no TTY for sudo; falling back to user tar.gz install"
            fi
        fi

        if [ "$METHOD" = "tar" ]; then
            INSTALL_LOCATION="$USER_DIR"
            # If we fell back from deb/rpm or forced --user, re-check tar installed version
            if [ "$EXISTING_METHOD" != "tar" ]; then
                if [ -L "${USER_DIR}/current" ]; then
                    INSTALLED_VERSION="$(basename "$(readlink "${USER_DIR}/current" 2>/dev/null || true)")"
                else
                    INSTALLED_VERSION=""
                fi
            fi
        else
            INSTALL_LOCATION="/opt/ZenWave"
        fi
        ;;
    *)
        die_box \
            "Unsupported operating system: ${raw_os}." \
            "ZenWave installer supports macOS (Apple Silicon) and 64-bit Linux."
        ;;
    esac

    # Determine step count: add "Request administrator access" when non-root deb/rpm
    if [ "$OS_KIND" = "linux" ] && { [ "$METHOD" = "deb" ] || [ "$METHOD" = "rpm" ]; } && [ "$(id -u)" -ne 0 ]; then
        TOTAL_STEPS=7
    else
        TOTAL_STEPS=6
    fi
}

# ---------------------------------------------------------------------------
# Step 2: Resolve version and asset URL
# ---------------------------------------------------------------------------

resolve_version() {
    if [ -n "$OPT_VERSION" ]; then
        TARGET_VERSION="$OPT_VERSION"
        IS_LATEST=0
    else
        IS_LATEST=1
        local tag=""
        if [ -n "${ZENWAVE_INSTALL_LATEST_URL:-}" ]; then
            tag="$(run_curl -fsSL "$ZENWAVE_INSTALL_LATEST_URL" 2>/dev/null | tr -d '\r\n' || true)"
            tag="${tag#zw-v}"
            tag="${tag#v}"
        else
            local eff_url=""
            eff_url="$(run_curl -fsSLI -o /dev/null -w '%{url_effective}' "$LATEST_PAGE_URL" 2>/dev/null || true)"
            case "$eff_url" in
            */tag/zw-v*)
                tag="${eff_url##*/tag/zw-v}"
                tag="${tag%%\?*}"
                tag="${tag%%#*}"
                ;;
            esac
            if [ -z "$tag" ]; then
                local api_json=""
                api_json="$(run_curl -fsSL "$LATEST_API_URL" 2>/dev/null || true)"
                tag="$(printf '%s\n' "$api_json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"zw-v\([^"]*\)".*/\1/p' | head -n1)"
            fi
        fi

        if [ -z "$tag" ] || ! valid_version "$tag"; then
            step_fail "Find latest version" "could not resolve release tag"
            die_box \
                "Could not determine the latest ZenWave release." \
                "Check your network connection or pass --version <ver>."
        fi
        TARGET_VERSION="$tag"
    fi

    case "$METHOD" in
    macos) ASSET_NAME="ZenWave-darwin-arm64-${TARGET_VERSION}.zip" ;;
    deb)   ASSET_NAME="ZenWave-linux-${ARCH}-${TARGET_VERSION}.deb" ;;
    rpm)   ASSET_NAME="ZenWave-linux-${ARCH}-${TARGET_VERSION}.rpm" ;;
    tar)   ASSET_NAME="ZenWave-linux-${ARCH}-${TARGET_VERSION}.tar.gz" ;;
    esac

    ASSET_URL="${BASE_URL}/zw-v${TARGET_VERSION}/${ASSET_NAME}"
    SUMS_URL="${BASE_URL}/zw-v${TARGET_VERSION}/SHA256SUMS"
}

is_same_version_installed() {
    if [ -z "$INSTALLED_VERSION" ]; then
        return 1
    fi
    if [ "$METHOD" = "deb" ] || [ "$METHOD" = "rpm" ]; then
        local mangled
        mangled="$(printf '%s' "$TARGET_VERSION" | sed 's/-/~/g')"
        if [ "$INSTALLED_VERSION" = "$mangled" ] || [ "$INSTALLED_VERSION" = "$TARGET_VERSION" ]; then
            return 0
        fi
        return 1
    fi
    if [ "$INSTALLED_VERSION" = "$TARGET_VERSION" ]; then
        return 0
    fi
    return 1
}

is_already_up_to_date() {
    if [ "$OPT_FORCE" -eq 1 ]; then
        return 1
    fi
    is_same_version_installed
}

# ---------------------------------------------------------------------------
# Step (optional): Request administrator access (deb / rpm non-root)
# ---------------------------------------------------------------------------

request_sudo() {
    if [ "$OS_KIND" != "linux" ]; then
        return 0
    fi
    if [ "$METHOD" != "deb" ] && [ "$METHOD" != "rpm" ]; then
        return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
        SUDO_CMD=""
        return 0
    fi

    if [ -n "${SUDO_ASKPASS:-}" ]; then
        CUR_STEP=$((CUR_STEP + 1))
        if sudo -A -v >/dev/null 2>&1; then
            SUDO_CMD="sudo -A"
            step_ok "Administrator access" "granted via askpass"
            return 0
        fi
        step_fail "Requesting administrator access" "sudo failed"
        die_box \
            "Administrator authentication failed." \
            "Re-run with --user to install without administrator access."
    fi

    if sudo -n true >/dev/null 2>&1; then
        CUR_STEP=$((CUR_STEP + 1))
        SUDO_CMD="sudo"
        step_ok "Administrator access" "authorized"
        return 0
    fi

    step_begin "Requesting administrator access" 0
    if tty_ok; then
        if sudo -v; then
            SUDO_CMD="sudo"
            step_ok "Administrator access" "authorized"
            return 0
        fi
    fi

    step_fail "Requesting administrator access" "sudo failed"
    die_box \
        "Administrator authentication failed." \
        "Re-run with --user to install without administrator access."
}

# ---------------------------------------------------------------------------
# Download with live progress bar
# ---------------------------------------------------------------------------

format_mb() {
    awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576.0 }'
}

probe_asset_headers() {
    local hdr_file="$TMP_DIR/headers.txt"
    local http_code="000"
    http_code="$(run_curl -sSLI -D "$hdr_file" -o /dev/null -w '%{http_code}' "$ASSET_URL" 2>/dev/null || echo "000")"
    if [ "$http_code" = "404" ]; then
        step_fail "Download" "HTTP 404"
        if [ "$OS_KIND" = "linux" ]; then
            die_box \
                "ZenWave ${TARGET_VERSION} has no Linux build. Linux builds start at 0.19.0." \
                "Upgrade to 0.19.0 or newer, or check ${ISSUES_URL}."
        else
            die_box \
                "Release asset ${ASSET_NAME} was not found (HTTP 404)." \
                "Check that version ${TARGET_VERSION} exists."
        fi
    fi
    if [ "$http_code" != "200" ] && [ "$http_code" != "206" ]; then
        # Some servers reject HEAD; fall back to unknown size and let GET check status
        echo "0"
        return 0
    fi
    # Extract Content-Length from the final header block (after redirects; portable to BSD awk)
    local cl
    cl="$(awk '
        BEGIN { val = 0 }
        {
            line = $0
            gsub(/\r/, "", line)
            low = tolower(line)
            if (low ~ /^http\//) {
                val = 0
            } else if (low ~ /^content-length:/) {
                sub(/^[^:]*:[[:space:]]*/, "", line)
                if (line ~ /^[0-9]+$/) val = line
            }
        }
        END { print val }
    ' "$hdr_file" 2>/dev/null || echo 0)"
    echo "${cl:-0}"
}

draw_progress_line() {
    local got="$1"
    local total="$2"
    local elapsed_ds="$3"
    local step_tag="[${CUR_STEP}/${TOTAL_STEPS}]"
    local pct=0
    if [ "$total" -gt 0 ]; then
        pct=$((got * 100 / total))
        [ "$pct" -gt 100 ] && pct=100
    fi

    local got_mb tot_mb speed_mb eta_s
    got_mb="$(format_mb "$got")"
    tot_mb="$(format_mb "$total")"
    if [ "$elapsed_ds" -gt 0 ]; then
        speed_mb="$(awk -v b="$got" -v ds="$elapsed_ds" 'BEGIN { printf "%.1f", (b / 1048576.0) / (ds / 10.0) }')"
        if [ "$got" -gt 0 ] && [ "$total" -gt "$got" ]; then
            eta_s="$(awk -v g="$got" -v t="$total" -v ds="$elapsed_ds" 'BEGIN {
                bps = g / (ds / 10.0)
                if (bps > 0) printf "%d", (t - g) / bps + 0.5
                else print "?"
            }')"
        else
            eta_s="0"
        fi
    else
        speed_mb="0.0"
        eta_s="?"
    fi

    local metrics
    metrics="$(printf '%3d%%  %s/%s MB  %s MB/s  ETA %ss' "$pct" "$got_mb" "$tot_mb" "$speed_mb" "$eta_s")"
    local prefix_w=$((4 + ${#step_tag} + 13))
    local metrics_w=${#metrics}
    local bar_w=$((TERM_COLS - prefix_w - metrics_w - 4))
    [ "$bar_w" -gt 32 ] && bar_w=32
    [ "$bar_w" -lt 10 ] && bar_w=10

    local filled=$((pct * bar_w / 100))
    local empty=$((bar_w - filled))
    local bar_done=""
    local bar_head=""
    local bar_rest=""
    if [ "$filled" -gt 0 ] && [ "$filled" -lt "$bar_w" ]; then
        bar_done="$(repeat_char "$G_BAR_FILL" "$((filled - 1))")"
        bar_head="$G_BAR_HEAD"
        bar_rest="$(repeat_char "$G_BAR_EMPTY" "$empty")"
    else
        bar_done="$(repeat_char "$G_BAR_FILL" "$filled")"
        bar_rest="$(repeat_char "$G_BAR_EMPTY" "$empty")"
    fi

    printf '\r\033[K  %s%s%s %s%s%s %sDownloading%s  %s%s%s%s%s%s%s  %s%s%s' \
        "$C_CYAN" "$G_DOT" "$C_RESET" \
        "$C_DIM" "$step_tag" "$C_RESET" \
        "$C_BOLD" "$C_RESET" \
        "$C_CYAN" "$bar_done" "$bar_head" "$C_RESET" \
        "$C_DIM" "$bar_rest" "$C_RESET" \
        "$C_DIM" "$metrics" "$C_RESET"
}

download_asset() {
    DOWNLOAD_PATH="${TMP_DIR}/${ASSET_NAME}"
    CUR_STEP=$((CUR_STEP + 1))

    local total_bytes
    total_bytes="$(probe_asset_headers)"
    local start_s
    start_s="$(date +%s)"

    if [ "$USE_COLOR" -eq 0 ]; then
        local http_code
        http_code="$(run_curl -sSL -o "$DOWNLOAD_PATH" -w '%{http_code}' "$ASSET_URL" 2>/dev/null || echo "000")"
        if [ "$http_code" = "404" ]; then
            step_fail "Download" "HTTP 404"
            if [ "$OS_KIND" = "linux" ]; then
                die_box \
                    "ZenWave ${TARGET_VERSION} has no Linux build. Linux builds start at 0.19.0." \
                    "Upgrade to 0.19.0 or newer."
            fi
            die_box "Release asset ${ASSET_NAME} was not found (HTTP 404)." "Verify the version and try again."
        fi
        if [ "$http_code" != "200" ] && [ "$http_code" != "206" ]; then
            step_fail "Download" "HTTP ${http_code}"
            die_box "Failed to download ${ASSET_NAME} (HTTP ${http_code})." "Check your internet connection and retry."
        fi
        local end_s elapsed got_b got_mb
        end_s="$(date +%s)"
        elapsed=$((end_s - start_s))
        [ "$elapsed" -lt 1 ] && elapsed=1
        got_b="$(wc -c <"$DOWNLOAD_PATH" | tr -d ' ')"
        got_mb="$(format_mb "$got_b")"
        step_ok "Download" "${got_mb} MB in ${elapsed}s"
        return 0
    fi

    hide_cursor
    local code_file="$TMP_DIR/download.http"
    run_curl -sSL -o "$DOWNLOAD_PATH" -w '%{http_code}' "$ASSET_URL" >"$code_file" 2>"$TMP_DIR/curl.err" &
    CURL_PID="$!"

    local ticks=0
    local frames
    if [ "$USE_UNICODE" -eq 1 ]; then
        frames="⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏"
    else
        frames="| / - \\"
    fi

    while kill -0 "$CURL_PID" >/dev/null 2>&1; do
        local got_now=0
        if [ -f "$DOWNLOAD_PATH" ]; then
            got_now="$(wc -c <"$DOWNLOAD_PATH" | tr -d ' ')"
        fi
        if [ "$total_bytes" -gt 0 ]; then
            draw_progress_line "$got_now" "$total_bytes" "$ticks"
        else
            # Unknown size: spinner with byte count
            local f
            # shellcheck disable=SC2086
            set -- $frames
            local idx=$(((ticks % $#) + 1))
            eval "f=\${$idx}"
            local got_mb_u
            got_mb_u="$(format_mb "$got_now")"
            printf '\r\033[K  %s%s%s %s[%d/%d]%s %sDownloading%s  %s%s MB%s' \
                "$C_CYAN" "$f" "$C_RESET" \
                "$C_DIM" "$CUR_STEP" "$TOTAL_STEPS" "$C_RESET" \
                "$C_BOLD" "$C_RESET" \
                "$C_DIM" "$got_mb_u" "$C_RESET"
        fi
        ticks=$((ticks + 1))
        sleep 0.1
    done

    local curl_rc=0
    wait "$CURL_PID" || curl_rc=$?
    CURL_PID=""
    printf '\r\033[K'
    show_cursor

    local http_code="000"
    if [ -f "$code_file" ]; then
        http_code="$(cat "$code_file")"
    fi
    if [ "$http_code" = "404" ]; then
        step_fail "Download" "HTTP 404"
        if [ "$OS_KIND" = "linux" ]; then
            die_box \
                "ZenWave ${TARGET_VERSION} has no Linux build. Linux builds start at 0.19.0." \
                "Upgrade to 0.19.0 or newer."
        fi
        die_box "Release asset ${ASSET_NAME} was not found (HTTP 404)." "Verify the version and try again."
    fi
    if [ "$curl_rc" -ne 0 ] || { [ "$http_code" != "200" ] && [ "$http_code" != "206" ]; }; then
        step_fail "Download" "HTTP ${http_code}"
        die_box "Failed to download ${ASSET_NAME} (curl exit ${curl_rc}, HTTP ${http_code})." "Check your internet connection and retry."
    fi

    local end_s elapsed got_b got_mb speed_mb
    end_s="$(date +%s)"
    elapsed=$((end_s - start_s))
    [ "$elapsed" -lt 1 ] && elapsed=1
    got_b="$(wc -c <"$DOWNLOAD_PATH" | tr -d ' ')"
    got_mb="$(format_mb "$got_b")"
    speed_mb="$(awk -v b="$got_b" -v s="$elapsed" 'BEGIN { printf "%.1f", (b / 1048576.0) / s }')"
    step_ok "Download" "${got_mb} MB in ${elapsed}s (${speed_mb} MB/s)"
}

# ---------------------------------------------------------------------------
# Verify SHA-256
# ---------------------------------------------------------------------------

compute_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        return 1
    fi
}

verify_checksum() {
    step_begin "Verify SHA-256" 1
    local sums_file="${TMP_DIR}/SHA256SUMS"
    if ! run_curl -fsSL -o "$sums_file" "$SUMS_URL" 2>/dev/null; then
        rm -f "$DOWNLOAD_PATH"
        step_fail "Verify SHA-256" "could not download SHA256SUMS"
        die_box \
            "Failed to download SHA256SUMS from ${SUMS_URL}." \
            "The downloaded file was deleted. Retry later or verify the release."
    fi

    local expected actual
    expected="$(awk -v f="$ASSET_NAME" '
        {
            name = $2
            sub(/^\*/, "", name)
            if (name == f) { print $1; exit }
        }
    ' "$sums_file" | tr '[:upper:]' '[:lower:]')"

    if ! actual="$(compute_sha256 "$DOWNLOAD_PATH" | tr '[:upper:]' '[:lower:]')"; then
        rm -f "$DOWNLOAD_PATH"
        step_fail "Verify SHA-256" "no sha256 tool"
        die_box \
            "Neither sha256sum nor shasum is installed." \
            "Install coreutils and re-run."
    fi

    if [ -z "$expected" ]; then
        rm -f "$DOWNLOAD_PATH"
        step_fail "Verify SHA-256" "entry missing"
        die_box \
            "SHA-256 entry for ${ASSET_NAME} is missing from SHA256SUMS." \
            "The downloaded file was deleted and nothing was installed." \
            "Expected: <missing>" \
            "Actual:   ${actual}"
    fi

    if [ "$actual" != "$expected" ]; then
        rm -f "$DOWNLOAD_PATH"
        step_fail "Verify SHA-256" "checksum mismatch"
        die_box \
            "SHA-256 checksum mismatch for ${ASSET_NAME}." \
            "The downloaded file was deleted and nothing was installed." \
            "Expected: ${expected}" \
            "Actual:   ${actual}"
    fi

    local short_hash
    short_hash="$(printf '%s' "$actual" | cut -c1-12)"
    step_ok "Verify SHA-256" "${short_hash}..."
}

# ---------------------------------------------------------------------------
# Install: macOS
# ---------------------------------------------------------------------------

escape_ere() {
    # shellcheck disable=SC2016
    printf '%s' "$1" | sed 's/[.[\*^$()+?{|\\]/\\&/g'
}

find_macos_app_pids() {
    local dir_re
    dir_re="$(escape_ere "$APP_DIR")"
    pgrep -f "^${dir_re}/ZenWave\\.app/Contents/MacOS/ZenWave( |\$)" 2>/dev/null || true
}

check_macos_writable() {
    if [ -d "$APP_DIR" ]; then
        if [ ! -w "$APP_DIR" ]; then
            step_fail "Install" "permission denied"
            die_box \
                "Cannot write to ${APP_DIR}." \
                "Check permissions on ${APP_DIR} or set ZENWAVE_APP_DIR to a writable folder."
        fi
    else
        local probe="$APP_DIR"
        while [ "$probe" != "/" ] && [ ! -e "$probe" ]; do
            probe="$(dirname "$probe")"
        done
        if [ ! -d "$probe" ] || [ ! -w "$probe" ]; then
            step_fail "Install" "permission denied"
            die_box \
                "Cannot create ${APP_DIR} (${probe} is not writable)." \
                "Check folder permissions or set ZENWAVE_APP_DIR to a writable folder."
        fi
    fi
    if [ -e "$APP_PATH" ] && [ ! -w "$APP_PATH" ]; then
        step_fail "Install" "permission denied"
        die_box \
            "Cannot modify existing ${APP_PATH}." \
            "Check ownership and permissions on ${APP_PATH} and re-run."
    fi
}

install_macos() {
    step_begin "Install" 1
    local extract_dir="${TMP_DIR}/extract"
    mkdir -p "$extract_dir"
    if ! ditto -x -k "$DOWNLOAD_PATH" "$extract_dir" 2>"$TMP_DIR/ditto.err"; then
        step_fail "Install" "failed to extract zip"
        die_box "Failed to extract ${ASSET_NAME} with ditto." "Ensure enough disk space is available and retry."
    fi

    local staged_app="${extract_dir}/ZenWave.app"
    if [ ! -d "$staged_app" ]; then
        step_fail "Install" "ZenWave.app missing in zip"
        die_box "Archive did not contain ZenWave.app." "Report this release packaging issue."
    fi

    if ! codesign --verify --deep --strict "$staged_app" >/dev/null 2>&1; then
        step_fail "Install" "codesign verification failed"
        die_box "Code signature verification failed for ZenWave.app." "Refusing to install an unverified bundle."
    fi

    local staged_ver
    staged_ver="$(defaults read "${staged_app}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)"
    if [ "$staged_ver" != "$TARGET_VERSION" ]; then
        step_fail "Install" "version mismatch (${staged_ver})"
        die_box \
            "App bundle version is '${staged_ver}', expected '${TARGET_VERSION}'." \
            "Refusing to install mismatched app bundle."
    fi

    # Verify target directory and existing app are writable before quitting anything
    check_macos_writable

    local running_pids
    running_pids="$(find_macos_app_pids)"

    # Always confirm before quitting on both the inline path and the detached helper path
    if [ -n "$running_pids" ]; then
        stop_spinner
        if [ "$OPT_YES" -ne 1 ]; then
            if tty_ok; then
                local reply=""
                printf '  %sZenWave is running. Quit it to update? [Y/n] %s' "$C_YELLOW" "$C_RESET"
                read -r reply </dev/tty || reply="n"
                case "$reply" in
                n|N|no|NO)
                    die_box "Update cancelled while ZenWave is running." "Quit ZenWave and re-run the installer."
                    ;;
                esac
            else
                die_box \
                    "ZenWave is running and no interactive TTY is available to confirm quitting." \
                    "Quit ZenWave first, or re-run with --yes."
            fi
        fi
    fi

    # If running inside ZenWave itself and updating the real /Applications/ZenWave.app, hand off to detached helper
    if [ -n "$running_pids" ] && [ -n "${WAVETERM_VERSION:-}" ] && [ -z "${ZENWAVE_APP_DIR:-}" ]; then
        local helper="${TMP_DIR}/zw-swap.sh"
        local log_dir="${HOME}/Library/Logs"
        mkdir -p "$log_dir"
        local pid_list
        pid_list="$(printf '%s' "$running_pids" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        cat >"$helper" <<'SWAP_EOF'
#!/usr/bin/env bash
set -uo pipefail
APP_DIR="$1"
STAGED_APP="$2"
OLD_VER="$3"
TMP_ROOT="$4"
NO_LAUNCH="$5"
TARGET_PIDS="$6"
APP_PATH="${APP_DIR}/ZenWave.app"
LOG_FILE="${HOME}/Library/Logs/zenwave-install.log"
mkdir -p "$(dirname "$LOG_FILE")"
exec >>"$LOG_FILE" 2>&1

printf '=== ZenWave detached swap (%s) ===\n' "$(date)"
for p in $TARGET_PIDS; do
    kill -TERM "$p" >/dev/null 2>&1 || true
done
PID_RE="$(printf '%s' "$APP_DIR" | sed 's/[.[\*^$()+?{|\\]/\\&/g')/ZenWave\\.app/Contents/MacOS/ZenWave( |$)"

WAITED=0
while [ "$WAITED" -lt 120 ]; do
    if ! pgrep -f "^${PID_RE}" >/dev/null 2>&1; then
        break
    fi
    sleep 1
    WAITED=$((WAITED + 1))
done

if pgrep -f "^${PID_RE}" >/dev/null 2>&1; then
    printf 'Timed out after 120s waiting for ZenWave to quit; leaving existing app untouched.\n'
    rm -rf "$TMP_ROOT"
    exit 1
fi

BACKUP="${TMP_ROOT}/zenwave-backup-${OLD_VER:-old}"
if [ -d "$APP_PATH" ]; then
    if ! mv "$APP_PATH" "$BACKUP"; then
        printf 'Failed to back up existing ZenWave.app from %s.\n' "$APP_PATH"
        if [ -d "$APP_PATH" ]; then
            open "$APP_PATH" >/dev/null 2>&1 || true
        fi
        rm -rf "$TMP_ROOT"
        exit 1
    fi
fi

if ! mv "$STAGED_APP" "$APP_PATH"; then
    if [ -d "$BACKUP" ]; then
        if mv "$BACKUP" "$APP_PATH"; then
            printf 'Failed to move new ZenWave.app into place; restored previous copy and reopening.\n'
            open "$APP_PATH" >/dev/null 2>&1 || true
            rm -rf "$TMP_ROOT"
            exit 1
        else
            printf 'Failed to move new ZenWave.app into place, and restoring backup also failed.\n'
            printf 'Backup preserved at: %s\n' "$BACKUP"
            exit 1
        fi
    fi
    printf 'Failed to move new ZenWave.app into place.\n'
    rm -rf "$TMP_ROOT"
    exit 1
fi

printf 'Installed ZenWave to %s\n' "$APP_PATH"
if [ "$NO_LAUNCH" != "1" ]; then
    open "$APP_PATH" >/dev/null 2>&1 || true
fi
rm -rf "$TMP_ROOT"
SWAP_EOF
        chmod 0755 "$helper"
        KEEP_TMP=1
        nohup /bin/bash "$helper" "$APP_DIR" "$staged_app" "${INSTALLED_VERSION:-old}" "$TMP_DIR" "$OPT_NO_LAUNCH" "$pid_list" >"${TMP_DIR}/swap.log" 2>&1 &
        step_ok "Install" "staged for detached swap"
        step_begin "Set up" 0
        step_ok "Set up" "handoff started"
        printf '\n  %sZenWave will quit, update and reopen.%s\n' "$C_YELLOW" "$C_RESET"
        printf '  %sLog: ~/Library/Logs/zenwave-install.log%s\n\n' "$C_DIM" "$C_RESET"
        exit 0
    fi

    # If target ZenWave is running outside of itself, send SIGTERM to confirmed PIDs and wait up to 120s
    if [ -n "$running_pids" ]; then
        local pid
        for pid in $running_pids; do
            kill -TERM "$pid" >/dev/null 2>&1 || true
        done
        start_spinner "Waiting for ZenWave to quit"
        local waited=0
        while [ "$waited" -lt 120 ]; do
            if [ -z "$(find_macos_app_pids)" ]; then
                break
            fi
            sleep 1
            waited=$((waited + 1))
        done
        if [ -n "$(find_macos_app_pids)" ]; then
            step_fail "Install" "timed out waiting for quit"
            die_box \
                "ZenWave did not quit within 120 seconds; leaving the existing app untouched." \
                "Quit ZenWave manually, then re-run the installer."
        fi
    fi

    mkdir -p "$APP_DIR"
    local backup="${TMP_DIR}/zenwave-backup-${INSTALLED_VERSION:-old}"
    if [ -d "$APP_PATH" ]; then
        if ! mv "$APP_PATH" "$backup"; then
            step_fail "Install" "backup failed"
            die_box \
                "Could not move existing ZenWave.app to temporary backup." \
                "Check permissions on ${APP_DIR} and ${APP_PATH}."
        fi
    fi
    if ! mv "$staged_app" "$APP_PATH"; then
        if [ -d "$backup" ]; then
            if mv "$backup" "$APP_PATH"; then
                step_fail "Install" "swap failed"
                die_box "Could not move ZenWave.app into ${APP_DIR}." "Previous app was restored. Check directory permissions."
            else
                KEEP_TMP=1
                step_fail "Install" "swap and restore failed"
                die_box \
                    "Could not move new ZenWave.app into ${APP_DIR}, and restoring the backup also failed." \
                    "Previous ZenWave.app backup was kept at: ${backup}"
            fi
        fi
        step_fail "Install" "swap failed"
        die_box "Could not move ZenWave.app into ${APP_DIR}." "Check directory permissions."
    fi

    step_ok "Install" "verified signature & installed"
}

setup_macos() {
    step_begin "Set up" 1
    if [ "$OPT_NO_LAUNCH" -eq 0 ] && [ -z "${ZENWAVE_APP_DIR:-}" ]; then
        open "$APP_PATH" >/dev/null 2>&1 || true
        step_ok "Set up" "launched ZenWave"
    else
        step_ok "Set up" "ready (--no-launch)"
    fi
}

# ---------------------------------------------------------------------------
# Install: Linux deb / rpm / tar
# ---------------------------------------------------------------------------

install_linux_deb() {
    step_begin "Install" 1
    local inst_log="${TMP_DIR}/apt-install.log"
    local mangled_target
    mangled_target="$(printf '%s' "$TARGET_VERSION" | sed 's/-/~/g')"
    local apt_args=(-y)
    if [ -n "$INSTALLED_VERSION" ] && { [ "$OPT_FORCE" -eq 1 ] || [ -n "$OPT_VERSION" ] || ver_lt "$mangled_target" "$INSTALLED_VERSION"; }; then
        apt_args+=(--allow-downgrades --reinstall)
    fi
    local rc=0
    if [ -n "$SUDO_CMD" ]; then
        # shellcheck disable=SC2086
        $SUDO_CMD env DEBIAN_FRONTEND=noninteractive apt-get install "${apt_args[@]}" "$DOWNLOAD_PATH" >"$inst_log" 2>&1 || rc=$?
    else
        env DEBIAN_FRONTEND=noninteractive apt-get install "${apt_args[@]}" "$DOWNLOAD_PATH" >"$inst_log" 2>&1 || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        local tail_msg
        tail_msg="$(tail -n 3 "$inst_log" 2>/dev/null | tr '\n' ' ' | tr -s ' ')"
        step_fail "Install" "apt-get exited ${rc}"
        die_box \
            "Failed to install ${ASSET_NAME} via apt-get (exit ${rc})." \
            "Run 'sudo apt-get update' and retry, or re-run with --user." \
            "$tail_msg"
    fi
    local verified_ver
    verified_ver="$(dpkg-query -W -f='${Version}' zenwave 2>/dev/null || true)"
    if [ "$verified_ver" != "$mangled_target" ] && [ "$verified_ver" != "$TARGET_VERSION" ]; then
        step_fail "Install" "installed version mismatch (${verified_ver:-none})"
        die_box \
            "Expected ZenWave ${mangled_target} after apt-get install, but found '${verified_ver:-none}'." \
            "Check apt-get status or re-run with --force."
    fi
    step_ok "Install" "installed via apt-get"
}

install_linux_rpm() {
    step_begin "Install" 1
    local inst_log="${TMP_DIR}/rpm-install.log"
    local mangled_target
    mangled_target="$(printf '%s' "$TARGET_VERSION" | sed 's/-/~/g')"
    local rpm_action="install"
    if [ -n "$INSTALLED_VERSION" ]; then
        if [ "$INSTALLED_VERSION" = "$mangled_target" ] || [ "$INSTALLED_VERSION" = "$TARGET_VERSION" ]; then
            rpm_action="reinstall"
        elif ver_lt "$mangled_target" "$INSTALLED_VERSION"; then
            rpm_action="downgrade"
        else
            rpm_action="upgrade"
        fi
    fi
    local rc=0
    if [ -n "$SUDO_CMD" ]; then
        # shellcheck disable=SC2086
        $SUDO_CMD "$RPM_TOOL" "$rpm_action" -y "$DOWNLOAD_PATH" >"$inst_log" 2>&1 || rc=$?
    else
        "$RPM_TOOL" "$rpm_action" -y "$DOWNLOAD_PATH" >"$inst_log" 2>&1 || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        local tail_msg
        tail_msg="$(tail -n 3 "$inst_log" 2>/dev/null | tr '\n' ' ' | tr -s ' ')"
        step_fail "Install" "${RPM_TOOL} exited ${rc}"
        die_box \
            "Failed to install ${ASSET_NAME} via ${RPM_TOOL} (exit ${rc})." \
            "Check repository connectivity or re-run with --user." \
            "$tail_msg"
    fi
    local verified_ver
    verified_ver="$(rpm -q --qf '%{VERSION}' zenwave 2>/dev/null || true)"
    if [ "$verified_ver" != "$mangled_target" ] && [ "$verified_ver" != "$TARGET_VERSION" ]; then
        step_fail "Install" "installed version mismatch (${verified_ver:-none})"
        die_box \
            "Expected ZenWave ${mangled_target} after ${RPM_TOOL} ${rpm_action}, but found '${verified_ver:-none}'." \
            "Check ${RPM_TOOL} status or re-run with --force."
    fi
    step_ok "Install" "installed via ${RPM_TOOL}"
}

install_linux_tar() {
    step_begin "Install" 1
    local ver_dir="${USER_DIR}/versions/${TARGET_VERSION}"
    mkdir -p "${USER_DIR}/versions"
    rm -rf "$ver_dir"
    mkdir -p "$ver_dir"
    if ! tar -xzf "$DOWNLOAD_PATH" --strip-components=1 -C "$ver_dir" 2>"$TMP_DIR/tar.err"; then
        rm -rf "$ver_dir"
        step_fail "Install" "tar extraction failed"
        die_box "Failed to extract ${ASSET_NAME} into ${ver_dir}." "Check available disk space and permissions."
    fi

    # Atomic symlink switch
    local tmp_link="${USER_DIR}/.current.tmp.$$"
    rm -f "$tmp_link"
    ln -s "versions/${TARGET_VERSION}" "$tmp_link"
    mv -Tf "$tmp_link" "${USER_DIR}/current"

    # Keep the 2 newest versions (always preserve TARGET_VERSION)
    local kept=0
    local entry
    for entry in $(ls -1dt "${USER_DIR}/versions/"* 2>/dev/null || true); do
        [ -d "$entry" ] || continue
        local b
        b="$(basename "$entry")"
        if [ "$b" = "$TARGET_VERSION" ]; then
            kept=$((kept + 1))
            continue
        fi
        kept=$((kept + 1))
        if [ "$kept" -gt 2 ]; then
            rm -rf "$entry"
        fi
    done

    step_ok "Install" "extracted to ${ver_dir}"
}

setup_linux() {
    step_begin "Set up" 1
    if [ "$METHOD" = "deb" ] || [ "$METHOD" = "rpm" ]; then
        if pgrep -x zenwave >/dev/null 2>&1 || pgrep -f '/opt/ZenWave/zenwave' >/dev/null 2>&1; then
            LINUX_RUNNING_WARNING=1
        fi
        step_ok "Set up" "/usr/bin/zenwave ready"
        return 0
    fi

    # tar user setup: launcher, desktop entry, icon
    local bin_dir="${HOME}/.local/bin"
    local launcher="${bin_dir}/zenwave"
    mkdir -p "$bin_dir"
    cat >"$launcher" <<LAUNCHER_EOF
#!/bin/sh
set -eu
APP_DIR="\${ZENWAVE_USER_DIR:-${USER_DIR}}"
if unshare --user --map-root-user --mount true >/dev/null 2>&1; then
    exec "\$APP_DIR/current/zenwave" "\$@"
else
    exec "\$APP_DIR/current/zenwave" --no-sandbox "\$@"
fi
LAUNCHER_EOF
    chmod 0755 "$launcher"

    if ! unshare --user --map-root-user --mount true >/dev/null 2>&1; then
        TAR_SANDBOX_WARNING="Your system blocks the Chromium sandbox for apps installed without root. ZenWave will run without it. Use the .deb/.rpm for full sandboxing."
    fi

    local apps_dir="${HOME}/.local/share/applications"
    local icon_dir="${HOME}/.local/share/icons/hicolor/512x512/apps"
    mkdir -p "$apps_dir" "$icon_dir"

    if [ -f "${USER_DIR}/current/resources/icons/zenwave.png" ]; then
        cp "${USER_DIR}/current/resources/icons/zenwave.png" "${icon_dir}/zenwave.png"
    fi

    cat >"${apps_dir}/zenwave.desktop" <<DESKTOP_EOF
[Desktop Entry]
Name=ZenWave
Comment=ZenWave: a modified build of Wave Terminal
Exec=${launcher} %U
Icon=zenwave
Terminal=false
Type=Application
Categories=Development;Utility;TerminalEmulator;
Keywords=developer;terminal;emulator;
DESKTOP_EOF

    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database "$apps_dir" >/dev/null 2>&1 || true
    fi

    step_ok "Set up" "launcher, desktop entry & icon created"
}

# ---------------------------------------------------------------------------
# Summary box
# ---------------------------------------------------------------------------

print_summary() {
    local heading="Installed"
    local headline="ZenWave ${TARGET_VERSION} installed"
    if [ -n "$INSTALLED_VERSION" ]; then
        if is_same_version_installed; then
            heading="Reinstalled"
            headline="ZenWave ${TARGET_VERSION} reinstalled"
        elif ver_lt "$TARGET_VERSION" "$INSTALLED_VERSION"; then
            heading="Downgraded"
            headline="ZenWave ${TARGET_VERSION} downgraded from ${INSTALLED_VERSION}"
        else
            heading="Updated"
            headline="ZenWave ${TARGET_VERSION} updated from ${INSTALLED_VERSION}"
        fi
    fi

    local start_cmd="zenwave"
    local uninstall_cmd=""
    case "$METHOD" in
    macos)
        start_cmd="open ${APP_PATH}"
        uninstall_cmd="drag ZenWave from Applications to the Trash"
        ;;
    deb)
        uninstall_cmd="sudo apt remove zenwave"
        ;;
    rpm)
        uninstall_cmd="sudo ${RPM_TOOL:-dnf} remove zenwave"
        ;;
    tar)
        start_cmd="${HOME}/.local/bin/zenwave"
        local display_user_dir="$USER_DIR"
        case "$display_user_dir" in
        "${HOME}/"*)
            # shellcheck disable=SC2088
            display_user_dir="~/${display_user_dir#"${HOME}/"}"
            ;;
        esac
        uninstall_cmd="rm -rf ${display_user_dir} ~/.local/bin/zenwave ~/.local/share/applications/zenwave.desktop"
        ;;
    esac

    if [ "$AFTER_BLANK_LINE" -eq 0 ]; then
        printf '\n'
    fi
    box_top "$heading" "$C_GREEN"
    box_line "$C_GREEN" "${C_BOLD}${C_GREEN}" "$headline"
    if [ "$LINUX_RUNNING_WARNING" -eq 1 ]; then
        box_line "$C_GREEN" "$C_YELLOW" "Restart ZenWave to use ${TARGET_VERSION}"
    fi
    if [ -n "$TAR_SANDBOX_WARNING" ]; then
        box_blank "$C_GREEN"
        box_wrap "$C_GREEN" "$C_YELLOW" "$TAR_SANDBOX_WARNING"
    fi
    box_blank "$C_GREEN"
    box_kv "$C_GREEN" "Start" "$start_cmd"
    box_kv "$C_GREEN" "Update" "curl -fsSL ${INSTALLER_URL} | bash"
    box_kv "$C_GREEN" "Uninstall" "$uninstall_cmd"
    if [ "$METHOD" = "tar" ]; then
        case ":${PATH}:" in
        *":${HOME}/.local/bin:"*) ;;
        *)
            # shellcheck disable=SC2016
            box_kv "$C_GREEN" "Add to PATH" 'export PATH="$HOME/.local/bin:$PATH"' "$C_YELLOW"
            ;;
        esac
    fi
    box_line "$C_GREEN" "$C_DIM" "Settings and data stay in place."
    box_bottom "$C_GREEN"
}

print_up_to_date() {
    if [ "$AFTER_BLANK_LINE" -eq 0 ]; then
        printf '\n'
    fi
    box_top "Up to date" "$C_GREEN"
    box_line "$C_GREEN" "${C_BOLD}${C_GREEN}" "ZenWave ${TARGET_VERSION} is already installed and up to date"
    box_blank "$C_GREEN"
    box_kv "$C_GREEN" "Location" "$INSTALL_LOCATION"
    box_kv "$C_GREEN" "Reinstall" "re-run with --force" "$C_DIM"
    box_bottom "$C_GREEN"
    printf '\n'
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------

main() {
    parse_args "$@"
    init_ui

    trap cleanup EXIT
    trap on_int INT
    trap on_term TERM

    init_feed_urls
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zenwave-install.XXXXXX")"

    # Step 1: Detect system
    detect_system
    print_banner

    CUR_STEP=$((CUR_STEP + 1))
    step_ok "Detect system" "${OS_PRETTY} ${G_DOT} ${ARCH} ${G_DOT} ${METHOD}"

    # Step 2: Find latest version
    step_begin "Find latest version" 1
    resolve_version
    if [ "$IS_LATEST" -eq 1 ]; then
        step_ok "Find latest version" "${TARGET_VERSION} (latest)"
    else
        step_ok "Find latest version" "${TARGET_VERSION} (pinned)"
    fi

    print_system_card

    if is_already_up_to_date; then
        print_up_to_date
        exit 0
    fi

    # Optional Step: Request administrator access (non-root deb/rpm)
    request_sudo

    # Download with live progress bar
    download_asset

    # Verify SHA-256
    verify_checksum

    # Install
    case "$METHOD" in
    macos) install_macos ;;
    deb)   install_linux_deb ;;
    rpm)   install_linux_rpm ;;
    tar)   install_linux_tar ;;
    esac

    # Set up
    if [ "$METHOD" = "macos" ]; then
        setup_macos
    else
        setup_linux
    fi

    print_summary
}

main "$@"
