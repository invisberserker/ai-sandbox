#!/usr/bin/env bash
# =============================================================================
# resolve-project.sh — resolve an explicit project[-flavor] arg or infer from CWD
# =============================================================================
# Usage:
#   resolve-project.sh [--allow-flavor] [--repo-dir <dir>] [arg]
#
# Reads BOX_CALLER_PWD (fallback: $PWD) and AI_PROJECTS_DIR (default: ~/ai-projects).
# - Empty arg: infers <base> when BOX_CALLER_PWD is inside AI_PROJECTS_DIR/<base>.
# - Flavor suffix only (-oc, -dsh, -ch, -pi, -clean) with --allow-flavor: infers <base>
#   and appends the suffix.
# - Explicit arg: validates project[-flavor] syntax and prints it.
# Never infers the live control repo (--repo-dir) from CWD.
# =============================================================================
set -euo pipefail

allow_flavor=0
repo_dir=""
arg=""
have_arg=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow-flavor)
            allow_flavor=1
            shift
            ;;
        --repo-dir)
            [ "$#" -ge 2 ] || { echo "missing value after --repo-dir" >&2; exit 1; }
            repo_dir="$2"
            shift 2
            ;;
        --repo-dir=*)
            repo_dir="${1#--repo-dir=}"
            shift
            ;;
        --help|-h)
            echo "usage: resolve-project.sh [--allow-flavor] [--repo-dir <dir>] [arg]"
            exit 0
            ;;
        --)
            shift
            if [ "$#" -gt 0 ]; then
                arg="$1"
                have_arg=1
                shift
            fi
            if [ "$#" -gt 0 ]; then
                echo "unexpected extra argument '$1'" >&2
                exit 1
            fi
            ;;
        *)
            if [ "$have_arg" = 1 ]; then
                echo "unexpected extra argument '$1'" >&2
                exit 1
            fi
            arg="$1"
            have_arg=1
            shift
            ;;
    esac
done

infer_from_cwd() {
    local caller="${BOX_CALLER_PWD:-$PWD}"
    local projects_root="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
    [ -d "$projects_root" ] || return 1
    [ -d "$caller" ] || return 1

    local projects_abs caller_abs
    projects_abs="$(cd -P "$projects_root" 2>/dev/null && pwd -P)" || return 1
    caller_abs="$(cd -P "$caller" 2>/dev/null && pwd -P)" || return 1

    case "$caller_abs" in
        "$projects_abs"/*) ;;
        *) return 1 ;;
    esac

    local rel="${caller_abs#"$projects_abs"/}"
    local base="${rel%%/*}"
    [ -n "$base" ] || return 1

    if [ -n "$repo_dir" ] && [ -d "$repo_dir" ]; then
        local repo_abs proj_abs
        repo_abs="$(cd -P "$repo_dir" 2>/dev/null && pwd -P || true)"
        proj_abs="$(cd -P "$projects_abs/$base" 2>/dev/null && pwd -P || true)"
        if [ -n "$repo_abs" ] && [ "$proj_abs" = "$repo_abs" ]; then
            echo "refusing to infer live ai-sandbox repo '$base' from CWD — pass another project name" >&2
            return 2
        fi
    fi

    if [[ ! "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
        echo "cannot infer project name from directory '$base' (must match ^[a-z0-9][a-z0-9_-]*$)" >&2
        return 2
    fi

    printf '%s\n' "$base"
    return 0
}

if [ -z "$arg" ]; then
    rc=0
    base="$(infer_from_cwd)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        printf '%s\n' "$base"
        exit 0
    elif [ "$rc" -eq 2 ]; then
        exit 1
    else
        echo "missing project name (pass NAME or run inside ~/ai-projects/<project>)" >&2
        exit 1
    fi
fi

if [ "$allow_flavor" = 1 ]; then
    case "$arg" in
        -oc|-dsh|-ch|-pi|-clean)
            rc=0
            base="$(infer_from_cwd)" || rc=$?
            if [ "$rc" -eq 0 ]; then
                printf '%s%s\n' "$base" "$arg"
                exit 0
            elif [ "$rc" -eq 2 ]; then
                exit 1
            else
                echo "missing project name before '$arg' (pass NAME$arg or run inside ~/ai-projects/<project>)" >&2
                exit 1
            fi
            ;;
    esac
fi

if [[ ! "$arg" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    echo "invalid project name '$arg'" >&2
    exit 1
fi

printf '%s\n' "$arg"
