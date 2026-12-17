#!/usr/bin/env bash
# =============================================================================
# rollback.sh — list, diff, partially restore, or full-restore APFS snapshots
# =============================================================================
# Usage:
#   box rollback [proj]                        list snapshots (auto + manual)
#   box rollback [proj] --diff <snap>          diff snapshot vs live workspace
#   box rollback [proj] <snap> --path <rel>    restore a single file or subdir
#   box rollback [proj] <snap> [VM]            full workspace restore
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

PROJECTS_ROOT="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
SNAP_ROOT="${AI_SNAPSHOTS_DIR:-$HOME/.ai-snapshots}"

usage() {
    cat <<'EOF'
usage:
  box rollback [proj]                        list snapshots for [proj] (or CWD)
  box rollback [proj] --diff <snap>          show diff between snapshot and current dir
  box rollback [proj] <snap> --path <rel>    restore a single file or directory
  box rollback [proj] <snap> [VM]            full restore (refuses while containers run)

options:
      --diff [<snap>]   show unified diff (excludes .git unless --include-git)
      --include-git     include .git directory in --diff output
      --path <relpath>  restore only one relative path from <snap>
      --vm <name>       target VM name (default from $VM_NAME / .just.env / ai-box)
  -h, --help            show this help
EOF
}

default_vm="${1:?usage: rollback.sh <default_vm> <repo_dir> [args...]}"
repo_dir="${2:?usage: rollback.sh <default_vm> <repo_dir> [args...]}"
shift 2

vm="$default_vm"
vm_explicit=0
diff_mode=0
include_git=0
rel_path=""
path_mode=0
snap=""
proj=""

snap_re='^[0-9]{8}-[0-9]{6}(-[a-z0-9][a-z0-9_-]{0,39})?$'

while [ "$#" -gt 0 ]; do
    case "$1" in
        --diff)
            diff_mode=1
            if [ "$#" -ge 2 ] && [[ "$2" =~ $snap_re ]]; then
                if [ -n "$snap" ]; then
                    echo "multiple snapshots specified ('$snap' and '$2')" >&2
                    exit 1
                fi
                snap="$2"
                shift 2
                continue
            fi
            shift
            ;;
        --diff=*)
            diff_mode=1
            val="${1#--diff=}"
            if [ -n "$snap" ]; then
                echo "multiple snapshots specified ('$snap' and '$val')" >&2
                exit 1
            fi
            snap="$val"
            shift
            ;;
        --include-git)
            include_git=1
            shift
            ;;
        --path)
            [ "$#" -ge 2 ] || { echo "missing value after --path" >&2; exit 1; }
            path_mode=1
            rel_path="$2"
            shift 2
            ;;
        --path=*)
            path_mode=1
            rel_path="${1#--path=}"
            shift
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            vm_explicit=1
            shift 2
            ;;
        --vm=*)
            vm="${1#--vm=}"
            vm_explicit=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1' (try: box rollback --help)" >&2
            exit 1
            ;;
        *)
            if [[ "$1" =~ $snap_re ]]; then
                if [ -n "$snap" ]; then
                    echo "unexpected extra snapshot '$1'" >&2
                    exit 1
                fi
                snap="$1"
            elif [ -z "$proj" ]; then
                proj="$1"
            elif [ "$vm_explicit" = 0 ] && [ "$vm" = "$default_vm" ]; then
                vm="$1"
                vm_explicit=1
            else
                echo "unexpected argument '$1'" >&2
                usage >&2
                exit 1
            fi
            shift
            ;;
    esac
done

[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

if [ "$diff_mode" = 1 ] && [ "$path_mode" = 1 ]; then
    echo "cannot combine --diff and --path" >&2
    exit 1
fi

p="$(bash "$SCRIPT_DIR/resolve-project.sh" --repo-dir "$repo_dir" "$proj")"
case "$p" in
    *-oc)    base="${p%-oc}" ;;
    *-dsh)   base="${p%-dsh}" ;;
    *-ch)    base="${p%-ch}" ;;
    *-pi)    base="${p%-pi}" ;;
    *-clean) base="${p%-clean}" ;;
    *)       base="$p" ;;
esac
[[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }

d="$PROJECTS_ROOT/$base"
snap_dir="$SNAP_ROOT/$base"

# List mode
if [ -z "$snap" ]; then
    if [ "$diff_mode" = 1 ] || [ "$path_mode" = 1 ]; then
        echo "missing snapshot timestamp (list with: box rollback $base)" >&2
        exit 1
    fi
    echo "== snapshots for '$base' (~/.ai-snapshots/$base) =="
    snaps="$(ls -1 "$snap_dir" 2>/dev/null | grep -E "$snap_re" | sort -r || true)"
    if [ -z "$snaps" ]; then
        echo "  (none yet — taken automatically before box up / box shell, or manually with: box snapshot $base)"
        exit 0
    fi
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        if [[ "$s" =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
            printf '  %s  (auto)\n' "$s"
        else
            printf '  %s  (manual)\n' "$s"
        fi
    done <<< "$snaps"
    echo
    echo "diff with:     box rollback $base --diff <snapshot>"
    echo "restore file:  box rollback $base <snapshot> --path <relpath>"
    echo "full restore:  box rollback $base <snapshot>"
    exit 0
fi

[[ "$snap" =~ $snap_re ]] || {
    echo "invalid snapshot '$snap' (expected YYYYMMDD-HHMMSS or YYYYMMDD-HHMMSS-label)" >&2
    exit 1
}
[ -d "$snap_dir/$snap" ] || { echo "snapshot not found: $snap_dir/$snap" >&2; exit 1; }

# Diff mode (read-only; allowed while containers are running)
if [ "$diff_mode" = 1 ]; then
    [ -d "$d" ] || { echo "project dir not found: $d" >&2; exit 1; }
    diff_args=(-ruN)
    [ "$include_git" = 1 ] || diff_args+=(--exclude=.git)

    color=0
    if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
        color=1
    fi

    diff_out=""
    rc=0
    diff_out="$(LC_ALL=C diff "${diff_args[@]}" "$snap_dir/$snap" "$d" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "(no differences between snapshot $snap and ~/ai-projects/$base)"
        exit 0
    elif [ "$rc" -ne 1 ]; then
        printf '%s\n' "$diff_out" >&2
        exit "$rc"
    fi

    if [ "$color" = 1 ]; then
        printf '%s\n' "$diff_out" | awk '
            BEGIN { r="\033[0m"; red="\033[31m"; grn="\033[32m"; cyn="\033[36m"; b="\033[1m" }
            /^--- / || /^\+\+\+ / { printf "%s%s%s\n", b, $0, r; next }
            /^@@ / { printf "%s%s%s\n", cyn, $0, r; next }
            /^\+/ { printf "%s%s%s\n", grn, $0, r; next }
            /^-/ { printf "%s%s%s\n", red, $0, r; next }
            { print }
        '
    else
        printf '%s\n' "$diff_out"
    fi
    exit 0
fi

running_for_base() {
    if [ "$(limactl list "$vm" --format '{{.Status}}' 2>/dev/null || true)" != "Running" ]; then
        return 0
    fi
    limactl shell "$vm" -- bash -lc '
      b="$1"
      for s in "-oc" "-dsh" "-ch" "-pi" "-clean" ""; do
        docker ps --filter "label=com.docker.compose.project=${b}${s}" --filter status=running --format "{{.Names}}"
      done
    ' _ "$base" 2>/dev/null || true
}

# Partial single-path restore
if [ "$path_mode" = 1 ]; then
    rel_path="${rel_path#./}"
    while [[ "$rel_path" == */ ]]; do
        rel_path="${rel_path%/}"
    done
    case "$rel_path" in
        ""|"."|".."|/*)
            echo "invalid relative path '$rel_path'" >&2
            exit 1
            ;;
    esac
    case "/$rel_path/" in
        */../*|*/./*)
            echo "invalid path traversal in '$rel_path'" >&2
            exit 1
            ;;
    esac

    src="$snap_dir/$snap/$rel_path"
    dst="$d/$rel_path"
    if [ ! -e "$src" ] && [ ! -L "$src" ]; then
        echo "path '$rel_path' not found in snapshot $snap" >&2
        exit 1
    fi

    active="$(running_for_base)"
    if [ -n "$active" ]; then
        echo "WARN: running sandbox container(s) for '$base':" >&2
        printf '  %s\n' "$active" >&2
    fi

    read -r -p "restore '$rel_path' in ~/ai-projects/$base from snapshot $snap? [y/N] " a
    [ "$a" = "y" ] || exit 0

    mkdir -p "$(dirname "$dst")"
    rm -rf "$dst"
    cp -cR "$src" "$dst"
    echo "restored ~/ai-projects/$base/$rel_path from $snap"
    exit 0
fi

# Full restore (refuses while containers are running)
active="$(running_for_base)"
if [ -n "$active" ]; then
    echo "refusing rollback: running sandbox container(s) for '$base':" >&2
    printf '  %s\n' "$active" >&2
    echo "stop them first (e.g. box clean $base)" >&2
    exit 1
fi

read -r -p "restore ~/ai-projects/$base to snapshot $snap (current dir moved to pre-rollback backup)? [y/N] " a
[ "$a" = "y" ] || exit 0

pre="pre-rollback-$(date +%Y%m%d-%H%M%S)"
if [ -e "$snap_dir/$pre" ]; then
    sleep 1
    pre="pre-rollback-$(date +%Y%m%d-%H%M%S)"
fi
if [ -d "$d" ]; then
    mv "$d" "$snap_dir/$pre"
fi
cp -cR "$snap_dir/$snap" "$d"
(ls -1 "$snap_dir" 2>/dev/null | grep -E '^pre-rollback-[0-9]{8}-[0-9]{6}$' | sort -r | tail -n +4 || true) \
  | while IFS= read -r old; do
      [ -n "$old" ] && rm -rf "$snap_dir/$old"
    done
echo "restored ~/ai-projects/$base from $snap"
[ -d "$snap_dir/$pre" ] && echo "previous state saved at ~/.ai-snapshots/$base/$pre"
