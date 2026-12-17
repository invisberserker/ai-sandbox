#!/usr/bin/env bash
# =============================================================================
# unshare.sh — remove ephemerally shared host files from project sandboxes
# =============================================================================
# Usage:
#   box unshare <proj> <item>    remove one shared file or directory
#   box unshare <proj>           remove all shared items for <proj>
#   box unshare --all            remove all shared items across all projects
# =============================================================================
set -euo pipefail

usage() {
    cat <<'EOF'
usage:
  box unshare <proj> <item>    remove one shared item from /mnt/shared-ro
  box unshare <proj>           remove all shared items for <proj>
  box unshare --all            remove all shared items across every project
EOF
}

if [ "$#" -eq 0 ] || [ "$#" -gt 2 ]; then
    usage >&2
    exit 1
fi

CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"

p="$1"
item="${2:-}"

case "$p" in
    -h|--help)
        usage
        exit 0
        ;;
esac

if [ "$p" != "--all" ] && [ "$item" = "--all" ]; then
    echo "--all replaces the project name, not the item: box unshare --all" >&2
    exit 1
fi

clear_shared_dir() { # clear_shared_dir <shared_dir> -> echoes removed count
    local sdir="$1" count=0 entry
    [ -d "$sdir" ] || { echo 0; return 0; }
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        rm -rf "$entry"
        count=$((count + 1))
    done < <(find "$sdir" -mindepth 1 -maxdepth 1 2>/dev/null || true)
    echo "$count"
}

if [ "$p" = "--all" ]; then
    if [ -n "$item" ]; then
        echo "unexpected argument '$item' after --all" >&2
        exit 1
    fi
    total=0
    if [ -d "$CFG_ROOT" ]; then
        while IFS= read -r sdir; do
            [ -n "$sdir" ] || continue
            c="$(clear_shared_dir "$sdir")"
            total=$((total + c))
        done < <(find "$CFG_ROOT" -mindepth 2 -maxdepth 2 -type d -name 'shared' 2>/dev/null | LC_ALL=C sort || true)
    fi
    if [ "$total" -eq 0 ]; then
        echo "0 shared items — already clean"
    else
        echo "unshared $total item(s) across all projects"
    fi
    exit 0
fi

[[ "$p" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$p'" >&2; exit 1; }
case "$p" in
    *-dsh)   base="${p%-dsh}" ;;
    *-ch)    base="${p%-ch}" ;;
    *-pi)    base="${p%-pi}" ;;
    *-clean) base="${p%-clean}" ;;
    *)       base="$p" ;;
esac
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }

shared_dir="$CFG_ROOT/$base/shared"

if [ -z "$item" ]; then
    if [ ! -d "$shared_dir" ]; then
        echo "no shared items for $base"
        exit 0
    fi
    c="$(clear_shared_dir "$shared_dir")"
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
