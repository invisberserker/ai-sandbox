#!/usr/bin/env bash
# =============================================================================
# snapshot.sh — APFS copy-on-write snapshots (auto pre-boot + manual checkpoints)
# =============================================================================
# Usage:
#   snapshot.sh --auto <base>          internal: auto snapshot + prune to KEEP
#   box snapshot [proj] [label]        manual APFS CoW checkpoint (mid-session OK)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"

PROJECTS_ROOT="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"
SNAP_ROOT="${AI_SNAPSHOTS_DIR:-$HOME/.ai-snapshots}"

usage() {
    cat <<'EOF'
usage:
  box snapshot [proj] [label]   create an APFS CoW snapshot of ~/ai-projects/<proj>

notes:
  - Works mid-session while containers are running.
  - [proj] defaults to the project matching your current directory.
  - [label] defaults to 'manual' (allowed: lowercase letters, digits, -, _).
EOF
}

env_value() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

strip_flavor() {
    case "$1" in
        *-oc)    printf '%s\n' "${1%-oc}" ;;
        *-dsh)   printf '%s\n' "${1%-dsh}" ;;
        *-ch)    printf '%s\n' "${1%-ch}" ;;
        *-pi)    printf '%s\n' "${1%-pi}" ;;
        *-clean) printf '%s\n' "${1%-clean}" ;;
        *)       printf '%s\n' "$1" ;;
    esac
}

if [ "${1:-}" = "--auto" ]; then
    base="${2:?usage: snapshot.sh --auto <base>}"
    [[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }
    d="$PROJECTS_ROOT/$base"
    cfg="$CFG_ROOT/$base/.sandbox.env"
    [ -d "$d" ] || exit 0
    snap_on="$(env_value "$cfg" SANDBOX_SNAPSHOT)"
    [ "${snap_on:-1}" = "0" ] && exit 0
    keep="$(env_value "$cfg" SANDBOX_SNAPSHOT_KEEP)"
    case "${keep:-3}" in
        ''|*[!0-9]*|0) keep=3 ;;
        *) keep="${keep:-3}" ;;
    esac
    snap_dir="$SNAP_ROOT/$base"
    mkdir -p "$snap_dir"
    ts="$(date +%Y%m%d-%H%M%S)"
    if [ -e "$snap_dir/$ts" ]; then
        sleep 1
        ts="$(date +%Y%m%d-%H%M%S)"
    fi
    if cp -cR "$d" "$snap_dir/$ts" 2>/dev/null; then
        echo "snapshot: ~/.ai-snapshots/$base/$ts"
        # Prune ONLY auto snapshots (YYYYMMDD-HHMMSS), preserving manual labeled ones.
        (ls -1 "$snap_dir" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}$' | sort -r | tail -n +"$((keep + 1))" || true) \
          | while IFS= read -r old; do
              [ -n "$old" ] && rm -rf "$snap_dir/$old"
            done
    else
        rm -rf "$snap_dir/$ts" 2>/dev/null || true
        echo "WARN: APFS CoW snapshot failed for '$base' (continuing without snapshot)" >&2
    fi
    exit 0
fi

declare -a positional=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1' (try: box snapshot --help)" >&2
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

proj=""
label="manual"

if [ "${#positional[@]}" -eq 0 ]; then
    proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
elif [ "${#positional[@]}" -eq 1 ]; then
    cand="${positional[0]}"
    cand_base="$(strip_flavor "$cand")"
    if [[ "$cand" =~ ^[a-z0-9][a-z0-9_-]*$ ]] && [ -d "$PROJECTS_ROOT/$cand_base" ]; then
        proj="$cand"
    else
        proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
        label="$cand"
    fi
else
    proj="${positional[0]}"
    label="${positional[1]}"
fi

[[ "$proj" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$proj'" >&2; exit 1; }
base="$(strip_flavor "$proj")"
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }
[[ "$label" =~ ^[a-z0-9][a-z0-9_-]{0,39}$ ]] || {
    echo "invalid snapshot label '$label' (use 1-40 lowercase letters, digits, - or _)" >&2
    exit 1
}

d="$PROJECTS_ROOT/$base"
[ -d "$d" ] || { echo "no project dir ~/ai-projects/$base (try: box new $base)" >&2; exit 1; }

snap_dir="$SNAP_ROOT/$base"
mkdir -p "$snap_dir"
ts="$(date +%Y%m%d-%H%M%S)"
snap="${ts}-${label}"
if [ -e "$snap_dir/$snap" ]; then
    sleep 1
    ts="$(date +%Y%m%d-%H%M%S)"
    snap="${ts}-${label}"
fi

if cp -cR "$d" "$snap_dir/$snap"; then
    echo "snapshot: ~/.ai-snapshots/$base/$snap"
    echo "diff:     box rollback $base --diff $snap"
else
    rm -rf "$snap_dir/$snap" 2>/dev/null || true
    echo "snapshot failed for '$base'" >&2
    exit 1
fi
