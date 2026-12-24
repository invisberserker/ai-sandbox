# Command reference

`box --list` prints the grouped CLI menu (`just --list` inside the repo shows
raw Justfile recipes); this page covers arguments, defaults, and verb choices.
Every command runs **on the Mac** and wraps the two-hop path (limactl → docker
inside the VM). Install `bin/box` to `~/.dev/box` per
[HOST-SETUP.md](HOST-SETUP.md) (or run `just <cmd>` from `~/oss/ai-sandbox`).

Every VM-touching command accepts `[vm]` as its trailing argument, falling
back to `$VM_NAME` (shell or `.just.env`), then `ai-box`. Creation-time VM
sizing/user overrides live in `.lima.env` (`.lima.env.example`). The live
control repo lives outside `~/ai-projects` (recommended: `~/oss/ai-sandbox`).

## VM lifecycle

| Command | What it does |
| --- | --- |
| `box vm-up [vm]` | Create and provision the VM from `vm/ai-box.yaml` (~5 min first run), or start an existing one. Prompts to migrate older Lima mounts, verifies VM `docker` group membership, streams `~/.ai-secrets` into VM RAM, and syncs phantom tokens. |
| `box vm-stop [vm]` | Stop the VM. Nothing is deleted. |
| `box vm-shell [vm]` | Interactive shell ON the VM (logs, docker, mirror). Never run agents here ([SECURITY.md](SECURITY.md)). |
| `box status [vm] [--sync]` | Health screen: Lima state, kernel holds, docker/sysbox versions, VM disk, local images, sha256 drift checks for installed Mac host copies (`--sync` diffs & prompts to update), and Time Machine exclusion checks for `~/.lima` and `~/.ai-snapshots`. |
| `box vm-rebuild [vm]` | Delete + recreate the VM and rebuild images immediately (**no prompt**). Mac source, `~/.config/ai-sandbox-projects`, `~/.ai-snapshots`, and `~/.ai-secrets` survive. |
| `box nuke [vm]` | Delete the VM (prompts `y/N`). Recreate with `box vm-up <vm> && box build <vm>`. |

## Images

| Command | What it does |
| --- | --- |
| `box build [vm]` | Build the five flavor images (`ai-whiteboard`, `ai-opencode`, `ai-deepseek`, `ai-chamber`, `ai-pi`), tagging `:latest` and `:YYYYMMDD` (pin per project with `IMAGE_TAG=YYYYMMDD`). |
| `box bump-agents` | Refresh the four agent CLI pins in `images/docker-bake.hcl`; follow with `box build`. |
| `box bump-all` | Refresh all toolchain and Ubuntu base digest pins; follow with `box build && box verify`. |
| `box verify [vm]` | Run VM, image, gateway, sysbox, MNT_LOCKED mask, and five-flavor concurrency smoke tests. |

## Projects

Every project requires a one-time `box new <name>` (creates
`~/.config/ai-sandbox-projects/<name>/.sandbox.env` outside writable
`/workspace`). Flavors are per-invocation suffixes sharing `~/ai-projects/<name>`
as disjoint compose projects: `-oc` (OpenCode TUI), `-dsh` (DeepSeek
Harness Web UI), `-ch` (OpenChamber Web UI), `-pi` (Pi TUI), `-clean`
(agent-free whiteboard).

**CWD inference & flavor resolution:** Inside `~/ai-projects/<name>/…`,
project verbs infer `<name>` automatically; you can also pass just a flavor
suffix (`box up -ch`, `box attach -oc`, `box logs -dsh -f`), or `.` for
`box audit .`. An explicit `<name>` overrides CWD; the live control repo is
never inferred. When no flavor suffix is given:
- **`up` / `shell`** use `DEFAULT_FLAVOR` (per-project in `.sandbox.env` →
  `$DEFAULT_FLAVOR` / `.just.env` → `oc`).
- **`attach` / `logs` / `expose` / `unexpose`** (and `open` for `-dsh`/`-ch`)
  **auto-select** if exactly one flavor is running, or list the running
  targets if multiple are up.
- **`clean`** auto-selects when a single flavor exists and is running, and
  requires an explicit flavor suffix (`-oc`, `-dsh`, `-ch`, `-pi`, `-clean`)
  whenever more than one flavor exists (or none is running).
- **`purge`** always requires an explicit flavor suffix (`-oc`, `-dsh`,
  `-ch`, `-pi`, `-clean`).

| Command | What it does |
| --- | --- |
| `box ls [--stats] [vm]` | Tree of `~/ai-projects`: non-default posture badges (`[default:… git-push ports:… tag:… no-opencode-go no-deepseek hooks-rw unmasked]`, wrapped under the project when they exceed terminal width), used flavors shown explicitly (`opencode`, `deepseek`, `chamber`, `pi`, `clean`; `● up`, `◐ shell`, `○ stopped`), Web UI URLs, relays, shared items, legacy/stale configs. `--stats` adds live CPU/RAM, volume sizes, and VM disk in one roundtrip. |
| `box new <name>` | Scaffold `~/ai-projects/<name>` and `~/.config/ai-sandbox-projects/<name>/.sandbox.env` (migrates legacy in-workspace `.sandbox.env`/`.ai.env` and generates per-project phantom tokens). |
| `box shell [name\|-flavor] [vm]` | One-off ephemeral container (removed at exit; volumes persist). Uses `DEFAULT_FLAVOR` when flavor is omitted. Takes an auto APFS snapshot first (`SANDBOX_SNAPSHOT=0` opts out). Refused while any container of that flavor holds `inner-docker-data`. |
| `box up [name\|-flavor] [vm]` | Start persistent background sandbox (live TUI, tmux, dev servers survive across days). Uses `DEFAULT_FLAVOR` when flavor is omitted; takes an auto APFS snapshot when starting fresh; syncs Caddy routes for `-dsh`/`-ch`. |
| `box attach [name\|-flavor] [vm]` | Enter a bash shell inside a running sandbox; exiting leaves the sandbox running. Bare `<name>` or CWD auto-selects when one flavor is running. |
| `box open [name\|-dsh\|-ch] [--print] [vm]` | Open the clean `.localhost` Web UI URL for `-dsh` or `-ch` in your macOS browser, and copy the `-dsh` first-auth `/?token=…` URL or `-ch` boot UI password via `pbcopy`. With bare `<name>` or CWD, auto-selects if one web flavor is running. |
| `box logs [name\|-flavor] [vm] [-f]` | Print last 100 lines of a running (`up`) sandbox's log, or `-f`/`--follow` live (bare `<name>`/CWD auto-selects sole running flavor). Refused on `shell` sessions whose log is the raw TUI escape stream ([FAQ](FAQ.md)). |
| `box clean [name\|-flavor] [vm]` | Stop and remove containers, network, and expose relays for one flavor; volumes persist. Bare `<name>`/CWD auto-selects when only one flavor exists and is running, and requires an explicit flavor when >1 flavor exists. |
| `box purge <name-flavor\|-flavor> [vm]` | Prompts `y/N`, then deletes that explicit flavor's volumes (`inner-docker-data`, caches, `dsh-home`/`pi-home`). Refuses bare `<name>`/CWD and lists existing flavor volumes. Source on Mac untouched. |
| `box share [name] [-r] [path] \| --clip` | Stage a host file, directory (`-r`), or macOS clipboard image (`--clip`) read-only at `/mnt/shared-ro` (live). `--clip` saves `clip-<ts>.png`, prunes to `SANDBOX_CLIP_KEEP` (default `5`), and copies the container path back to your clipboard. No path = list shared items. |
| `box unshare [name] [item] \| --clip [--all] \| --all` | Remove one item, all items of a project, clipboard drops only (`--clip` / `--clip --all`), or every shared item across all projects (`--all`). |
| `box snapshot [name] [label]` | Take an instant 0-byte APFS CoW checkpoint (`<ts>-<label>`, default `manual`) under `~/.ai-snapshots/<name>/`. Safe while running; never pruned by auto retention. |
| `box rollback [name] [--diff <snap> \| <snap> [--path <rel>]] [vm]` | List snapshots, preview changes with `--diff` (excludes `.git` unless `--include-git`), restore one path with `--path`, or full-restore (refuses while running; backs up to `pre-rollback-*`). |
| `box expose [name\|-flavor] [HOST[:CONTAINER]] [vm]` | Forward one sandbox port to `127.0.0.1` (`HOST:CONTAINER` order; no spec lists listeners & relays). Gateway `:4000`, Web UI `:4080`, and mirror `:5000` are reserved. |
| `box unexpose [name\|-flavor] [HOST[:CONTAINER]] [vm]` | Release one relay (`3001`), all relays of a flavor (`test`), or every relay on the VM (`box unexpose --all [vm]`). |
| `box activate [vm]` | Unattended OpenCode Go keepalive: scaffolds burner `go-keepalive`, runs `scripts/go-keepalive.sh` in a one-off container, and purges/sweeps everything afterwards. |

## Secrets & gateway

| Command | What it does |
| --- | --- |
| `box seed-secrets [vm]` | Stream `~/.ai-secrets/ai-gateway.env` into VM RAM (`/run/ai-gateway/secrets.env`) and restart the gateway. Run after editing **keys**. |
| `box gateway-reload [vm]` | Copy `gateway/Caddyfile`, placeholder, and `gateway/webui.Caddyfile` to VM, validate, gracefully reload Caddy, and sync phantom tokens & Web UI routes. Run after editing **routes**. |
| `box audit [proj\|.] [-f] [-n N] [--denied] [--notify] [--summary] [--raw] [--vm vm]` | Inspect or stream `/var/log/ai-gateway/access.log`. `.` resolves from CWD; `-f --notify` triggers macOS notifications on `401`/`403`/denied; `--summary` tabulates counts, req/h, `p50`/`p95` latency, and bytes. |

Per-project phantom tokens and `ALLOW_OPENCODE_GO` / `ALLOW_DEEPSEEK` toggles
in `.sandbox.env` auto-sync gracefully over Caddy's admin socket on `vm-up`,
`new`, `up`, `shell`, `activate`, and `gateway-reload`.

## More than one VM

```bash
box vm-up scratch-box && box build scratch-box
box new tryout && box shell tryout scratch-box
box nuke scratch-box          # deletes ONLY this VM
```

Both VMs share `~/ai-projects` with independent images and volumes; pass
`WEBUI_PORT=4081` if running Web UIs in parallel VMs. For a permanent custom
name, set `VM_NAME=my-box` in `.just.env` (template: `.just.env.example`).

## Picking the right verb

- **`up` + `attach` vs `shell`**: `up` keeps the sandbox running across days
  (live TUI, `tmux`, dev servers); `shell` is a one-off fresh container for a
  closed project (refused if that flavor is already `up` to protect
  `inner-docker-data`).
- **`clean` vs `purge` vs `vm-rebuild`/`nuke`**: ephemerality ladder —
  `clean` resets the container OS, `purge` wipes one flavor's volumes,
  `vm-rebuild`/`nuke` wipes the VM.
- **Ports window vs `box expose`**: use `SANDBOX_PORTS=1` + `PORT_BASE..`
  (or `DSH_PORT_BASE` / `CHAMBER_PORT_BASE`) in `.sandbox.env` for fixed
  dev ranges on `up`; use `box expose` for ad-hoc ports on `up` or `shell`.
- **`bump-agents` vs `bump-all`**: weekly CLI updates vs monthly toolchains
  + Ubuntu base digest; restart running sandboxes (`clean` + `up`) after
  `box build` to pick up `:latest`.

First-time setup: [BOOTSTRAP.md](BOOTSTRAP.md).
