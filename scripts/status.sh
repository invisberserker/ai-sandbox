#!/usr/bin/env bash
# =============================================================================
# status.sh — VM health, host-file drift check/sync, and Time Machine exclusions
# =============================================================================
# Usage:
#   box status [VM] [--sync]
# =============================================================================
set -euo pipefail

usage() {
    cat <<'EOF'
usage:
  box status [VM] [--sync]

options:
      --sync        prompt to sync drifted/missing Mac host copies from repo
      --vm <name>   target VM name (default from $VM_NAME / .just.env / ai-box)
  -h, --help        show this help
EOF
}

default_vm="${1:?usage: status.sh <default_vm> <repo_dir> [args...]}"
repo_dir="${2:?usage: status.sh <default_vm> <repo_dir> [args...]}"
shift 2

vm="$default_vm"
sync=0
vm_set=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --sync)
            sync=1
            shift
            ;;
        --vm)
            [ "$#" -ge 2 ] || { echo "missing value after --vm" >&2; exit 1; }
            vm="$2"
            vm_set=1
            shift 2
            ;;
        --vm=*)
            vm="${1#--vm=}"
            vm_set=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown flag '$1' (try: box status --help)" >&2
            exit 1
            ;;
        *)
            if [ "$vm_set" = 1 ]; then
                echo "unexpected argument '$1'" >&2
                exit 1
            fi
            vm="$1"
            vm_set=1
            shift
            ;;
    esac
done

[[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }

echo "== VM '$vm' =="
limactl list "$vm" 2>/dev/null || echo "  (not created)"
if [ "$(limactl list "$vm" --format '{{.Status}}' 2>/dev/null || true)" = "Running" ]; then
    echo "-- kernel/holds --"
    limactl shell "$vm" -- bash -lc 'uname -r; apt-mark showhold | grep ^linux | head -5'
    echo "-- docker/sysbox --"
    limactl shell "$vm" -- bash -lc \
      'docker --version; dpkg -s sysbox-ce 2>/dev/null | grep ^Version; docker info 2>/dev/null | grep -i "^ *Runtimes:"'
    echo "-- vm disk --"
    limactl shell "$vm" -- df -h /
    echo "-- local images --"
    limactl shell "$vm" -- bash -lc \
      'docker images | grep -E "ai-(whiteboard|opencode|deepseek|chamber|pi)" || echo "  (none — run: box build)"'
    echo "-- sandbox network health --"
    limactl shell "$vm" -- bash -s <<'EOF'
names="$(docker ps --filter "label=com.docker.compose.service=agent" --filter "status=running" --format '{{.Names}}' 2>/dev/null || true)"
if [ -z "$names" ]; then
  echo "  (no running sandboxes)"
  exit 0
fi
while IFS= read -r c; do
  [ -n "$c" ] || continue
  res="$(docker exec -i "$c" sh 2>/dev/null <<'INNER' || echo "error|exec failed"
ip_addr="$(getent ahostsv4 host.docker.internal 2>/dev/null | awk '{print $1; exit}')"
if [ -z "$ip_addr" ]; then
  echo "skip|no host.docker.internal"
  exit 0
fi
route="$(ip -4 route get "$ip_addr" 2>/dev/null | head -1)"
case "$route" in
  local\ *) echo "warn|$ip_addr|$route" ;;
  "") echo "unknown|$ip_addr|no route" ;;
  *)
    dev="$(printf '%s\n' "$route" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
    echo "ok|$ip_addr|${dev:-unknown}"
    ;;
esac
INNER
)"
  state="${res%%|*}"
  rest="${res#*|}"
  case "$state" in
    ok)
      h_ip="${rest%%|*}"
      h_dev="${rest#*|}"
      printf '  ok: %s (host.docker.internal -> %s via %s)\n' "$c" "$h_ip" "$h_dev"
      ;;
    warn)
      h_ip="${rest%%|*}"
      h_route="${rest#*|}"
      proj="${c%-agent-1}"
      printf '  WARN: %s — local route shadows host.docker.internal (%s): %s\n' "$c" "$h_ip" "$h_route"
      printf '        fix: remove the conflicting inner network, or after box build run: box clean %s && box up %s\n' "$proj" "$proj"
      ;;
    skip)
      printf '  skip: %s (%s)\n' "$c" "$rest"
      ;;
    *)
      printf '  warn: %s — could not verify host.docker.internal route (%s)\n' "$c" "$rest"
      ;;
  esac
done <<< "$names"
EOF
fi

echo "== host files =="
sha_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

box_dst="${AI_HOST_BOX_DST:-$HOME/.dev/box}"
comp_dst="${AI_HOST_COMP_DST:-$HOME/.zfunc/_box}"
guard_dst="${AI_HOST_GIT_GUARD_DST:-$HOME/.config/zsh/ai-git-guard.zsh}"
gitcfg_dst="${AI_HOST_GITCONFIG_DST:-$HOME/.config/git/ai-sandbox.gitconfig}"

drift=0
comp_updated=0

check_host_file() { # <label> <src> <dst> <mode>
    local label="$1" src="$2" dst="$3" mode="$4"
    if [ ! -f "$src" ]; then
        printf '  %-24s source missing (%s)\n' "$label" "$src"
        return 0
    fi
    if [ ! -f "$dst" ]; then
        printf '  %-24s not installed (%s)\n' "$label" "$dst"
        if [ "$sync" = 1 ]; then
            read -r -p "    install $src -> $dst (mode $mode)? [y/N] " a
            if [ "$a" = "y" ]; then
                install -d -m 0755 "$(dirname "$dst")"
                install -m "$mode" "$src" "$dst"
                echo "    installed $dst"
                if [ "$label" = "completions/_box" ]; then comp_updated=1; fi
            fi
        fi
        return 0
    fi

    if [ "$(sha_of "$src")" = "$(sha_of "$dst")" ]; then
        printf '  %-24s ok (%s)\n' "$label" "$dst"
    else
        printf '  %-24s DRIFT (%s)\n' "$label" "$dst"
        drift=1
        if [ "$sync" = 1 ]; then
            diff -u "$dst" "$src" || true
            read -r -p "    update $dst from repo (mode $mode)? [y/N] " a
            if [ "$a" = "y" ]; then
                install -d -m 0755 "$(dirname "$dst")"
                install -m "$mode" "$src" "$dst"
                echo "    updated $dst"
                if [ "$label" = "completions/_box" ]; then comp_updated=1; fi
            fi
        fi
    fi
    return 0
}

check_host_file "bin/box" "$repo_dir/bin/box" "$box_dst" 0755
check_host_file "completions/_box" "$repo_dir/completions/_box" "$comp_dst" 0644
check_host_file "host/ai-git-guard.zsh" "$repo_dir/host/ai-git-guard.zsh" "$guard_dst" 0644
check_host_file "host/ai-sandbox.gitconfig" "$repo_dir/host/ai-sandbox.gitconfig" "$gitcfg_dst" 0644

if [ "$drift" = 1 ] && [ "$sync" = 0 ]; then
    echo "  hint: refresh drifted host copies with: box status --sync"
fi
if [ "$comp_updated" = 1 ]; then
    echo "  note: completions updated — refresh zsh cache: rm -f ~/.zcompdump* && exec zsh"
fi

echo "== Time Machine =="
lima_dir="${AI_LIMA_DIR:-$HOME/.lima}"
snap_dir="${AI_SNAPSHOTS_DIR:-$HOME/.ai-snapshots}"

check_tm() { # <label> <path>
    local label="$1" path="$2"
    if [ ! -e "$path" ]; then
        printf '  %-24s absent (%s)\n' "$label" "$path"
        return 0
    fi
    if ! command -v tmutil >/dev/null 2>&1; then
        printf '  %-24s tmutil unavailable\n' "$label"
        return 0
    fi
    local out
    out="$(tmutil isexcluded "$path" 2>/dev/null || true)"
    if printf '%s' "$out" | grep -q '\[Excluded\]'; then
        printf '  %-24s excluded (%s)\n' "$label" "$path"
    else
        printf '  %-24s NOT excluded (%s) — run: tmutil addexclusion "%s"\n' "$label" "$path" "$path"
    fi
    return 0
}

check_tm "Lima VM images" "$lima_dir"
check_tm "APFS snapshots" "$snap_dir"
