#!/usr/bin/env bash
# =============================================================================
# gateway-tokens.sh — collect per-project phantom tokens on Mac and sync to VM
# =============================================================================
# Reads ~/.config/ai-sandbox-projects/*/.sandbox.env, extracts each project's
# SANDBOX_OPENCODE_TOKEN / SANDBOX_DEEPSEEK_TOKEN (honoring ALLOW_OPENCODE_GO
# and ALLOW_DEEPSEEK), emits validated TSV on stdin, and pipes it to
# scripts/gateway-apply-tokens.sh inside the Lima VM.
# =============================================================================
set -euo pipefail

vm="${1:?usage: gateway-tokens.sh <vm>}"
[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

CFG_ROOT="${AI_SANDBOX_CFG_ROOT:-$HOME/.config/ai-sandbox-projects}"
REPO_IN_VM="${AI_SANDBOX_REPO_IN_VM:-}"

# compose-style value: last assignment wins, inline comment stripped.
env_value() { # env_value <file> <key>
    [ -f "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -1 \
      | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

tsv=""
if [ -d "$CFG_ROOT" ]; then
    while IFS= read -r envfile; do
        proj_dir="${envfile%/.sandbox.env}"
        proj="${proj_dir##*/}"
        if [[ ! "$proj" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
            echo "[gateway-tokens] skipping invalid project dir name '$proj'" >&2
            continue
        fi
        oc_tok="$(env_value "$envfile" SANDBOX_OPENCODE_TOKEN)"
        ds_tok="$(env_value "$envfile" SANDBOX_DEEPSEEK_TOKEN)"
        allow_oc="$(env_value "$envfile" ALLOW_OPENCODE_GO)"
        allow_ds="$(env_value "$envfile" ALLOW_DEEPSEEK)"

        if [ -n "$oc_tok" ] && [[ ! "$oc_tok" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "[gateway-tokens] skipping invalid SANDBOX_OPENCODE_TOKEN for '$proj'" >&2
            oc_tok=""
        fi
        if [ -n "$ds_tok" ] && [[ ! "$ds_tok" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "[gateway-tokens] skipping invalid SANDBOX_DEEPSEEK_TOKEN for '$proj'" >&2
            ds_tok=""
        fi

        [ "${allow_oc:-1}" = "1" ] || oc_tok=""
        [ "${allow_ds:-1}" = "1" ] || ds_tok=""

        tsv="${tsv}${proj}"$'\t'"${oc_tok}"$'\t'"${ds_tok}"$'\n'
    done < <(find "$CFG_ROOT" -mindepth 2 -maxdepth 2 -name '.sandbox.env' 2>/dev/null | LC_ALL=C sort)
fi

printf '%s' "$tsv" | limactl shell "$vm" -- sudo bash -lc '
  r="${1:-}"
  if [ -z "$r" ]; then
    if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
  fi
  exec bash "${r}/scripts/gateway-apply-tokens.sh"
' _ "$REPO_IN_VM"
