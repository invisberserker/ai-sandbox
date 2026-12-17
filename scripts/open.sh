#!/usr/bin/env bash
# =============================================================================
# open.sh — one-click Web UI launcher for -dsh and -ch sandboxes
# =============================================================================
# Usage:
#   box open [NAME|-dsh|-ch] [--print] [--vm VM] [VM]
#
# - For -dsh: extracts the live /deepseek?token=... link from container logs
#   and opens http://<proj>-dsh.localhost:<port>/deepseek?token=... in macOS.
# - For -ch : extracts the boot UI password from [chamber] UI password: ...,
#   copies it to the macOS clipboard (pbcopy), and opens
#   http://<proj>-ch.localhost:<port>.
# - With bare <proj> (or inferred CWD): auto-selects if only one of -dsh/-ch
#   is running; fails cleanly if both or neither are running.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
    cat <<'EOF'
usage:
  box open [NAME|-dsh|-ch] [--print] [--vm <name>] [VM]

options:
      --print       print URL (and password note for -ch) without opening browser
      --vm <name>   target VM name (default from $VM_NAME / .just.env / ai-box)
  -h, --help        show this help
EOF
}

default_vm="${1:?usage: open.sh <default_vm> <webui_port> <repo_dir> [args...]}"
webui_port="${2:?usage: open.sh <default_vm> <webui_port> <repo_dir> [args...]}"
repo_dir="${3:?usage: open.sh <default_vm> <webui_port> <repo_dir> [args...]}"
shift 3

vm="$default_vm"
print_only=0
declare -a positional=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --print)
            print_only=1
            shift
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            shift 2
            ;;
        --vm=*)
            vm="${1#--vm=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -dsh|-ch|-pi|-clean)
            positional+=("$1")
            shift
            ;;
        -*)
            echo "unknown flag '$1' (try: box open --help)" >&2
            exit 1
            ;;
        *)
            positional+=("$1")
            shift
            ;;
    esac
done

if [ "${#positional[@]}" -gt 2 ]; then
    echo "unexpected arguments: ${positional[*]}" >&2
    usage >&2
    exit 1
fi

raw_name="${positional[0]:-}"
if [ "${#positional[@]}" -eq 2 ]; then
    vm="${positional[1]}"
fi

[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

resolved="$(bash "$SCRIPT_DIR/resolve-project.sh" --allow-flavor --repo-dir "$repo_dir" "$raw_name")"

case "$resolved" in
    *-pi|*-clean)
        echo "'$resolved' has no Web UI — use: box attach $resolved" >&2
        exit 1
        ;;
esac

running_raw="$(limactl shell "$vm" -- docker ps --filter status=running --format '{{.Names}}' 2>/dev/null || true)"
is_running() {
    printf '%s\n' "$running_raw" | grep -qxF -- "$1" 2>/dev/null
}

target=""
case "$resolved" in
    *-dsh|*-ch)
        target="$resolved"
        if ! is_running "${target}-agent-1"; then
            echo "no running Web UI sandbox '$target' (try: box up $target)" >&2
            exit 1
        fi
        ;;
    *)
        has_dsh=0
        has_ch=0
        is_running "${resolved}-dsh-agent-1" && has_dsh=1
        is_running "${resolved}-ch-agent-1" && has_ch=1
        if [ "$has_dsh" = 1 ] && [ "$has_ch" = 1 ]; then
            echo "both '$resolved-dsh' and '$resolved-ch' are running — pick one:" >&2
            echo "  box open ${resolved}-dsh" >&2
            echo "  box open ${resolved}-ch" >&2
            exit 1
        elif [ "$has_dsh" = 1 ]; then
            target="${resolved}-dsh"
        elif [ "$has_ch" = 1 ]; then
            target="${resolved}-ch"
        else
            echo "no running -dsh or -ch sandbox for '$resolved' (try: box up ${resolved}-dsh or box up ${resolved}-ch)" >&2
            exit 1
        fi
        ;;
esac

logs_raw="$(limactl shell "$vm" -- docker logs --tail 200 "${target}-agent-1" 2>&1 || true)"
logs_clean="$(printf '%s\n' "$logs_raw" | sed $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g' | tr -d '\r')"

base_url="http://${target}.localhost:${webui_port}"

case "$target" in
    *-dsh)
        token_path="$(printf '%s\n' "$logs_clean" | grep -oE '/deepseek\?token=[^[:space:]"'\''<>]+' | tail -1 || true)"
        if [ -n "$token_path" ]; then
            url="${base_url}${token_path}"
        else
            url="${base_url}"
            echo "note: no /deepseek?token=... link found in recent logs — opening base URL" >&2
        fi
        printf 'DSH Web UI: %s\n' "$url"
        if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
            open "$url"
        fi
        ;;
    *-ch)
        pw="$(printf '%s\n' "$logs_clean" | sed -n 's/.*\[chamber\] UI password: //p' | tail -1 | sed 's/[[:space:]]*$//' || true)"
        if [ -n "$pw" ]; then
            if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ] && command -v pbcopy >/dev/null 2>&1; then
                printf '%s' "$pw" | pbcopy
                echo "UI password copied to clipboard"
            elif [ "$print_only" = 1 ]; then
                echo "UI password found in container logs (run without --print to copy & open, or: box logs $target)"
            fi
        else
            echo "note: UI password not found in recent logs (check: box logs $target)" >&2
        fi
        printf 'OpenChamber Web UI: %s\n' "$base_url"
        if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
            open "$base_url"
        fi
        ;;
esac
