#!/usr/bin/env bash
# =============================================================================
# unshare.sh — remove ephemerally shared host files from project sandboxes
# =============================================================================
# Usage:
#   box unshare [proj] <item>       remove one shared file or directory
#   box unshare [proj]              remove all shared items for [proj] (or CWD)
#   box unshare [proj] --clip       remove clipboard image drops (clip-*) for [proj]
#   box unshare --all               remove all shared items across every project
#   box unshare --clip --all        remove clipboard drops (clip-*) across every project
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"

usage() {
    cat <<'EOF'
usage:
  box unshare [proj] <item>       remove one shared item from /mnt/shared-ro
  box unshare [proj]              remove all shared items for [proj] (or CWD)
  box unshare [proj] --clip       remove clipboard image drops (clip-*) for [proj]
  box unshare --all               remove all shared items across every project
  box unshare --clip --all        remove clipboard drops (clip-*) across every project
EOF
}

clip_only=0
all_mode=0
declare -a positional=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --clip)
            clip_only=1
            shift
            ;;
        --all)
            all_mode=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1'" >&2
            usage >&2
            exit 1
            ;;
        *)
            positional+=("$1")
            shift
            ;;
    esac
done

if [ "${#positional[@]}" -gt 2 ]; then
    usage >&2
    exit 1
fi

PROJECTS_ROOT="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"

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

is_known_project() {
    local cand="$1" b
    [[ "$cand" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || return 1
    b="$(strip_flavor "$cand")"
    [ -d "$PROJECTS_ROOT/$b" ] || [ -d "$CFG_ROOT/$b/shared" ]
}

clear_shared_dir() { # clear_shared_dir <shared_dir> <clip_only:0|1> -> echoes removed count
    local sdir="$1" clip="$2" count=0 entry
    [ -d "$sdir" ] || { echo 0; return 0; }
    if [ "$clip" = 1 ]; then
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            rm -rf "$entry"
            count=$((count + 1))
        done < <(find "$sdir" -mindepth 1 -maxdepth 1 -name 'clip-*' 2>/dev/null || true)
    else
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            rm -rf "$entry"
            count=$((count + 1))
        done < <(find "$sdir" -mindepth 1 -maxdepth 1 2>/dev/null || true)
    fi
    echo "$count"
}

if [ "$all_mode" = 1 ]; then
    if [ "${#positional[@]}" -gt 0 ]; then
        echo "unexpected argument '${positional[0]}' with --all" >&2
        exit 1
    fi
    total=0
    if [ -d "$CFG_ROOT" ]; then
        while IFS= read -r sdir; do
            [ -n "$sdir" ] || continue
            c="$(clear_shared_dir "$sdir" "$clip_only")"
            total=$((total + c))
        done < <(find "$CFG_ROOT" -mindepth 2 -maxdepth 2 -type d -name 'shared' 2>/dev/null | LC_ALL=C sort || true)
    fi
    if [ "$clip_only" = 1 ]; then
        if [ "$total" -eq 0 ]; then
            echo "0 clipboard drops — already clean"
        else
            echo "unshared $total clipboard drop(s) across all projects"
        fi
    else
        if [ "$total" -eq 0 ]; then
            echo "0 shared items — already clean"
        else
            echo "unshared $total item(s) across all projects"
        fi
    fi
    exit 0
fi

p=""
item=""
if [ "${#positional[@]}" -eq 0 ]; then
    p="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
elif [ "${#positional[@]}" -eq 1 ]; then
    if [ "$clip_only" = 1 ]; then
        p="${positional[0]}"
    elif is_known_project "${positional[0]}"; then
        p="${positional[0]}"
    else
        p="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
        item="${positional[0]}"
    fi
else
    if [ "$clip_only" = 1 ]; then
        echo "cannot combine --clip with an explicit item name '${positional[1]}'" >&2
        exit 1
    fi
    p="${positional[0]}"
    item="${positional[1]}"
fi

[[ "$p" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$p'" >&2; exit 1; }
base="$(strip_flavor "$p")"
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }

shared_dir="$CFG_ROOT/$base/shared"

if [ "$clip_only" = 1 ]; then
    if [ ! -d "$shared_dir" ]; then
        echo "0 clipboard drops for $base"
        exit 0
    fi
    c="$(clear_shared_dir "$shared_dir" 1)"
    if [ "$c" -eq 0 ]; then
        echo "0 clipboard drops for $base"
    else
        echo "unshared $c clipboard drop(s) from $base"
    fi
    exit 0
fi

if [ -z "$item" ]; then
    if [ ! -d "$shared_dir" ]; then
        echo "no shared items for $base"
        exit 0
    fi
    c="$(clear_shared_dir "$shared_dir" 0)"
    if [ "$c" -eq 0 ]; then
        echo "no shared items for $base"
    else
        echo "unshared $c item(s) from $base"
    fi
    exit 0
fi

# Single item removal: strip trailing slash (shell completion on dirs) and
# reject path traversal or nested paths.
item="${item%/}"
case "$item" in
    ""|"."|".."|*/*)
        echo "invalid shared item name '$item' (pass the top-level name in /mnt/shared-ro)" >&2
        exit 1
        ;;
esac

target="$shared_dir/$item"
if [ ! -e "$target" ] && [ ! -L "$target" ]; then
    echo "no shared item '$item' for $base"
    exit 0
fi

rm -rf "$target"
echo "unshared '$item' from $base"
