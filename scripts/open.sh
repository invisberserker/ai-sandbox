#!/usr/bin/env bash
# =============================================================================
# open.sh — one-click Web UI launcher for -dsh and -ch sandboxes
# =============================================================================
# Usage:
#   box open [NAME|-dsh|-ch] [--print] [--vm VM] [VM]
#
# - For -dsh: extracts the live /?token=... link from container logs, copies
#   http://<proj>-dsh.localhost:<port>/?token=... to the macOS clipboard
#   (pbcopy) for first-time auth, and opens http://<proj>-dsh.localhost:<port>.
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
      --print       print URL (and credential status) without copying or opening browser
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
        -oc|-dsh|-ch|-pi|-clean)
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
    *-oc|*-pi|*-clean)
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

copy_clipboard() { # <value> <label>
    local val="$1" label="$2"
    if ! command -v pbcopy >/dev/null 2>&1; then
        echo "note: pbcopy not found — could not copy ${label} to clipboard" >&2
        return 1
    fi
    if ! printf '%s' "$val" | pbcopy; then
        echo "note: pbcopy failed — could not copy ${label} to clipboard" >&2
        return 1
    fi
    return 0
}

max_wait="${BOX_OPEN_WAIT_SECS:-20}"
case "$max_wait" in
    ''|*[!0-9]*)
        echo "invalid BOX_OPEN_WAIT_SECS '$max_wait' (expected non-negative integer)" >&2
        exit 1
        ;;
esac

wait_http=0
if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
    wait_http=1
fi

case "$target" in
    *-dsh) flavor="dsh" ;;
    *-ch)  flavor="ch" ;;
esac

cname="${target}-agent-1"
IFS= read -r -d '' vm_script <<'VM_EOF' || true
set -euo pipefail
cname="$1"
flavor="$2"
webui_port="$3"
target="$4"
wait_http="$5"
max_wait="$6"
esc="$(printf '\033')"

extract_cred() {
    case "$flavor" in
        ch)
            LC_ALL=C docker logs "$cname" 2>&1 \
              | LC_ALL=C grep -aF -- '[chamber] UI password: ' \
              | tail -1 \
              | LC_ALL=C sed -E "s/${esc}\\[[0-9;?]*[a-zA-Z]//g" \
              | tr -d '\r' \
              | LC_ALL=C sed -n 's/.*\[chamber\] UI password: //p' \
              | LC_ALL=C sed 's/[[:space:]]*$//' || true
            ;;
        dsh)
            local lines tp
            lines="$(LC_ALL=C docker logs "$cname" 2>&1 \
              | LC_ALL=C grep -aF -- 'token=' \
              | LC_ALL=C sed -E "s/${esc}\\[[0-9;?]*[a-zA-Z]//g" \
              | tr -d '\r' || true)"
            tp="$(printf '%s\n' "$lines" \
              | LC_ALL=C sed -nE 's#.*dsh web:[[:space:]]+https?://[^/[:space:]"'\''<>)?]+((/[^[:space:]"'\''<>)?]*)?\?([^[:space:]"'\''<>)]*&)?token=[^[:space:]"'\''<>)]+).*#\1#p' \
              | tail -1 || true)"
            if [ -z "$tp" ]; then
                tp="$(printf '%s\n' "$lines" \
                  | LC_ALL=C sed -nE 's#.*https?://[^/[:space:]"'\''<>)?]+((/[^[:space:]"'\''<>)?]*)?\?([^[:space:]"'\''<>)]*&)?token=[^[:space:]"'\''<>)]+).*#\1#p' \
                  | tail -1 || true)"
            fi
            case "$tp" in
                \?*) tp="/$tp" ;;
            esac
            printf '%s\n' "$tp"
            ;;
    esac
}

cred=""
max_iters=$(( max_wait * 2 ))
attempt=0
while :; do
    cred="$(extract_cred)"
    if [ -n "$cred" ]; then
        break
    fi
    if [ "$attempt" -ge "$max_iters" ]; then
        break
    fi
    running_state="$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || true)"
    if [ "$running_state" != "true" ]; then
        break
    fi
    if [ "$attempt" -eq 0 ]; then
        printf 'waiting for %s to finish starting...\n' "$target" >&2
    fi
    attempt=$(( attempt + 1 ))
    sleep 0.5
done

if [ "$wait_http" = 1 ] && [ -n "$cred" ]; then
    http_attempt=0
    while [ "$http_attempt" -lt 20 ]; do
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 -H "Host: ${target}.localhost:${webui_port}" "http://127.0.0.1:${webui_port}/" 2>/dev/null || true)"
        case "$code" in
            ""|000|502)
                sleep 0.5
                http_attempt=$(( http_attempt + 1 ))
                ;;
            *)
                break
                ;;
        esac
    done
fi

printf '%s\n' "$cred"
VM_EOF
cred="$(printf '%s\n' "$vm_script" | limactl shell "$vm" -- bash -s -- "$cname" "$flavor" "$webui_port" "$target" "$wait_http" "$max_wait" || true)"

base_url="http://${target}.localhost:${webui_port}"

case "$target" in
    *-dsh)
        if [ -n "$cred" ]; then
            token_url="${base_url}${cred}"
            if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
                if copy_clipboard "$token_url" "DSH token URL"; then
                    echo "DSH token URL copied to clipboard (paste in a tab for first auth)"
                fi
            elif [ "$print_only" = 1 ]; then
                echo "DSH token URL found in container logs (run without --print to copy & open, or: box logs $target)"
            fi
        else
            echo "note: no ?token=... link found in container logs (check: box logs $target)" >&2
        fi
        printf 'DSH Web UI: %s\n' "$base_url"
        if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
            open "$base_url"
        fi
        ;;
    *-ch)
        if [ -n "$cred" ]; then
            if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
                if copy_clipboard "$cred" "UI password"; then
                    echo "UI password copied to clipboard"
                fi
            elif [ "$print_only" = 1 ]; then
                echo "UI password found in container logs (run without --print to copy & open, or: box logs $target)"
            fi
        else
            echo "note: UI password not found in container logs (check: box logs $target)" >&2
        fi
        printf 'OpenChamber Web UI: %s\n' "$base_url"
        if [ "$print_only" = 0 ] && [ "${BOX_NO_OPEN:-0}" != "1" ]; then
            open "$base_url"
        fi
        ;;
esac
