#!/usr/bin/env bash
# =============================================================================
# help.sh — clean, grouped CLI reference for `box --list` / `box`
# =============================================================================
set -euo pipefail

color=0
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then color=1; fi
if [ "$color" = 1 ]; then
    b=$'\033[1m'; d=$'\033[2m'; c=$'\033[36m'; r=$'\033[0m'
else
    b=""; d=""; c=""; r=""
fi

row() {
    printf '  %s%-31s%s %s\n' "$c" "$1" "$r" "$2"
}

printf '%s\n' "${b}box${r} — ai-sandbox CLI  ${d}(inside ~/ai-projects/<name>, <name> is inferred)${r}"
echo

printf '%s\n' "${b}Projects${r}"
row "ls [--stats] [vm]"           "List projects, flavors, posture & states"
row "new <name>"                  "Scaffold project dir & ~/.config/ai-sandbox-projects"
row "up [name|-flavor] [vm]"      "Start persistent background sandbox"
row "attach [name|-flavor] [vm]"  "Shell into running sandbox (exit stops nothing)"
row "open [name|-dsh|-ch] [vm]"   "Open Web UI (copies token URL / UI password)"
row "shell [name|-flavor] [vm]"   "One-off ephemeral sandbox session"
row "logs [name|-flavor] [-f]"    "Print or follow running sandbox logs"
row "clean [name|-flavor] [vm]"        "Stop sandbox & relays (explicit if >1 flavor)"
row "purge <name-flavor|-flavor> [vm]"  "Wipe flavor volumes (explicit flavor, y/N)"
echo

printf '%s\n' "${b}Files, Snapshots & Ports${r}"
row "share [name] [path|--clip]"  "Stage file, -r dir, or clipboard image ro"
row "unshare [name] [--clip|--all]" "Remove shared files or clipboard drops"
row "snapshot [name] [label]"     "Take manual APFS CoW checkpoint"
row "rollback [name] [snap]"      "List, --diff, --path restore, or full restore"
row "expose [name] [H[:C]]"       "Forward sandbox port to Mac localhost"
row "unexpose [name|--all]"       "Release port relays (all = fleet reset)"
row "activate [vm]"               "Keepalive ping for OpenCode Go 5h window"
echo

printf '%s\n' "${b}Secrets & Gateway${r}"
row "audit [name|.] [-f] [opts]"  "Inspect or stream gateway audit logs"
row "seed-secrets [vm]"           "Stream ~/.ai-secrets into VM RAM tmpfs"
row "gateway-reload [vm]"         "Reload gateway Caddyfile & sync tokens"
echo

printf '%s\n' "${b}VM & Images${r}"
row "vm-up [vm]"                  "Create/start VM, migrate mounts, seed secrets"
row "vm-stop [vm]"                "Stop VM (nothing deleted)"
row "vm-shell [vm]"               "Shell on VM (never run agents here)"
row "vm-rebuild [vm]"             "Delete, recreate VM, and rebuild images"
row "status [vm] [--sync]"        "VM health, host-file drift sync, TM check"
row "build [vm]"                  "Build all five flavor images"
row "bump-agents | bump-all"      "Refresh CLI pins or all toolchain/base pins"
row "verify [vm]"                 "Run full VM & five-flavor smoke tests"
row "nuke [vm]"                   "Delete VM entirely (source/secrets survive)"
echo

printf '%s\n' "${d}Flavors: -oc (opencode)  -dsh (deepseek)  -ch (chamber)  -pi  -clean${r}"
printf '%s\n' "${d}Details: docs/COMMANDS.md  |  just --list shows raw Justfile recipes${r}"
