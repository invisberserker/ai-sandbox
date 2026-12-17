#!/usr/bin/env bash
# =============================================================================
# share.sh — stage host files, directories, or clipboard images read-only
# =============================================================================
# Usage:
#   box share [proj]                  list shared items for [proj] (or CWD)
#   box share [proj] <file>           share a single regular non-symlink file
#   box share [proj] -r <dir>         share a directory recursively (regular files)
#   box share [proj] --clip           drop macOS clipboard image to /mnt/shared-ro
#
# Staged into ~/.config/ai-sandbox-projects/<base>/shared/ (0755, files 0644,
# subdirs 0755 so virtiofs 65534:65534 UID mapping inside Sysbox containers
# can read them at /mnt/shared-ro).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"

usage() {
    cat <<'EOF'
usage:
  box share [proj]                  list shared items in /mnt/shared-ro
  box share [proj] <file>           share a regular file read-only
  box share [proj] -r <dir>         share a directory recursively (regular files only)
  box share [proj] --clip           save macOS clipboard image to /mnt/shared-ro and copy path

options:
  -r, --recursive   share directory recursively
      --clip        drop macOS clipboard image (PNG) into /mnt/shared-ro/clip-*.png
      --no-copy     (with --clip) skip copying container path back to macOS clipboard
  -h, --help        show this help
EOF
}

recursive=0
clip=0
no_copy=0
declare -a positional=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        -r|--recursive)
            recursive=1
            shift
            ;;
        --clip)
            clip=1
            shift
            ;;
        --no-copy)
            no_copy=1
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

if [ "$clip" = 1 ] && [ "$recursive" = 1 ]; then
    echo "cannot combine --clip with -r/--recursive" >&2
    exit 1
fi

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
    [ -d "$PROJECTS_ROOT/$b" ] && [ -f "$CFG_ROOT/$b/.sandbox.env" ]
}

proj=""
src=""

if [ "$clip" = 1 ]; then
    if [ "${#positional[@]}" -gt 1 ]; then
        echo "unexpected argument '${positional[1]}' with --clip" >&2
        exit 1
    fi
    proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR" "${positional[0]:-}")"
elif [ "${#positional[@]}" -eq 0 ]; then
    if [ "$recursive" = 1 ]; then
        echo "missing directory path after -r" >&2
        usage >&2
        exit 1
    fi
    proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
elif [ "${#positional[@]}" -eq 1 ]; then
    if [ "$recursive" = 1 ]; then
        proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
        src="${positional[0]}"
    elif is_known_project "${positional[0]}"; then
        proj="${positional[0]}"
    else
        proj="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$REPO_DIR")"
        src="${positional[0]}"
    fi
else
    proj="${positional[0]}"
    src="${positional[1]}"
fi

[[ "$proj" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$proj'" >&2; exit 1; }
base="$(strip_flavor "$proj")"
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }

proj_dir="$PROJECTS_ROOT/$base"
cfg_dir="$CFG_ROOT/$base"
shared_dir="$cfg_dir/shared"

[ -d "$proj_dir" ] || { echo "no project dir ~/ai-projects/$base (try: box new $base)" >&2; exit 1; }
[ -f "$cfg_dir/.sandbox.env" ] || { echo "no $cfg_dir/.sandbox.env (try: box new $base)" >&2; exit 1; }

env_value() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

# Clipboard image drop mode
if [ "$clip" = 1 ]; then
    install -d -m 0755 "$shared_dir"
    tmp="$(mktemp "$shared_dir/.tmp-clip-XXXXXX.png")"
    trap 'rm -f "$tmp"' EXIT

    if [ -n "${AI_SANDBOX_CLIP_SOURCE_FILE:-}" ]; then
        [ -f "$AI_SANDBOX_CLIP_SOURCE_FILE" ] || { echo "clipboard source file not found: $AI_SANDBOX_CLIP_SOURCE_FILE" >&2; exit 1; }
        cp -f "$AI_SANDBOX_CLIP_SOURCE_FILE" "$tmp"
    else
        command -v osascript >/dev/null 2>&1 || { echo "osascript not found (macOS required for --clip)" >&2; exit 1; }
        res="$(osascript -l JavaScript - "$tmp" <<'JXA'
ObjC.import('AppKit');
function run(argv) {
  var outPath = argv[0];
  var pb = $.NSPasteboard.generalPasteboard;
  var img = $.NSImage.alloc.initWithPasteboard(pb);
  if (!img || img.isNil()) { return "NO_IMAGE"; }
  var tiff = img.TIFFRepresentation;
  if (!tiff || tiff.isNil()) { return "NO_IMAGE"; }
  var rep = $.NSBitmapImageRep.imageRepWithData(tiff);
  if (!rep || rep.isNil()) { return "NO_IMAGE"; }
  var png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $());
  if (!png || png.isNil()) { return "NO_IMAGE"; }
  var ok = png.writeToFileAtomically(outPath, true);
  return ok ? "OK" : "WRITE_FAIL";
}
JXA
)"
        case "$res" in
            OK) ;;
            NO_IMAGE)
                echo "no image on macOS clipboard (plain text already pastes directly in TUI)" >&2
                exit 1
                ;;
            *)
                echo "failed to read clipboard image ($res)" >&2
                exit 1
                ;;
        esac
    fi

    chmod 0644 "$tmp"
    ts="$(date +%Y%m%d-%H%M%S)"
    fname="clip-${ts}.png"
    idx=1
    while [ -e "$shared_dir/$fname" ]; do
        fname="clip-${ts}-${idx}.png"
        idx=$((idx + 1))
    done
    mv -f "$tmp" "$shared_dir/$fname"
    trap - EXIT

    keep="$(env_value "$cfg_dir/.sandbox.env" SANDBOX_CLIP_KEEP)"
    [ -n "$keep" ] || keep="${SANDBOX_CLIP_KEEP:-5}"
    case "$keep" in
        0) ;;
        ''|*[!0-9]*) keep=5 ;;
    esac
    if [ "$keep" != "0" ]; then
        (find "$shared_dir" -mindepth 1 -maxdepth 1 -type f -name 'clip-*.png' 2>/dev/null \
          | sed 's|.*/||' | LC_ALL=C sort -r | tail -n +"$((keep + 1))" || true) \
          | while IFS= read -r old; do
              [ -n "$old" ] && rm -f "$shared_dir/$old"
            done
    fi

    cpath="/mnt/shared-ro/$fname"
    if [ "$no_copy" = 0 ] && [ "${BOX_NO_CLIP_COPY:-0}" != "1" ] && command -v pbcopy >/dev/null 2>&1; then
        printf '%s' "$cpath" | pbcopy
        echo "shared clipboard image -> $cpath (in $base; path copied to clipboard)"
    else
        echo "shared clipboard image -> $cpath (in $base)"
    fi
    exit 0
fi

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
