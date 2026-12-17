#!/usr/bin/env bash
# =============================================================================
# share.sh — stage host files or directories read-only into a project sandbox
# =============================================================================
# Usage:
#   box share <proj>               list shared items for <proj>
#   box share <proj> <file>        share a single regular non-symlink file
#   box share <proj> -r <dir>      share a directory recursively (regular files only)
#
# Staged into ~/.config/ai-sandbox-projects/<base>/shared/ (0755, files 0644,
# subdirs 0755 so virtiofs 65534:65534 UID mapping inside Sysbox containers
# can read them at /mnt/shared-ro).
# =============================================================================
set -euo pipefail

usage() {
    cat <<'EOF'
usage:
  box share <proj>               list shared items in /mnt/shared-ro
  box share <proj> <file>        share a regular file read-only
  box share <proj> -r <dir>      share a directory recursively (regular files only)
EOF
}

recursive=0
declare -a positional=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        -r|--recursive)
            recursive=1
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

if [ "${#positional[@]}" -eq 0 ] || [ "${#positional[@]}" -gt 2 ]; then
    usage >&2
    exit 1
fi

proj="${positional[0]}"
src="${positional[1]:-}"

[[ "$proj" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$proj'" >&2; exit 1; }
case "$proj" in
    *-dsh)   base="${proj%-dsh}" ;;
    *-ch)    base="${proj%-ch}" ;;
    *-pi)    base="${proj%-pi}" ;;
    *-clean) base="${proj%-clean}" ;;
    *)       base="$proj" ;;
esac
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }

PROJECTS_ROOT="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"
proj_dir="$PROJECTS_ROOT/$base"
cfg_dir="$CFG_ROOT/$base"
shared_dir="$cfg_dir/shared"

[ -d "$proj_dir" ] || { echo "no project dir ~/ai-projects/$base (try: box new $base)" >&2; exit 1; }
[ -f "$cfg_dir/.sandbox.env" ] || { echo "no $cfg_dir/.sandbox.env (try: box new $base)" >&2; exit 1; }

# List mode
if [ -z "$src" ]; then
    if [ "$recursive" = 1 ]; then
        echo "missing directory path after -r" >&2
        usage >&2
        exit 1
    fi
    echo "== shared into $base (/mnt/shared-ro) =="
    if [ ! -d "$shared_dir" ]; then
        echo "  (none)"
        exit 0
    fi
    items="$(find "$shared_dir" -mindepth 1 -maxdepth 1 ! -name '.*' 2>/dev/null | LC_ALL=C sort || true)"
    if [ -z "$items" ]; then
        echo "  (none)"
        exit 0
    fi
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        bname="${item##*/}"
        if [ -d "$item" ]; then
            cnt="$(find "$item" -type f 2>/dev/null | wc -l | tr -d ' ')"
            printf '  /mnt/shared-ro/%s/  (%s file%s)\n' "$bname" "$cnt" "$( [ "$cnt" = 1 ] || echo s )"
        else
            sz="$(wc -c < "$item" | tr -d ' ')"
            printf '  /mnt/shared-ro/%s  (%s bytes)\n' "$bname" "$sz"
        fi
    done <<< "$items"
    exit 0
fi

# Resolve relative source path against caller's working directory.
caller_pwd="${BOX_CALLER_PWD:-$PWD}"
case "$src" in
    /*) ;;
    *)  src="$caller_pwd/$src" ;;
esac

if [ -L "$src" ]; then
    echo "refusing symlink '$src' (pass the real non-symlink file or directory)" >&2
    exit 1
fi
[ -e "$src" ] || { echo "source not found: $src" >&2; exit 1; }

install -d -m 0755 "$shared_dir"

if [ "$recursive" = 0 ]; then
    if [ -d "$src" ]; then
        echo "'$src' is a directory — pass -r to share recursively: box share $base -r \"$src\"" >&2
        exit 1
    fi
    if [ ! -f "$src" ]; then
        echo "refusing non-regular file: $src" >&2
        exit 1
    fi
    bname="$(basename "$src")"
    case "$bname" in
        ""|"."|".."|.* )
            echo "invalid file name '$bname'" >&2
            exit 1 ;;
    esac
    dst="$shared_dir/$bname"
    if [ -d "$dst" ]; then
        rm -rf "$dst"
    fi
    tmp="$(mktemp "$shared_dir/.tmp-share-XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    cp -f "$src" "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$dst"
    trap - EXIT
    echo "shared: $src -> /mnt/shared-ro/$bname (in $base)"
    exit 0
fi

# Recursive directory mode
if [ ! -d "$src" ]; then
    echo "not a directory: $src" >&2
    exit 1
fi

abs_dir="$(cd "$src" && pwd -P)"
if [ "$abs_dir" = "/" ] || [ "$abs_dir" = "$HOME" ]; then
    echo "refusing to share broad root directory '$abs_dir'" >&2
    exit 1
fi
bname="$(basename "$abs_dir")"
case "$bname" in
    ""|"."|".."|.* )
        echo "invalid directory name '$bname'" >&2
        exit 1 ;;
esac

tmp_dir="$(mktemp -d "$shared_dir/.tmp-share-XXXXXX")"
chmod 0755 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

copied=0
skipped=0
while IFS= read -r -d '' entry; do
    rel="${entry#"$abs_dir"}"
    rel="${rel#/}"
    [ -n "$rel" ] || continue
    if [ -L "$entry" ]; then
        skipped=$((skipped + 1))
        continue
    fi
    if [ -d "$entry" ]; then
        install -d -m 0755 "$tmp_dir/$rel"
    elif [ -f "$entry" ]; then
        install -d -m 0755 "$(dirname "$tmp_dir/$rel")"
        cp -f "$entry" "$tmp_dir/$rel"
        chmod 0644 "$tmp_dir/$rel"
        copied=$((copied + 1))
    else
        skipped=$((skipped + 1))
    fi
done < <(find -P "$abs_dir" -print0)

dst="$shared_dir/$bname"
rm -rf "$dst"
mv "$tmp_dir" "$dst"
trap - EXIT

echo "shared: $abs_dir -> /mnt/shared-ro/$bname/ ($copied file$( [ "$copied" = 1 ] || echo s ) in $base)"
if [ "$skipped" -gt 0 ]; then
    echo "note: skipped $skipped symlink(s) or special file(s)" >&2
fi
