#!/usr/bin/env bash
# =============================================================================
# resolve-target.sh — resolve flavored target (<base>-<flavor>) for box verbs
# =============================================================================
# Usage:
#   resolve-target.sh --mode <start|live|live-any|live-unexpose|clean|explicit-purge> \
#     --vm <vm> --repo-dir <dir> [--verb <verb>] [--default-flavor <flavor>] [raw_name]
#
# - Explicit flavor (<proj>-<f> or -<f> in CWD): returns immediately (no VM call).
# - Bare <proj> or inferred CWD:
#     start          : uses per-project DEFAULT_FLAVOR (.sandbox.env) -> --default-flavor -> oc
#     live           : auto-selects sole running <proj>-<f>-agent-1 (attach, logs)
#     live-any       : auto-selects sole running <proj>-<f> compose project (expose)
#     live-unexpose  : auto-selects sole running sandbox or active relay (unexpose)
#     clean          : auto-selects sole existing+running flavor; refuses if >1 flavor exists or stopped
#     explicit-purge : refuses bare target and lists existing flavor volumes
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"

usage() {
    cat <<'EOF'
usage:
  resolve-target.sh --mode <mode> --vm <vm> --repo-dir <dir> [--verb <verb>] [--default-flavor <flavor>] [raw_name]
EOF
}

mode=""
vm=""
repo_dir=""
verb=""
default_flavor="oc"
raw_name=""
have_name=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)
            [ "$#" -ge 2 ] || { echo "missing value after --mode" >&2; exit 1; }
            mode="$2"
            shift 2
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            shift 2
            ;;
        --repo-dir)
            [ "$#" -ge 2 ] || { echo "missing value after --repo-dir" >&2; exit 1; }
            repo_dir="$2"
            shift 2
            ;;
        --verb)
            [ "$#" -ge 2 ] || { echo "missing value after --verb" >&2; exit 1; }
            verb="$2"
            shift 2
            ;;
        --default-flavor)
            [ "$#" -ge 2 ] || { echo "missing value after --default-flavor" >&2; exit 1; }
            default_flavor="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                raw_name="$1"
                have_name=1
                shift
            fi
            if [ "$#" -gt 0 ]; then
                echo "unexpected extra argument '$1'" >&2
                exit 1
            fi
            ;;
        *)
            if [ "$have_name" = 1 ]; then
                echo "unexpected extra argument '$1'" >&2
                exit 1
            fi
            raw_name="$1"
            have_name=1
            shift
            ;;
    esac
done

case "$mode" in
    start|live|live-any|live-unexpose|clean|explicit-purge) ;;
    *)
        echo "invalid --mode '$mode'" >&2
        exit 1
        ;;
esac

[ -n "$vm" ] || { echo "missing --vm" >&2; exit 1; }
[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
[ -n "$repo_dir" ] || { echo "missing --repo-dir" >&2; exit 1; }
[ -n "$verb" ] || verb="$mode"

resolved="$(bash "$SCRIPT_DIR/resolve-project.sh" --allow-flavor --repo-dir "$repo_dir" "$raw_name")"

case "$resolved" in
    *-oc|*-dsh|*-ch|*-pi|*-clean)
        printf '%s\n' "$resolved"
        exit 0
        ;;
esac

base="$resolved"

normalize_flavor() {
    local v="${1#-}"
    case "$v" in
        oc|opencode)     printf 'oc\n' ;;
        dsh|deepseek)    printf 'dsh\n' ;;
        ch|chamber)      printf 'ch\n' ;;
        pi)              printf 'pi\n' ;;
        clean|whiteboard) printf 'clean\n' ;;
        *)               return 1 ;;
    esac
}

env_value() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

resolve_default_flavor() {
    local b="$1" cfg_file proj_def norm
    cfg_file="${CFG_ROOT}/${b}/.sandbox.env"
    proj_def="$(env_value "$cfg_file" DEFAULT_FLAVOR)"
    if [ -n "$proj_def" ]; then
        if norm="$(normalize_flavor "$proj_def")"; then
            printf '%s\n' "$norm"
            return 0
        fi
        echo "invalid DEFAULT_FLAVOR '$proj_def' in $cfg_file (allowed: oc, dsh, ch, pi, clean)" >&2
        return 1
    fi
    if norm="$(normalize_flavor "${default_flavor:-oc}")"; then
        printf '%s\n' "$norm"
        return 0
    fi
    echo "invalid DEFAULT_FLAVOR '${default_flavor}' (allowed: oc, dsh, ch, pi, clean)" >&2
    return 1
}

if [ "$mode" = "start" ]; then
    flav="$(resolve_default_flavor "$base")"
    printf '%s-%s\n' "$base" "$flav"
    exit 0
fi

declare -a matches=()
declare -a flavors=()

case "$mode" in
    live)
        running="$(limactl shell "$vm" -- docker ps --filter status=running --format '{{.Names}}' 2>/dev/null || true)"
        for f in oc dsh ch pi clean; do
            if grep -qxF -- "${base}-${f}-agent-1" <<< "$running" 2>/dev/null; then
                matches+=("${base}-${f}")
                flavors+=("$f")
            fi
        done
        ;;
    live-any)
        rows="$(limactl shell "$vm" -- docker ps --filter status=running --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null || true)"
        for f in oc dsh ch pi clean; do
            if grep -qxF -- "${base}-${f}" <<< "$rows" 2>/dev/null; then
                matches+=("${base}-${f}")
                flavors+=("$f")
            fi
        done
        ;;
    live-unexpose)
        rows="$(limactl shell "$vm" -- docker ps -a --format '{{.State}}|{{.Label "com.docker.compose.project"}}|{{.Label "ai-sandbox.relay"}}' 2>/dev/null || true)"
        for f in oc dsh ch pi clean; do
            if printf '%s\n' "$rows" | awk -F'|' -v t="${base}-${f}" '($1=="running" && $2==t) || $3==t { found=1; exit } END { exit !found }'; then
                matches+=("${base}-${f}")
                flavors+=("$f")
            fi
        done
        ;;
    clean)
        vm_out="$(limactl shell "$vm" -- bash -lc '
          echo "==ps=="
          docker ps -a --format "{{.State}}|{{.Label \"com.docker.compose.project\"}}|{{.Label \"ai-sandbox.relay\"}}"
          echo "==vol=="
          docker volume ls -q
        ' 2>/dev/null || true)"
        ps_rows="$(printf '%s\n' "$vm_out" | sed -n '/^==ps==$/,/^==vol==$/p' | sed '1d;$d')"
        vols="$(printf '%s\n' "$vm_out" | sed -n '/^==vol==$/,$p' | sed '1d')"

        declare -a existing_matches=()
        declare -a existing_flavors=()
        declare -a existing_states=()
        declare -a running_matches=()

        for f in oc dsh ch pi clean; do
            is_running=0
            is_existing=0
            if printf '%s\n' "$ps_rows" | awk -F'|' -v t="${base}-${f}" '$1=="running" && $2==t { found=1; exit } END { exit !found }'; then
                is_running=1
                is_existing=1
            fi
            if [ "$is_existing" = 0 ]; then
                if printf '%s\n' "$ps_rows" | awk -F'|' -v t="${base}-${f}" '$2==t || $3==t { found=1; exit } END { exit !found }'; then
                    is_existing=1
                elif grep -qxF -- "${base}-${f}_inner-docker-data" <<< "$vols" 2>/dev/null; then
                    is_existing=1
                fi
            fi
            if [ "$is_existing" = 1 ]; then
                existing_matches+=("${base}-${f}")
                existing_flavors+=("$f")
                if [ "$is_running" = 1 ]; then
                    existing_states+=("running")
                    running_matches+=("${base}-${f}")
                else
                    existing_states+=("stopped")
                fi
            fi
        done

        if [ "${#existing_matches[@]}" -gt 1 ]; then
            echo "multiple flavors exist for '$base' — specify one explicitly:" >&2
            i=0
            while [ "$i" -lt "${#existing_matches[@]}" ]; do
                echo "  box clean ${existing_matches[$i]}   (or: box clean -${existing_flavors[$i]})  [${existing_states[$i]}]" >&2
                i=$(( i + 1 ))
            done
            exit 1
        elif [ "${#running_matches[@]}" -eq 1 ]; then
            printf 'using running sandbox %s\n' "${running_matches[0]}" >&2
            printf '%s\n' "${running_matches[0]}"
            exit 0
        elif [ "${#existing_matches[@]}" -eq 1 ]; then
            echo "no running sandbox for '$base' — to clean stopped/relay state, be explicit: box clean ${existing_matches[0]} (or: box clean -${existing_flavors[0]})" >&2
            exit 1
        else
            echo "no running sandbox for '$base' (specify a flavor: box clean ${base}-oc | -dsh | -ch | -pi | -clean)" >&2
            exit 1
        fi
        ;;
    explicit-purge)
        vols="$(limactl shell "$vm" -- docker volume ls -q 2>/dev/null || true)"
        for f in oc dsh ch pi clean; do
            if grep -qxF -- "${base}-${f}_inner-docker-data" <<< "$vols" 2>/dev/null; then
                matches+=("${base}-${f}")
                flavors+=("$f")
            fi
        done
        if [ "${#matches[@]}" -gt 0 ]; then
            echo "'box purge' requires an explicit flavor — volumes exist for '$base':" >&2
            i=0
            while [ "$i" -lt "${#matches[@]}" ]; do
                echo "  box purge ${matches[$i]}   (or: box purge -${flavors[$i]})" >&2
                i=$(( i + 1 ))
            done
        else
            echo "'box purge' requires an explicit flavor (no flavor volumes found for '$base'):" >&2
            echo "  box purge ${base}-oc | -dsh | -ch | -pi | -clean" >&2
        fi
        exit 1
        ;;
esac

if [ "${#matches[@]}" -eq 1 ]; then
    printf 'using running sandbox %s\n' "${matches[0]}" >&2
    printf '%s\n' "${matches[0]}"
    exit 0
elif [ "${#matches[@]}" -gt 1 ]; then
    echo "multiple sandboxes running for '$base' — pick one:" >&2
    i=0
    while [ "$i" -lt "${#matches[@]}" ]; do
        echo "  box $verb ${matches[$i]}   (or: box $verb -${flavors[$i]})" >&2
        i=$(( i + 1 ))
    done
    exit 1
else
    case "$mode" in
        live)
            def="$(resolve_default_flavor "$base")"
            echo "no running sandbox for '$base' (try: box up ${base}-${def})" >&2
            ;;
        live-any)
            def="$(resolve_default_flavor "$base")"
            echo "no running sandbox for '$base' (try: box up ${base}-${def} or box shell ${base}-${def})" >&2
            ;;
        live-unexpose)
            echo "no running sandbox or relays for '$base'" >&2
            ;;
    esac
    exit 1
fi
