#!/usr/bin/env bash
# =============================================================================
# compose-masks.sh — emit transient Compose override for MNT_LOCKED workspace masks
# =============================================================================
# Usage:
#   compose-masks.sh <base> <proj_dir_mac> <proj_dir_vm> <cfg_dir_mac> <cfg_dir_vm>
#
# Outputs the VM-side override path (<cfg_dir_vm>/.compose.masks.yaml) if any
# bind mounts are needed, or nothing if no mounts apply (and removes any stale
# .compose.masks.yaml).
#
# Controls (read from <cfg_dir_mac>/.sandbox.env):
#   SANDBOX_PROTECT_GIT_META=1   (default 1) bind /workspace/.git/hooks ro
#                                while keeping /workspace/.git/config writable
#   SANDBOX_MASK=default         (default) mask .env* (except example/sample/
#                                template/dist/schema) & common secret suffixes
#                                via a read-only 0-byte regular file; set to
#                                'none' or '0' to disable, custom globs to
#                                replace, or '+globs' to extend defaults
# =============================================================================
set -euo pipefail

base="${1:?usage: compose-masks.sh <base> <proj_dir_mac> <proj_dir_vm> <cfg_dir_mac> <cfg_dir_vm>}"
proj_dir_mac="${2:?}"
proj_dir_vm="${3:?}"
cfg_dir_mac="${4:?}"
cfg_dir_vm="${5:?}"

sandbox_env="$cfg_dir_mac/.sandbox.env"
out_mac="$cfg_dir_mac/.compose.masks.yaml"
out_vm="$cfg_dir_vm/.compose.masks.yaml"

env_value() {
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//' \
      | sed 's/^"//; s/"$//; s/^'\''//; s/'\''$//'
}

protect_git="$(env_value "$sandbox_env" SANDBOX_PROTECT_GIT_META)"
protect_git="${protect_git:-1}"

mask_spec="$(env_value "$sandbox_env" SANDBOX_MASK)"
mask_spec="${mask_spec:-default}"

yaml_sq() { # single-quote for Docker Compose YAML (escape ' -> '' and $ -> $$)
    local v="$1" dlr='$' sq="'"
    v="${v//$dlr/$dlr$dlr}"
    v="${v//$sq/$sq$sq}"
    printf "'%s'" "$v"
}

declare -a sources=()
declare -a targets=()

# 1. Read-only /workspace/.git/hooks (keep /workspace/.git/config writable)
if [ "$protect_git" != "0" ] && [ -d "$proj_dir_mac/.git" ] && [ ! -L "$proj_dir_mac/.git" ]; then
    if [ -d "$proj_dir_mac/.git/hooks" ] && [ ! -L "$proj_dir_mac/.git/hooks" ]; then
        sources+=("${proj_dir_vm}/.git/hooks")
        targets+=("/workspace/.git/hooks")
    else
        install -d -m 0755 "$cfg_dir_mac/.ro-empty-hooks"
        sources+=("${cfg_dir_vm}/.ro-empty-hooks")
        targets+=("/workspace/.git/hooks")
    fi
fi

# 2. Sub-workspace secret file masking -> read-only 0-byte regular file
# (Linux MS_RDONLY exempts device nodes like /dev/null from EROFS; a 0-byte
# regular file enforces EROFS on writes and keeps `[ -f ]` true for tools.)
use_default_masks=0
custom_globs=""
case "$mask_spec" in
    none|0|"")
        ;;
    default)
        use_default_masks=1
        ;;
    +*)
        use_default_masks=1
        custom_globs="${mask_spec#+}"
        ;;
    *)
        custom_globs="$mask_spec"
        ;;
esac

matches_default_mask() {
    local name="$1"
    case "$name" in
        .env.example|.env.sample|.env.template|.env.dist|.env.schema)
            return 1
            ;;
        .env|.env.*)
            return 0
            ;;
        *.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|*credentials*.json|*service-account*.json|*service_account*.json)
            return 0
            ;;
    esac
    return 1
}

matches_custom_mask() {
    local name="$1" pat
    for pat in $custom_globs; do
        # shellcheck disable=SC2254
        case "$name" in
            $pat) return 0 ;;
        esac
    done
    return 1
}

# Keep an existing 0-byte regular file's inode intact across runs/flavors so
# concurrent containers holding an active bind mount aren't unlinked underneath.
empty_file_ready=0
ensure_empty_file() {
    [ "$empty_file_ready" = 1 ] && return 0
    if [ ! -f "$cfg_dir_mac/.ro-empty-file" ] || [ -L "$cfg_dir_mac/.ro-empty-file" ] || [ -s "$cfg_dir_mac/.ro-empty-file" ]; then
        rm -f "$cfg_dir_mac/.ro-empty-file"
        : > "$cfg_dir_mac/.ro-empty-file"
    fi
    chmod 0444 "$cfg_dir_mac/.ro-empty-file"
    empty_file_ready=1
}

if [ "$use_default_masks" = 1 ] || [ -n "$custom_globs" ]; then
    if [ -d "$proj_dir_mac" ]; then
        while IFS= read -r -d '' fpath; do
            rel="${fpath#"$proj_dir_mac"/}"
            [ -n "$rel" ] || continue
            # Reject paths with newlines to guarantee YAML line safety.
            case "$rel" in
                *$'\n'*) continue ;;
            esac
            bname="${rel##*/}"
            matched=0
            if [ "$use_default_masks" = 1 ] && matches_default_mask "$bname"; then
                matched=1
            elif [ -n "$custom_globs" ] && matches_custom_mask "$bname"; then
                matched=1
            fi
            if [ "$matched" = 1 ]; then
                ensure_empty_file
                sources+=("${cfg_dir_vm}/.ro-empty-file")
                targets+=("/workspace/${rel}")
            fi
        done < <(find -P "$proj_dir_mac" -maxdepth 5 \
            \( -name .git -o -name node_modules -o -name target -o -name dist -o -name build -o -name .venv -o -name venv -o -name __pycache__ -o -name .next -o -name .turbo \) -prune \
            -o -type f ! -type l -print0 2>/dev/null | LC_ALL=C sort -z || true)
    fi
fi

if [ "${#targets[@]}" -eq 0 ]; then
    rm -f "$out_mac"
    exit 0
fi

tmp="$(mktemp "$cfg_dir_mac/.compose.masks.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

{
    echo "# Generated by scripts/compose-masks.sh for $base — do not edit by hand."
    echo "services:"
    echo "  agent:"
    echo "    volumes:"
    i=0
    while [ "$i" -lt "${#targets[@]}" ]; do
        printf '      - type: bind\n'
        printf '        source: %s\n' "$(yaml_sq "${sources[$i]}")"
        printf '        target: %s\n' "$(yaml_sq "${targets[$i]}")"
        printf '        read_only: true\n'
        i=$((i + 1))
    done
} > "$tmp"

chmod 0644 "$tmp"
mv -f "$tmp" "$out_mac"
trap - EXIT
printf '%s\n' "$out_vm"
