#!/usr/bin/env bash
# =============================================================================
# seed-secrets.sh — install real API keys into VM RAM tmpfs (idempotent)
# =============================================================================
# Runs as root INSIDE the VM (`just seed-secrets` pipes
# ~/.ai-secrets/ai-gateway.env over SSH on stdin — there is no /mnt/secrets
# virtiofs mount and no on-disk copy inside the VM):
#
#     ~/.ai-secrets/ai-gateway.env     (on the Mac, 0600, outside any repo)
#          ── stdin over limactl shell ──►
#     /run/ai-gateway/secrets.env      (VM RAM-only tmpfs, root:root 0600)
#
# Only `REAL_<NAME>=...` assignments, `#` comments, and blank lines are
# accepted; anything else is rejected loudly before replacing the live file.
# Legacy /etc/ai-gateway/secrets.env (if present) is removed.
# =============================================================================
set -euo pipefail

DST="/run/ai-gateway/secrets.env"
LEGACY="/etc/ai-gateway/secrets.env"

install -d -m 0700 /run/ai-gateway
rm -f "$LEGACY"

tmp="$(mktemp /run/ai-gateway/secrets.env.XXXXXX)"
trap 'rm -f "$tmp"' EXIT

lineno=0
count=0
while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    # Strip optional trailing CR from CRLF editors.
    line="${line%$'\r'}"
    case "$line" in
        ''|'#'*)
            printf '%s\n' "$line" >> "$tmp"
            ;;
        *)
            if [[ "$line" =~ ^REAL_[A-Z0-9_]+= ]]; then
                printf '%s\n' "$line" >> "$tmp"
                count=$((count + 1))
            else
                echo "[seed-secrets] ERROR: rejected unexpected line $lineno (only REAL_*= assignments, comments, and blank lines allowed)" >&2
                exit 1
            fi
            ;;
    esac
done

install -m 0600 -o root -g root "$tmp" "$DST"
rm -f "$tmp"

RESTARTED=""
if systemctl cat ai-gateway.service >/dev/null 2>&1; then
    systemctl restart ai-gateway
    RESTARTED="; gateway restarted"
fi

if [ "$count" -eq 0 ]; then
    echo "[seed-secrets] WARNING: no REAL_* keys provided — gateway routes will return 401 until seeded${RESTARTED}" >&2
else
    echo "[seed-secrets] installed ${count} real key(s) in RAM (${DST})${RESTARTED}"
fi
