# =============================================================================
# ai-sandbox — day-2 operations surface.
# Install just on the Mac:  brew install just
# List tasks:               just --list
# Full reference:          docs/COMMANDS.md
#
# The happy paths:
#   just vm-up && just build && just verify
#   just new proj-alpha && just up proj-alpha
#   just new web-proj  && just up web-proj-dsh      (DeepSeek web UI)
#   just new web-proj  && just up web-proj-ch       (OpenChamber web UI)
#   just new tools     && just up tools-pi          (Pi coding agent TUI)
#   just new tools     && just up tools-clean       (no agent CLI)
# Weekly:   just bump-agents && just build && just verify
# Idle AM:  just activate            (OpenCode Go keepalive: dad-joke ping)
# Reset:    just vm-rebuild   (VM)  /  just purge proj-alpha  (one flavor)
#
# FLAVORS: every project verb takes the project name with an optional
# flavor suffix — `test` (OpenCode TUI), `test-dsh` (DeepSeek Harness),
# `test-ch` (OpenChamber web workspace, OpenCode engine), `test-pi`
# (Pi coding agent TUI), `test-clean` (ai-whiteboard, no agent CLI). All
# mount the same ~/ai-projects/test dir;
# the suffix namespaces containers/volumes/networks (the compose project
# name) and selects the image. Same flavor twice concurrently is refused
# where it would corrupt (`shell` vs `up`).
#
# VM names: commands take the VM name as a trailing argument
# (just vm-up my-box), else $VM_NAME from your shell or .just.env,
# else "ai-box". VM build settings (guest user, sizing): .lima.env —
# one limactl --set per line, applied at creation.
# =============================================================================

# .just.env (optional, gitignored): a VM_NAME=… line here becomes the
# ambient default. Shell env wins; a missing file is a no-op.
set dotenv-path := ".just.env"

# Name resolution: CLI arg → $VM_NAME (shell beats .just.env) → "ai-box".
vm_name    := env_var_or_default("VM_NAME", "ai-box")
webui_port := env_var_or_default("WEBUI_PORT", "4080")
repo_dir   := justfile_directory()
repo_in_vm := env_var_or_default("AI_SANDBOX_REPO_IN_VM", "") # empty = auto-detect /mnt/ai-sandbox-repo -> /mnt/projects/ai-sandbox inside VM
cfg_root   := env_var("HOME") / ".config/ai-sandbox-projects"
cfg_in_vm  := "/mnt/sandbox-cfg"         # read-only per-project config mount inside the VM

# ─── internal plumbing ────────────────────────────────────────────────────────

# internal: print the NAMES of this project-flavor's currently RUNNING
# containers (the `up` service container and any live `shell` one-offs),
# one per line; empty output = nothing running. Exits 0 unconditionally —
# callers capture it with command substitution, and a nonzero exit would
# make the sub-just invocation print a "recipe failed" line on every
# happy-path run (a false alarm). Real failures (VM down) surface from
# the main verb instead.
[private]
running_containers vm project:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    p="{{project}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    [[ "$p" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$p'" >&2; exit 1; }
    limactl shell "$vm" -- bash -lc \
      'docker ps --filter "label=com.docker.compose.project=$1" --filter status=running --format "{{"{{"}}.Names{{"}}"}}"' _ "$p" 2>/dev/null || true

# internal: sync per-project phantom tokens to the VM's gateway (/run/ai-gateway/tokens.caddy).
[private]
_gateway_sync vm:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    bash "{{repo_dir}}/scripts/gateway-tokens.sh" "$vm"

# internal: sync running -dsh/-ch containers to the VM's Caddy Web UI reverse proxy.
[private]
_webui_sync vm:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    limactl shell "$vm" -- sudo bash -lc '
      r="${1:-}"
      if [ -z "$r" ]; then
        if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
      fi
      exec bash "${r}/scripts/webui-sync.sh"
    ' _ "{{repo_in_vm}}"

# internal: refuse to sandbox the live control repo itself.
[private]
_guard_live_repo base:
    #!/bin/bash
    set -euo pipefail
    base="{{base}}"
    projects_root="${AI_PROJECTS_DIR:-$HOME/ai-projects}"
    cand="$projects_root/$base"
    if [ -d "$cand" ] && [ -d "{{repo_dir}}" ]; then
        cand_abs="$(cd -P "$cand" 2>/dev/null && pwd -P || true)"
        repo_abs="$(cd -P "{{repo_dir}}" 2>/dev/null && pwd -P || true)"
        if [ -n "$cand_abs" ] && [ "$cand_abs" = "$repo_abs" ]; then
            echo "refusing to sandbox the live ai-sandbox control repo ({{repo_dir}}) — relocate it outside ~/ai-projects (e.g. ~/dev/ai-sandbox) and iterate in a separate clone like ~/ai-projects/ai-sandbox-dev" >&2
            exit 1
        fi
    fi

# internal: create an APFS CoW snapshot of ~/ai-projects/<base> under ~/.ai-snapshots/<base>/<ts>
# and prune auto snapshots to SANDBOX_SNAPSHOT_KEEP (default 3).
[private]
_snapshot base:
    #!/bin/bash
    set -euo pipefail
    bash "{{repo_dir}}/scripts/snapshot.sh" --auto "{{base}}"

# internal: remove this project-flavor's expose relays (label-scoped).
# Called by clean/purge BEFORE `compose down` so the network removal
# never trips over a relay attached to it.
[private]
sweep_relays vm project:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    p="{{project}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    [[ "$p" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$p'" >&2; exit 1; }
    limactl shell "$vm" -- bash -lc \
      'ids="$(docker ps -aq --filter "label=ai-sandbox.relay=$1")"; [ -n "$ids" ] && docker rm -f $ids >/dev/null; exit 0' _ "$p"

# internal: docker compose against a project sandbox. The project arg may
# carry a flavor suffix: `-dsh` selects the DeepSeek Harness override and
# image, `-ch` the OpenChamber override and image (`ai-chamber`), `-pi` the Pi
# override and image, `-clean` ai-whiteboard, and the bare name is
# OpenCode. The DIR is always the bare
# name. This recipe runs on the MAC (guards check ~/ai-projects, the mount
# source); docker compose itself runs in the VM via limactl shell.
# --project-directory is explicit so bind mounts resolve against the
# project dir; --env-file points at .sandbox.env (never a repo's .env).
# File ORDER matters: compose.ports.yaml (only when SANDBOX_PORTS=1) comes
# BEFORE compose.dsh.yaml / compose.chamber.yaml, whose `ports: !override`
# REPLACES the opencode window. The dsh/chamber dev windows are their own
# opt-in files, merged LAST. compose.pi.yaml carries no `ports:` key (pi
# is a TUI), so the plain opencode window passes through it untouched.
# That order relies on docker compose >= 2.24
# (the same floor as env_file `required: false` in compose.sandbox.yaml).
[private]
compose vm project *args:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    p="{{project}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    [[ "$p" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$p'" >&2; exit 1; }
    case "$p" in
      *-dsh)   base="${p%-dsh}";   flavor="deepseek" ;;
      *-ch)    base="${p%-ch}";    flavor="chamber" ;;
      *-pi)    base="${p%-pi}";    flavor="pi" ;;
      *-clean) base="${p%-clean}"; flavor="whiteboard" ;;
      *)       base="$p";          flavor="opencode" ;;
    esac
    [[ "$base" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "invalid project name '$base'" >&2; exit 1; }
    just -f {{justfile()}} _guard_live_repo "$base"
    d="$HOME/ai-projects/$base"
    g="/mnt/projects/$base"
    cfg_dir="{{cfg_root}}/$base"
    cfg_g="{{cfg_in_vm}}/$base"
    [ -d "$d" ] || { echo "no project dir ~/ai-projects/$base (try: box new $base)" >&2; exit 1; }
    if [ ! -f "$cfg_dir/.sandbox.env" ]; then
        if [ -f "$d/.sandbox.env" ]; then
            echo "legacy in-workspace config found in ~/ai-projects/$base — run: box new $base (migrates it)" >&2
        else
            echo "no ~/.config/ai-sandbox-projects/$base/.sandbox.env (try: box new $base)" >&2
        fi
        exit 1
    fi
    # Ensure the read-only shared staging dir exists (0755 for virtiofs 65534:65534 inside Sysbox).
    install -d -m 0755 "$cfg_dir/shared"
    # compose-style value: last assignment wins, inline comment stripped.
    env_value() { # env_value <file> <key>
        [ -f "$1" ] || return 0
        sed -n "s/^$2=//p" "$1" | tail -1 \
          | sed 's/[[:space:]]*#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
    }
    # Optional shared tag pin — all flavors are built together by `just build`.
    tag="$(env_value "$cfg_dir/.sandbox.env" IMAGE_TAG)"
    if [ -n "$tag" ] && [[ ! "$tag" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "invalid IMAGE_TAG '$tag' in $cfg_dir/.sandbox.env (allowed: A-Za-z0-9._-)" >&2
        exit 1
    fi
    ports_on=0
    [ "$(env_value "$cfg_dir/.sandbox.env" SANDBOX_PORTS)" = "1" ] && ports_on=1
    rel_files=("sandbox/compose.sandbox.yaml")
    if [ "$ports_on" = "1" ]; then
        rel_files+=("sandbox/compose.ports.yaml")
    fi
    if [ "$flavor" = "deepseek" ]; then
        rel_files+=("sandbox/compose.dsh.yaml")
        if [ "$ports_on" = "1" ]; then
            rel_files+=("sandbox/compose.dsh.ports.yaml")
        fi
    fi
    if [ "$flavor" = "chamber" ]; then
        rel_files+=("sandbox/compose.chamber.yaml")
        if [ "$ports_on" = "1" ]; then
            rel_files+=("sandbox/compose.chamber.ports.yaml")
        fi
    fi
    if [ "$flavor" = "pi" ]; then
        rel_files+=("sandbox/compose.pi.yaml")
    fi
    mask_file="$(bash "{{repo_dir}}/scripts/compose-masks.sh" "$base" "$d" "$g" "$cfg_dir" "$cfg_g")"
    # A FOLLOWING log stream is infinite by design. Ctrl+C travels through
    # the ssh pty as the remote side exiting 130 — the follow's intended
    # end, not a failure. Remap 130 → 0 for follow invocations only, so
    # the stream ends quietly instead of printing "recipe failed" at
    # every just layer. The default dump is finite and gets no special
    # casing (an interrupted dump is a real interruption); every other
    # verb keeps honest failure reporting.
    rc=0
    limactl shell "$vm" -- bash -lc '
      cd "$1"
      export SANDBOX_IMAGE="$2" SANDBOX_CFG_DIR="$3" COMPOSE_PROJECT_NAME="$4" WEBUI_PORT="$5"
      mask="$6"
      r_override="$7"
      shift 7
      if [ -n "$r_override" ]; then
        repo_vm="$r_override"
      elif [ -d /mnt/ai-sandbox-repo ]; then
        repo_vm="/mnt/ai-sandbox-repo"
      else
        repo_vm="/mnt/projects/ai-sandbox"
      fi
      cfiles=()
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --*) break ;;
          *) cfiles+=(-f "${repo_vm}/$1"); shift ;;
        esac
      done
      if [ -n "$mask" ]; then
        cfiles+=(-f "$mask")
      fi
      exec docker compose --env-file "$SANDBOX_CFG_DIR/.sandbox.env" "${cfiles[@]}" "$@"
    ' _ "$g" "ai-$flavor:${tag:-latest}" "$cfg_g" "$p" "{{webui_port}}" "$mask_file" "{{repo_in_vm}}" \
      "${rel_files[@]}" --project-directory . --project-name "$p" {{args}} || rc=$?
    case "{{args}}" in
        logs*\ -f\ *|logs*\ --follow\ *) [ "$rc" -eq 130 ] && exit 0 ;;
    esac
    exit "$rc"

# ─── VM lifecycle ─────────────────────────────────────────────────────────────

# vm-up [NAME] — create/provision the VM, or start an existing one.
[group('vm')]
vm-up name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    command -v limactl >/dev/null 2>&1 || { echo "lima missing: brew install lima" >&2; exit 1; }
    # Lima mounts must exist on the Mac before start.
    mkdir -p ~/ai-projects ~/.config/ai-sandbox-projects
    chmod 700 ~/.config/ai-sandbox-projects
    # .lima.env (optional, gitignored): creation-time lima overrides, one
    # limactl --set per `path=value` line. Creation only — see .lima.env.example.
    LIMA_ENV="{{repo_dir}}/.lima.env"
    exists=0
    if limactl list -q 2>/dev/null | grep -q "^${vm}$"; then exists=1; fi
    if [ "$exists" = 1 ]; then
        vm_dir="$(limactl list "$vm" --format '{{"{{"}}.Dir{{"}}"}}' 2>/dev/null || true)"
        if [ -n "$vm_dir" ] && [ -f "$vm_dir/lima.yaml" ]; then
            needs_mount_update=0
            if ! grep -q '/mnt/sandbox-cfg' "$vm_dir/lima.yaml" \
               || grep -q '/mnt/secrets' "$vm_dir/lima.yaml" \
               || ! grep -q '/mnt/ai-sandbox-repo' "$vm_dir/lima.yaml"; then
                needs_mount_update=1
            fi
            if [ "$needs_mount_update" = 0 ]; then
                cur_repo_loc="$(ruby -ryaml -e 'y=YAML.load_file(ARGV[0]); m=(y["mounts"]||[]).find{|x| x["mountPoint"]=="/mnt/ai-sandbox-repo"}; puts m["location"] if m' "$vm_dir/lima.yaml" 2>/dev/null || true)"
                if [ -n "$cur_repo_loc" ]; then
                    cur_expanded="${cur_repo_loc/#\~/$HOME}"
                    cur_abs="$(cd -P "$cur_expanded" 2>/dev/null && pwd -P || printf '%s' "$cur_expanded")"
                    repo_abs="$(cd -P "{{repo_dir}}" 2>/dev/null && pwd -P || printf '%s' "{{repo_dir}}")"
                    [ "$cur_abs" = "$repo_abs" ] || needs_mount_update=1
                fi
            fi
            if [ "$needs_mount_update" = 1 ]; then
                echo "VM '$vm' mounts need updating (mount ~/.config/ai-sandbox-projects ro; mount {{repo_dir}} at /mnt/ai-sandbox-repo ro; drop /mnt/secrets)."
                read -r -p "Apply updated mounts to VM '$vm'? This restarts the VM and stops running sandboxes. [y/N] " a
                if [ "$a" = "y" ]; then
                    if [ "$(limactl list "$vm" --format '{{"{{"}}.Status{{"}}"}}' 2>/dev/null || true)" = "Running" ]; then
                        limactl stop "$vm"
                    fi
                    limactl edit "$vm" --set ".mounts = [{\"location\":\"~/ai-projects\",\"mountPoint\":\"/mnt/projects\",\"writable\":true},{\"location\":\"~/.config/ai-sandbox-projects\",\"mountPoint\":\"/mnt/sandbox-cfg\",\"writable\":false},{\"location\":\"{{repo_dir}}\",\"mountPoint\":\"/mnt/ai-sandbox-repo\",\"writable\":false}]"
                else
                    echo "WARN: continuing without updated /mnt/ai-sandbox-repo mount — re-run 'box vm-up' later to apply it" >&2
                fi
            fi
        fi
    fi
    set --
    has_mounts_override=0
    if [ -f "$LIMA_ENV" ]; then
        if [ "$exists" = 1 ]; then
            echo "VM '$vm' exists — .lima.env applies at creation only (box vm-rebuild to apply)" >&2
        else
            while IFS='=' read -r k v; do
                case "$k" in ''|'#'*) continue ;; esac
                [ -n "$v" ] || continue
                k="${k#.}"
                [ "$k" = "mounts" ] && has_mounts_override=1
                # limactl --set takes JSON-ish values: bare numbers and
                # bools pass through; everything else gets quoted.
                if [ "$v" = true ] || [ "$v" = false ] || [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                    :
                elif [[ "$v" == \"* ]]; then
                    :
                else
                    v="\"$v\""
                fi
                set -- "$@" --set ".${k}=${v}"
            done < "$LIMA_ENV"
        fi
    fi
    if [ "$exists" = 0 ] && [ "$has_mounts_override" = 0 ]; then
        set -- "$@" --set ".mounts[2].location=\"{{repo_dir}}\""
    fi
    # `limactl start NAME` starts an existing instance (no-op if running);
    # the FILE form creates one. --set is creation-only.
    if [ "$exists" = 1 ]; then
        limactl start "$vm"
    else
        limactl start --name="$vm" "$@" "{{repo_dir}}/vm/ai-box.yaml"
    fi
    # Docker group for the VM user — every compose command needs it.
    # Applied here after the boot: an authenticated session as that user,
    # with lima's passwordless sudo. Idempotent; follows .lima.env user.name.
    limactl shell "$vm" -- bash -lc 'u="$(id -un)"; sudo usermod -aG docker "$u" && id -nG "$u" | grep -qw docker && echo "VM user $u is in the docker group"' \
      || { echo "FAILED to add the VM user to the docker group — run inside vm-shell: sudo usermod -aG docker \$(id -un)" >&2; exit 1; }
    # Sessions opened before the usermod keep their old groups; refresh
    # the ssh master and verify like a fresh session sees it.
    limactl shell --reconnect "$vm" -- bash -lc 'id -nG | grep -qw docker && echo "confirmed: new sessions see the docker group"' \
      || { echo "the group is set but a fresh session does not see it — try: limactl shell --reconnect $vm" >&2; exit 1; }
    # Seed real API keys into RAM tmpfs (/run/ai-gateway/secrets.env) and sync
    # per-project phantom tokens on every boot.
    just -f {{justfile()}} seed-secrets "$vm"
    just -f {{justfile()}} _gateway_sync "$vm"
    just -f {{justfile()}} _webui_sync "$vm"
    if ! limactl shell "$vm" -- test -d /mnt/ai-sandbox-repo 2>/dev/null; then
        echo "note: /mnt/ai-sandbox-repo (:ro) not active on VM '$vm' — re-run 'box vm-up' to apply it" >&2
    fi
    if [ "$vm" = "{{vm_name}}" ]; then
        echo "VM '$vm' up. Next: box build && box verify"
    else
        echo "VM '$vm' up. Next: box build $vm && box verify $vm"
    fi

# vm-stop [NAME] — stop the VM; nothing is deleted.
[group('vm')]
vm-stop name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    limactl stop "$vm"

# vm-shell [NAME] — interactive shell on the VM; never run agents there.
[group('vm')]
vm-shell name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    limactl shell "$vm"

# vm-rebuild [NAME] — delete + recreate the VM and rebuild images.
[group('vm')]
vm-rebuild name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    # Survivors: source + secrets template (Mac). Casualties: image cache,
    # per-flavor volumes, mirror cache. First pull after is full-size.
    limactl delete -f "$vm"
    just -f "{{justfile()}}" vm-up "$vm"
    just -f "{{justfile()}}" build "$vm"

# status [VM] [--sync] — health screen, host-file drift check/sync, and Time Machine exclusions.
[group('vm')]
[positional-arguments]
status *args:
    #!/bin/bash
    set -euo pipefail
    bash "{{repo_dir}}/scripts/status.sh" "{{vm_name}}" "{{repo_dir}}" "$@"

# ─── images ───────────────────────────────────────────────────────────────────

# build [VM] — build the five flavor images (intermediate stages untagged).
[group('images')]
build name=vm_name:
    just -f {{justfile()}} _bake default {{name}}

# internal: run docker buildx bake for a named group.

[private]
_bake group name:
    #!/bin/bash
    set -euo pipefail
    group="{{group}}"
    vm="{{name}}"
    [[ "$group" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid bake group '$group'" >&2; exit 1; }
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    # IMAGE_TAG flows into docker-bake.hcl via getenv() (see the hcl header)
    export IMAGE_TAG="$(date +%Y%m%d)"
    limactl shell "$vm" -- env IMAGE_TAG="$IMAGE_TAG" bash -lc '
      r="${1:-}"
      if [ -z "$r" ]; then
        if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
      fi
      cd "$r/images" && exec docker buildx bake -f docker-bake.hcl "$2"
    ' _ "{{repo_in_vm}}" "$group"

# bump-agents — refresh agent CLI pins, then rebuild only their tails.
[group('images')]
bump-agents:
    bash "{{repo_dir}}/scripts/bump.sh" --agents

# bump-all — refresh every toolchain/base pin, then `box build && box verify`.
[group('images')]
bump-all:
    bash "{{repo_dir}}/scripts/bump.sh" --all

# verify [VM] — smoke-test the VM, images, sandbox semantics, and five-flavor concurrency.
[group('images')]
verify name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    limactl shell "$vm" -- bash -lc '
      r="${1:-}"
      if [ -z "$r" ]; then
        if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
      fi
      exec bash "${r}/scripts/verify.sh"
    ' _ "{{repo_in_vm}}"

# ─── projects / sandboxes ─────────────────────────────────────────────────────

# ls [--stats] [VM] — tree of ~/ai-projects: projects, flavors, states, posture badges, optional stats.
[group('projects')]
[positional-arguments]
ls *args:
    #!/bin/bash
    set -euo pipefail
    bash "{{repo_dir}}/scripts/ls.sh" "{{vm_name}}" "{{webui_port}}" "{{repo_dir}}" "$@"

# new NAME — scaffold ~/ai-projects/NAME and ~/.config/ai-sandbox-projects/NAME.
[group('projects')]
new name:
    #!/bin/bash
    set -euo pipefail
    p="{{name}}"
    case "$p" in
        ''|*[!a-z0-9_-]*|[!a-z0-9]*)
            echo "project name '$p': start with a letter or digit; use lowercase letters, digits, - or _ (it is the compose project name)" >&2
            exit 1 ;;
        *-dsh|*-ch|*-pi|*-clean)
            suffix="${p##*-}"
            echo "project name '$p' ends in the reserved -$suffix flavor suffix — create the bare dir: box new ${p%-$suffix}, then: box up $p" >&2
            exit 1 ;;
    esac
    just -f {{justfile()}} _guard_live_repo "$p"
    d="$HOME/ai-projects/$p"
    cfg="{{cfg_root}}/$p"
    mkdir -p "$d"
    install -d -m 0700 "{{cfg_root}}" "$cfg"
    install -d -m 0755 "$cfg/shared"
    if [ -f "$d/.sandbox.env" ] && [ ! -f "$cfg/.sandbox.env" ]; then
        mv "$d/.sandbox.env" "$cfg/.sandbox.env"
        echo "migrated $d/.sandbox.env -> $cfg/.sandbox.env"
    fi
    if [ -f "$d/.ai.env" ] && [ ! -f "$cfg/.ai.env" ]; then
        mv "$d/.ai.env" "$cfg/.ai.env"
        echo "migrated $d/.ai.env -> $cfg/.ai.env"
    fi
    if [ ! -f "$cfg/.sandbox.env" ]; then
        cp "{{repo_dir}}/sandbox/sandbox.env.example" "$cfg/.sandbox.env"
        echo "created $cfg/.sandbox.env (flavor-agnostic — the flavor comes from the verb's project-name suffix)"
    else
        echo "$cfg/.sandbox.env exists — leaving existing settings alone"
    fi
    chmod 600 "$cfg/.sandbox.env"
    [ -f "$cfg/.ai.env" ] && chmod 600 "$cfg/.ai.env"
    # Ensure per-project phantom tokens + route toggles exist (append only missing keys).
    added_tok_hdr=0
    ensure_kv() {
        local key="$1" val="$2"
        if ! grep -q "^${key}=" "$cfg/.sandbox.env"; then
            if [ "$added_tok_hdr" = 0 ]; then
                printf '\n# Per-project gateway phantom tokens & route access (auto-synced to VM gateway)\n' >> "$cfg/.sandbox.env"
                added_tok_hdr=1
            fi
            printf '%s=%s\n' "$key" "$val" >> "$cfg/.sandbox.env"
        fi
    }
    ensure_kv SANDBOX_OPENCODE_TOKEN "oc_sk_$(openssl rand -hex 16)"
    ensure_kv SANDBOX_DEEPSEEK_TOKEN "sk-$(openssl rand -hex 16)"
    ensure_kv ALLOW_OPENCODE_GO 1
    ensure_kv ALLOW_DEEPSEEK 1
    # Sync tokens quietly if the default VM is already running.
    if [ "$(limactl list "{{vm_name}}" --format '{{"{{"}}.Status{{"}}"}}' 2>/dev/null || true)" = "Running" ]; then
        just -f {{justfile()}} _gateway_sync "{{vm_name}}"
    fi
    echo "enter with:   box up $p          (OpenCode TUI; then: box attach $p)"
    echo "web UI:       box up $p-dsh      (DeepSeek Harness; URL printed after start)"
    echo "web UI:       box up $p-ch       (OpenChamber, OpenCode engine; URL + password after start)"
    echo "agent TUI:    box up $p-pi       (Pi coding agent; run 'pi' inside)"
    echo "no agent:     box up $p-clean    (ai-whiteboard toolchains)"

# Long agent sessions: `just up` + `just attach` + tmux inside.

# shell [NAME|-flavor] [VM] — one-off session; refused if any container of that flavor is running.
[group('projects')]
shell name="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "{{name}}")"
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    running="$(just -f {{justfile()}} running_containers "$vm" "$p")"
    if [ -n "$running" ]; then
        if printf '%s' "$running" | grep -qx "$p-agent-1"; then
            echo "'$p' is already up — use: box attach $p  (a second container would put two inner dockerds on one store)" >&2
        else
            echo "a live box shell session for '$p' holds the inner docker store:" >&2
            printf '  %s\n' $running >&2
            echo "return to that session, or remove it first: limactl shell $vm -- docker rm -f <name>" >&2
        fi
        exit 1
    fi
    case "$p" in
      *-dsh)   base="${p%-dsh}" ;;
      *-ch)    base="${p%-ch}" ;;
      *-pi)    base="${p%-pi}" ;;
      *-clean) base="${p%-clean}" ;;
      *)       base="$p" ;;
    esac
    just -f {{justfile()}} _guard_live_repo "$base"
    just -f {{justfile()}} _snapshot "$base"
    just -f {{justfile()}} _gateway_sync "$vm"
    just -f {{justfile()}} compose "$vm" "$p" run --rm agent

# The -dsh suffix starts the DeepSeek Harness flavor and -ch the
# OpenChamber flavor; both print their Caddy URL after start (the dsh
# first-auth token and the chamber UI password live in the startup logs:
# `just logs <p>-dsh` / `just logs <p>-ch`). -pi starts the Pi
# coding-agent TUI flavor (like the bare OpenCode flavor, it prints no
# URL — run `pi` inside the sandbox). -clean starts
# ai-whiteboard. Refused while a live `shell` session of that flavor holds
# the store — its container shares the up sandbox's inner-docker-data, and
# two inner dockerds corrupt it.

# up [NAME|-flavor] [VM] — sandbox runs in the background; live context survives across days.
[group('projects')]
up name="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "{{name}}")"
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    running="$(just -f {{justfile()}} running_containers "$vm" "$p")"
    strays="$(printf '%s' "$running" | grep -vx "$p-agent-1" || true)"
    if [ -n "$strays" ]; then
        echo "a live box shell session for '$p' holds the inner docker store:" >&2
        printf '  %s\n' $strays >&2
        echo "remove it before starting the up sandbox: limactl shell $vm -- docker rm -f <name>" >&2
        exit 1
    fi
    case "$p" in
      *-dsh)   base="${p%-dsh}" ;;
      *-ch)    base="${p%-ch}" ;;
      *-pi)    base="${p%-pi}" ;;
      *-clean) base="${p%-clean}" ;;
      *)       base="$p" ;;
    esac
    just -f {{justfile()}} _guard_live_repo "$base"
    if ! printf '%s\n' "$running" | grep -qxF -- "$p-agent-1"; then
        just -f {{justfile()}} _snapshot "$base"
    fi
    just -f {{justfile()}} _gateway_sync "$vm"
    just -f {{justfile()}} compose "$vm" "$p" up -d
    case "$p" in
      *-dsh)
        just -f {{justfile()}} _webui_sync "$vm"
        echo "DSH web UI:  http://${p}.localhost:{{webui_port}}"
        echo "first auth:  box logs $p — open the /deepseek?token=… link it prints"
        ;;
      *-ch)
        just -f {{justfile()}} _webui_sync "$vm"
        echo "OpenChamber web UI:  http://${p}.localhost:{{webui_port}}"
        echo "UI password:         box logs $p — the launcher prints it on every boot"
        ;;
    esac

# attach [NAME|-flavor] [VM] — shell into a running sandbox; exit stops nothing.
[group('projects')]
attach name="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "{{name}}")"
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    just -f {{justfile()}} compose "$vm" "$p" exec agent bash

# The dsh and chamber web launchers print their URL/token/password here on
# every boot. REFUSED
# without an up'd container: a live `just shell` session's log is the
# raw TUI escape stream — it floods your terminal and can wedge the
# keyboard protocol (docs/FAQ.md).

# logs [NAME|-flavor] [VM] [-f] — print a running sandbox's log; -f follows.
[group('projects')]
logs name="" first="" second="":
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    raw_name="{{name}}"
    raw_first="{{first}}"
    raw_second="{{second}}"
    # `first`/`second` carry [VM] and [-f] in either order (just has no flags).
    vm="{{vm_name}}"
    follow=""
    if [ "$raw_name" = "-f" ] || [ "$raw_name" = "--follow" ]; then
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}")"
        follow="$raw_name"
        if [ -n "$raw_first" ]; then vm="$raw_first"; fi
        if [ -n "$raw_second" ]; then
            echo "unexpected argument '$raw_second' after VM '$raw_first'" >&2
            exit 1
        fi
    else
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "$raw_name")"
        case "$raw_first" in
            "")
                ;;
            -f|--follow)
                follow="$raw_first"
                if [ -n "$raw_second" ]; then vm="$raw_second"; fi
                ;;
            -*)
                echo "unknown flag '$raw_first' — want -f (or --follow) to stream, or nothing to print and exit" >&2
                exit 1
                ;;
            *)
                vm="$raw_first"
                follow="$raw_second"
                ;;
        esac
    fi
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    case "$follow" in
        ""|-f|--follow) ;;
        *) echo "unknown flag '$follow' — want -f (or --follow) to stream, or nothing to print and exit" >&2; exit 1 ;;
    esac
    running="$(just -f {{justfile()}} running_containers "$vm" "$p")"
    if ! printf '%s' "$running" | grep -qx "$p-agent-1"; then
        echo "no running sandbox '$p' — if you are in a box shell session, its log is the raw TUI escape stream (terminal-flooding; see docs/FAQ.md)" >&2
        exit 1
    fi
    # Default mirrors docker logs / kubectl logs: print the last 100
    # lines and exit. -f/--follow streams live instead; the compose
    # recipe remaps that follow's Ctrl+C exit (130) to 0 — see its
    # comment there.
    just -f {{justfile()}} compose "$vm" "$p" logs --tail 100 $follow agent

# open [NAME|-dsh|-ch] [--print] [VM] — open -dsh/-ch Web UI in macOS browser (auto-auths or copies password).
[group('projects')]
[positional-arguments]
open *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/open.sh" "{{vm_name}}" "{{webui_port}}" "{{repo_dir}}" "$@"

# clean [NAME|-flavor] [VM] — compose down for this flavor (containers, network, relays); volumes kept.
[group('projects')]
clean name="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "{{name}}")"
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    just -f {{justfile()}} sweep_relays "$vm" "$p"
    just -f {{justfile()}} compose "$vm" "$p" down
    case "$p" in
      *-dsh|*-ch) just -f {{justfile()}} _webui_sync "$vm" ;;
    esac
    case "$p" in
      *-dsh)   base="${p%-dsh}" ;;
      *-ch)    base="${p%-ch}" ;;
      *-pi)    base="${p%-pi}" ;;
      *-clean) base="${p%-clean}" ;;
      *)       base="$p" ;;
    esac
    if [ -n "$(find "{{cfg_root}}/$base/shared" -mindepth 1 -maxdepth 1 ! -name '.*' 2>/dev/null | head -1 || true)" ]; then
        echo "note: shared files remain in /mnt/shared-ro for '$base' — clear with: box unshare $base"
    fi

# purge [NAME|-flavor] [VM] — tier-2 reset for this flavor: wipe its volumes; prompts y/N.
[group('projects')]
purge name="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "{{name}}")"
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    read -r -p "wipe volumes for '$p' (inner images, caches, agent state)? [y/N] " a
    [ "$a" = "y" ] || exit 0
    just -f {{justfile()}} sweep_relays "$vm" "$p"
    just -f {{justfile()}} compose "$vm" "$p" down -v
    case "$p" in
      *-dsh|*-ch) just -f {{justfile()}} _webui_sync "$vm" ;;
    esac
    case "$p" in
      *-dsh)   base="${p%-dsh}" ;;
      *-ch)    base="${p%-ch}" ;;
      *-pi)    base="${p%-pi}" ;;
      *-clean) base="${p%-clean}" ;;
      *)       base="$p" ;;
    esac
    if [ -n "$(find "{{cfg_root}}/$base/shared" -mindepth 1 -maxdepth 1 ! -name '.*' 2>/dev/null | head -1 || true)" ]; then
        echo "note: shared files remain in /mnt/shared-ro for '$base' — clear with: box unshare $base"
    fi

# snapshot [NAME] [LABEL] — take a manual APFS CoW checkpoint (safe while running).
[group('projects')]
[positional-arguments]
snapshot *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/snapshot.sh" "$@"

# rollback [NAME] [--diff <snap> | <snap> [--path <rel>]] [VM] — list, diff, or restore APFS snapshots.
[group('projects')]
[positional-arguments]
rollback *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/rollback.sh" "{{vm_name}}" "{{repo_dir}}" "$@"

# activate [VM] — the whole idle-morning ritual as one command: `new` a
# burner sandbox, run the dad-joke curl inside it (scripts/go-keepalive.sh
# — opens/refreshes the plan's 5-hour rolling window), exit, purge the
# volumes, rm -rf the burner dir. No typing, no prompts, no residue; the
# scripted session is TTY-less (-T), so cron/launchd works too. The fixed
# burner name `go-keepalive` is owned by this recipe — a run killed
# midway is healed by the next one; never put real work there.

# activate [VM] — keepalive ping for the OpenCode Go 5h rolling window.
[group('projects')]
activate vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{vm}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    name="go-keepalive"
    d="$HOME/ai-projects/$name"   # the burner dir — ../go-keepalive when
                                  # the repo sits at ~/ai-projects/ai-sandbox
    # 1. just new — scaffold the burner (idempotent: writes .sandbox.env
    #    only once; an existing checkout is left alone).
    just -f {{justfile()}} new "$name"
    # 2. just shell, minus the keyboard: the one-liner rides the project
    #    mount (the file cp'd below is /workspace/go-keepalive.sh inside
    #    the sandbox); `run --rm` = the shell recipe's fresh-container,
    #    removed-at-exit semantics; -T = nothing needs a TTY. A failed
    #    ping must still reach the cleanup below, so capture, don't abort.
    cp "{{repo_dir}}/scripts/go-keepalive.sh" "$d/go-keepalive.sh"
    rc=0
    just -f {{justfile()}} compose "$vm" "$name" run --rm -T agent bash /workspace/go-keepalive.sh || rc=$?
    # 3. exit the shell (implicit: the script ends, --rm reaps the
    #    container), then the purge half: `down -v` = just purge minus the
    #    y/N prompt (this project is seconds old), and rm -rf the burner
    #    dir. Unconditional — a failed or killed run leaves nothing
    #    behind, and the fixed name self-heals any residue it finds.
    just -f {{justfile()}} compose "$vm" "$name" down -v || true
    rm -rf "$d" "{{cfg_root}}/$name"
    just -f {{justfile()}} _gateway_sync "$vm"
    [ "$rc" -eq 0 ] || { echo "activation failed (hints above); burner '$name' swept anyway" >&2; exit "$rc"; }
    echo "opencode go window activated on '$vm' — burner '$name' swept."

# ─── reach sandbox ports from the Mac (opt-in window / ad-hoc relay) ──────────
# Two paths, mirroring the ecosystems' own split:
#   declarative: SANDBOX_PORTS=1 + a PORT_BASE window in .sandbox.env —
#                published on every `just up`, identity mapping
#                (sandbox port N → Mac localhost:N).
#   imperative:  just expose — one port, one command, ephemeral relay.
#   just expose test 3000             Mac localhost:3000 → test :3000
#   just expose test-dsh 3001:3000    Mac localhost:3001 → test-dsh :3000
#   just expose test                  discovery: listeners + relay status

# The relay joins the project's compose network and targets the compose
# service name (`agent`), so a sandbox recreate (new IP) is absorbed
# automatically via DNS — no re-expose needed. Works for up'd sandboxes
# AND live `just shell` sessions. Conflict on a taken VM port → the
# error suggests another Mac-side number.

# expose [NAME|-flavor] [HOST[:CONTAINER]] [VM] — forward one sandbox port to macOS localhost.
[group('projects')]
expose name="" spec="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    raw_name="{{name}}"
    raw_spec="{{spec}}"
    vm="{{vm}}"
    if printf '%s' "$raw_name" | grep -qE '^[0-9]+(:[0-9]+)?$'; then
        if [ -n "$raw_spec" ]; then
            [ "$vm" = "{{vm_name}}" ] \
              || { echo "unexpected argument '$vm' after VM '$raw_spec'" >&2; exit 1; }
            vm="$raw_spec"
        fi
        spec="$raw_name"
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}")"
    else
        spec="$raw_spec"
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "$raw_name")"
    fi
    # With no port spec, the first optional slot is the VM name.
    case "$spec" in
        "") ;;
        [0-9]*|*:*)
            printf '%s' "$spec" | grep -qE '^[0-9]+(:[0-9]+)?$' \
              || { echo "bad spec '$spec' — want [HOST[:CONTAINER]], e.g. 3000 or 3001:3000" >&2; exit 1; } ;;
        *)
            [ "$vm" = "{{vm_name}}" ] \
              || { echo "unexpected argument '$vm' after VM '$spec'" >&2; exit 1; }
            vm="$spec"; spec="" ;;
    esac
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    if [ -z "$spec" ]; then
        # discovery: what is listening inside the sandbox + relay status
        limactl shell "$vm" -- bash -lc '
          p="$1"
          cid="$(docker ps -q --filter "label=com.docker.compose.project=$p" | head -1)"
          if [ -z "$cid" ]; then
            echo "no running sandbox for $p (try: box up $p or a live box shell)" >&2
            exit 1
          fi
          echo "== listeners inside $p =="
          (
            if docker exec "$cid" ss -ltnH >/dev/null 2>&1; then
              docker exec "$cid" ss -ltnH | awk "{print \$4}" | sed "s/.*://" | sort -un
            else
              docker exec "$cid" cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | while read -r _ l _ st _; do
                [ "$st" = "0A" ] && printf "%d\n" "0x${l##*:}"
              done | sort -un
            fi
          ) | sed "/^$/d" | while read -r port; do
            echo "  :$port    →    box expose $p $port"
          done
          echo
          echo "== relays for $p =="
          if [ -n "$(docker ps -q --filter "label=ai-sandbox.relay=$p")" ]; then
            docker ps --filter "label=ai-sandbox.relay=$p" --format "{{"{{"}}.Names{{"}}"}}  →  {{"{{"}}.Label \"ai-sandbox.target\"{{"}}"}}"
          else
            echo "  (none)"
          fi
        ' _ "$p"
        exit 0
    fi
    limactl shell "$vm" -- bash -lc '
      set -e
      p="$1"
      spec="$2"
      # docker -p order: HOST (the Mac-side number) then CONTAINER (the
      # sandbox-side port). The operators differ on purpose: ## strips the
      # shortest PREFIX matching "*:"; %% strips the longest SUFFIX
      # matching ":*". Swapping them breaks remaps silently (a *: suffix
      # never ends a host:port string).
      target="${spec##*:}"
      host="${spec%%:*}"
      cid="$(docker ps -q --filter "label=com.docker.compose.project=$p" | head -1)"
      if [ -z "$cid" ]; then
        echo "no running sandbox $p to relay from (try: box up $p or a live box shell)" >&2
        exit 1
      fi
      docker rm -f "$p-expose-$host" >/dev/null 2>&1 || true
      if ! docker run -d --rm --name "$p-expose-$host" \
           --network "${p}_default" \
           -p "127.0.0.1:$host:$host" \
           --label "ai-sandbox.relay=$p" \
           --label "ai-sandbox.target=agent:$target" \
           alpine/socat "tcp-listen:$host,fork,reuseaddr" "tcp:agent:$target" >/dev/null; then
        echo "could not claim VM port $host (a window or another relay holds it?)" >&2
        echo "note: the VM gateway :4000, web UI proxy :{{webui_port}}, and mirror :5000 are reserved — cannot be exposed" >&2
        echo "try another Mac-side number:  box expose $p ALT:$target" >&2
        exit 1
      fi
      echo "exposed: Mac localhost:$host → $p:$target"
    ' _ "$p" "$spec"

# `just unexpose --all [VM]` takes the VM in the optional slot.
# No y/N on --all: relays carry no data (re-running `expose` restores).
# Three widening scopes:
#   just unexpose test 3001     the :3001 claim
#   just unexpose test          every relay of that flavor
#   just unexpose --all         every relay on the VM ("start clean")

# unexpose [NAME|-flavor] [HOST[:CONTAINER]] [VM] — release relays; `--all` = every relay on the VM.
[group('projects')]
unexpose name="" spec="" vm=vm_name:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    p="{{name}}"
    spec="{{spec}}"
    vm="{{vm}}"
    if [ "$p" != "--all" ] && [ "$spec" = "--all" ]; then
        echo "--all replaces the project name, not the spec: box unexpose --all [VM]" >&2
        exit 1
    fi
    if [ "$p" = "--all" ]; then
        if [ -n "$spec" ]; then
            [ "$vm" = "{{vm_name}}" ] \
              || { echo "unexpected argument '$vm' after VM '$spec'" >&2; exit 1; }
            vm="$spec"
        fi
        [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
        limactl shell "$vm" -- bash -lc '
          ids="$(docker ps -aq --filter label=ai-sandbox.relay)"
          if [ -z "$ids" ]; then
            echo "0 relays exposed — already clean"
            exit 0
          fi
          docker ps -a --filter label=ai-sandbox.relay --format "{{"{{"}}.Names{{"}}"}}  →  {{"{{"}}.Label \"ai-sandbox.target\"{{"}}"}}"
          docker rm -f $ids >/dev/null
          echo "released $(echo "$ids" | wc -l | tr -d " ") relay(s) — the VM is clean"
        '
        exit 0
    fi
    if printf '%s' "$p" | grep -qE '^[0-9]+(:[0-9]+)?$'; then
        if [ -n "$spec" ]; then
            [ "$vm" = "{{vm_name}}" ] \
              || { echo "unexpected argument '$vm' after VM '$spec'" >&2; exit 1; }
            vm="$spec"
        fi
        spec="$p"
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}")"
    else
        p="$(bash "{{repo_dir}}/scripts/resolve-project.sh" --allow-flavor --repo-dir "{{repo_dir}}" "$p")"
    fi
    # With no port spec, the first optional slot is the VM name.
    case "$spec" in
        "") ;;
        [0-9]*|*:*)
            printf '%s' "$spec" | grep -qE '^[0-9]+(:[0-9]+)?$' \
              || { echo "bad spec '$spec' — want [HOST[:CONTAINER]], e.g. 3001 or 3001:3000" >&2; exit 1; } ;;
        *)
            [ "$vm" = "{{vm_name}}" ] \
              || { echo "unexpected argument '$vm' after VM '$spec'" >&2; exit 1; }
            vm="$spec"; spec="" ;;
    esac
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    key="$spec"
    case "$key" in *:*) key="${key%%:*}" ;; esac
    if [ -z "$key" ]; then
        limactl shell "$vm" -- bash -lc '
          p="$1"
          ids="$(docker ps -aq --filter "label=ai-sandbox.relay=$p")"
          if [ -z "$ids" ]; then
            echo "no relays for $p"
            exit 0
          fi
          docker ps -a --filter "label=ai-sandbox.relay=$p" --format "{{"{{"}}.Names{{"}}"}}  →  {{"{{"}}.Label \"ai-sandbox.target\"{{"}}"}}"
          docker rm -f $ids >/dev/null
          echo "released all relays for $p"
        ' _ "$p"
    else
        # Existence decides the message — never docker rm's exit status
        # (docker 29's `rm -f` is idempotent: a missing container still
        # "succeeds", which used to print a false "released").
        limactl shell "$vm" -- bash -lc '
          p="$1"; key="$2"
          if docker ps -aq --filter "name=^${p}-expose-${key}$" | grep -q .; then
            docker rm -f "${p}-expose-${key}" >/dev/null
            echo "released $p claim on :$key"
          else
            echo "no relay: ${p}-expose-${key}"
          fi
        ' _ "$p" "$key"
    fi

# share [NAME] [-r] [PATH] | --clip — share host files, dirs, or clipboard images read-only into /mnt/shared-ro.
[group('projects')]
[positional-arguments]
share *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/share.sh" "$@"

# unshare [NAME] [ITEM] | --clip [--all] | --all — remove ephemerally shared host files from /mnt/shared-ro.
[group('projects')]
[positional-arguments]
unshare *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/unshare.sh" "$@"

# ─── web flavors (+ pi) ────────────────────────────────────────────────────────
# The dsh and ch flavors are suffixes, not verb families: `just up
# <p>-dsh` / `just up <p>-ch`, `just clean <p>-ch`, `just logs
# <p>-dsh` (first-auth token) / `just logs <p>-ch` (UI password),
# `just purge <p>-dsh`, `just expose <p>-ch HOST[:PORT]`.
# Where do you find the web URLs? `just ls` shows them per project
# (`http://<proj>-dsh.localhost:4080` / `http://<proj>-ch.localhost:4080`),
# and `up` / `logs` print them too.
# The pi flavor follows the same suffix model but is a TUI (like the
# bare opencode flavor): `just up <p>-pi`, then run `pi` inside; no URL,
# no password, nothing to print after start.

# ─── secrets / gateway ────────────────────────────────────────────────────────

# audit [NAME|.] [-f] [-n N] [--denied] [--notify] [--summary] [--raw] — inspect or stream gateway audit logs.
[group('secrets')]
[positional-arguments]
audit *args:
    #!/bin/bash
    set -euo pipefail
    export BOX_CALLER_PWD="${BOX_CALLER_PWD:-{{invocation_directory()}}}"
    bash "{{repo_dir}}/scripts/audit.sh" "{{vm_name}}" "$@"

# seed-secrets [VM] — stream ~/.ai-secrets/ai-gateway.env into VM RAM (/run) and restart the gateway.
[group('secrets')]
seed-secrets name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    SRC="$HOME/.ai-secrets/ai-gateway.env"
    if [ ! -f "$SRC" ]; then
        echo "[seed-secrets] no $SRC — seeding empty RAM secrets (gateway routes will return 401 until created)" >&2
        limactl shell "$vm" -- sudo bash -lc '
          r="${1:-}"
          if [ -z "$r" ]; then
            if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
          fi
          exec bash "${r}/scripts/seed-secrets.sh"
        ' _ "{{repo_in_vm}}" < /dev/null
        exit 0
    fi
    perm="$(stat -f '%Lp' "$SRC" 2>/dev/null || true)"
    if [ "$perm" != "600" ]; then
        echo "[seed-secrets] WARNING: $SRC is mode ${perm:-unknown} (wanted 600) — run: chmod 600 ~/.ai-secrets/ai-gateway.env" >&2
    fi
    limactl shell "$vm" -- sudo bash -lc '
      r="${1:-}"
      if [ -z "$r" ]; then
        if [ -d /mnt/ai-sandbox-repo ]; then r="/mnt/ai-sandbox-repo"; else r="/mnt/projects/ai-sandbox"; fi
      fi
      exec bash "${r}/scripts/seed-secrets.sh"
    ' _ "{{repo_in_vm}}" < "$SRC"

# gateway-reload [NAME] — copy Caddyfile to VM, validate, gracefully reload gateway & sync tokens.
[group('secrets')]
gateway-reload name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    # Run after editing routes (adding a third-party provider, etc.).
    # The file travels over SSH (limactl copy), NOT through the virtiofs
    # mount: the guest's page cache can serve stale content for a
    # recently-edited host file; a reload must install exactly what is
    # on the Mac's disk.
    limactl copy "{{repo_dir}}/gateway/Caddyfile" "$vm:/tmp/ai-gateway-Caddyfile"
    limactl copy "{{repo_dir}}/gateway/tokens.placeholder.caddy" "$vm:/tmp/ai-gateway-tokens.placeholder.caddy"
    limactl copy "{{repo_dir}}/gateway/webui.Caddyfile" "$vm:/tmp/ai-webui-Caddyfile"
    limactl shell "$vm" -- sudo bash -lc '
      set -euo pipefail
      install -d -m 0750 /etc/ai-gateway
      install -d -m 0700 /run/ai-gateway
      install -d -m 0755 /etc/ai-webui /run/ai-webui
      install -m 0644 /tmp/ai-gateway-Caddyfile /etc/ai-gateway/Caddyfile
      install -m 0600 /tmp/ai-gateway-tokens.placeholder.caddy /etc/ai-gateway/tokens.placeholder.caddy
      install -m 0644 /tmp/ai-webui-Caddyfile /etc/ai-webui/Caddyfile
      rm -f /tmp/ai-gateway-Caddyfile /tmp/ai-gateway-tokens.placeholder.caddy /tmp/ai-webui-Caddyfile
      [ -f /run/ai-gateway/tokens.caddy ] || install -m 0600 /etc/ai-gateway/tokens.placeholder.caddy /run/ai-gateway/tokens.caddy
      [ -f /run/ai-gateway/secrets.env ] || install -m 0600 /dev/null /run/ai-gateway/secrets.env
      # Refresh docker0'"'"'s address for the {$DOCKER_GATEWAY} bind in case
      # the daemon re-allocated the bridge subnet since provisioning.
      gw="$(ip -4 addr show dev docker0 | grep -o "inet [0-9.]*" | head -1 | cut -d " " -f2)"
      [ -n "$gw" ] || { echo "docker0 has no IPv4 — is the daemon up?" >&2; exit 1; }
      printf "DOCKER_GATEWAY=%s\n" "$gw" > /etc/ai-gateway/bridge.env
      set -a; . /etc/ai-gateway/bridge.env; set +a
      /usr/local/bin/caddy validate --config /etc/ai-gateway/Caddyfile --adapter caddyfile
      if systemctl is-active --quiet ai-gateway; then
        if ! /usr/local/bin/caddy reload --address unix//var/lib/caddy/admin.sock --config /etc/ai-gateway/Caddyfile --adapter caddyfile >/dev/null 2>&1; then
          echo "[gateway-reload] WARNING: graceful reload via admin socket failed; falling back to systemctl restart" >&2
          systemctl restart ai-gateway
        fi
      else
        systemctl restart ai-gateway
      fi
    '
    just -f {{justfile()}} _gateway_sync "$vm"
    just -f {{justfile()}} _webui_sync "$vm"

# ─── last resort ──────────────────────────────────────────────────────────────

# nuke [NAME] — delete the VM entirely (tier-3 reset); source + secrets survive on the Mac.
[group('vm')]
nuke name=vm_name:
    #!/bin/bash
    set -euo pipefail
    vm="{{name}}"
    [[ "$vm" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "invalid VM name '$vm'" >&2; exit 1; }
    read -r -p "DELETE VM '$vm' (all volumes/caches/images die; rebuild = vm-rebuild)? [y/N] " a
    [ "$a" = "y" ] || exit 0
    limactl delete -f "$vm"
    echo "gone. recreate with: box vm-up $vm && box build $vm"
