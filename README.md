# ai-sandbox

Ephemeral, disposable coding environments for AI agents — one clean Lima VM
on your Mac, Docker inside it, and per-flavor sysbox containers where
agents run wild without touching anything that matters.

```
┌─ macOS (Apple Silicon) ─────────────────────────────────────────────────────┐
│  ~/ai-projects/<proj>   ~/.config/ai-sandbox-projects   ~/oss/ai-sandbox    │
│      │ source of truth       │ .sandbox.env/.ai.env/shared   │ control repo │
│      │ virtiofs (rw)         │ virtiofs (ro)                 │ virtiofs (ro)│
│  ┌───▼───────────────────────▼───────────────────────────────▼──────────┐   │
│  │ Lima VM "ai-box"  (vz, Ubuntu 24.04; ~/.ai-secrets streamed to RAM)  │   │
│  │   outer dockerd ─ mirror :5000 ─ gateway :4000 ─ Web UI proxy :4080  │   │
│  │        │ runtime: sysbox-runc (rootless user-ns)                     │   │
│  │   ┌────┴──────────┐  ┌───────────────┐  ┌───────────────┐            │   │
│  │   │ sandbox proj-a │  │ sandbox proj-b│  │ sandbox ...   │            │   │
│  │   │ inner dockerd  │  │ inner dockerd │  │               │            │   │
│  │   │ agent flavors  │  │ agent flavors │  │               │            │   │
│  │   │ phantom tokens │  │               │  │               │            │   │
│  │   └───────────────┘  └───────────────┘  └───────────────┘            │   │
│  └──────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
```

## Why this shape

- **One VM, many containers** — containers share one kernel, one RAM pool,
  and one image cache; N VMs fragment memory and duplicate everything.
- **Agents in sysbox containers, never on the VM** — each sandbox is a
  rootless user-namespace "system container": real root *inside* (apt
  install works) with a private inner dockerd and network namespace, mapped
  to an unprivileged UID on the VM. No `privileged: true` anywhere.
- **Ephemeral by tier** — fresh container OS every `box shell`; source,
  build caches, and inner images persist in per-flavor volumes; the VM is
  reproducible from one YAML.
- **Keys never enter a sandbox** — sandboxes hold per-project phantom tokens;
  real keys stay on macOS and stream into VM RAM at boot. Caddy enforces
  inference-only L7 paths, injects the real key in transit, and logs
  scrubbed JSON audit entries.
- **Update-friendly** — image layers are ordered by churn so weekly agent
  CLI bumps rebuild in minutes (`box bump-agents && box build`).

Full rationale, trade-offs and the alternatives that were rejected
(Docker `sbx`, DinD sidecars on the host daemon, per-project VMs):
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Flavors

Five image flavors, **identical toolchains** (node/typescript, rust,
python, go + the usual utils: jq, tmux, ripgrep, fd, fzf, bat, git, inner
docker) — four carry an agent stack, one carries none:

| Flavor | Suffix | Agent | Default provider (via gateway) |
| --- | --- | --- | --- |
| `ai-opencode` | `-oc` | OpenCode TUI | DeepSeek official (baked default); OpenCode Go available |
| `ai-deepseek` | `-dsh` | DeepSeek Harness (dsh) web UI | DeepSeek official API; OpenCode Go available (catalog route) |
| `ai-chamber` | `-ch` | OpenChamber web workspace (bundles the OpenCode engine) | DeepSeek official (same baked config as `ai-opencode`); OpenCode Go available |
| `ai-pi` | `-pi` | Pi coding agent TUI | DeepSeek official (baked default); OpenCode Go available |
| `ai-whiteboard` | `-clean` | — none — | any, ad-hoc (npx/uv/curl whatever the task needs) |

All four agent flavors route both DeepSeek official (`/deepseek`) and
OpenCode Go (`/opencode-go`) through the VM gateway with phantom tokens
and telemetry disabled by posture (see [AGENT-CONFIG.md](docs/AGENT-CONFIG.md)
for per-CLI wiring, third-party gateway routes, or direct BYOK).

**Flavors are per-invocation, not per-project**: add a suffix to the
project name — `box up proj-alpha-oc` (OpenCode), `box up proj-alpha-dsh`
(DeepSeek Harness), `box up proj-alpha-ch` (OpenChamber), `box up
proj-alpha-pi` (Pi), `box up proj-alpha-clean` (whiteboard). Bare
`box up proj-alpha` (or `box up` inside the repo) uses `DEFAULT_FLAVOR`
(`.sandbox.env` → `$DEFAULT_FLAVOR` / `.just.env` → `oc`). All share
`~/ai-projects/proj-alpha` as separate compose projects with disjoint
containers, volumes, and networks, governed by one flavor-agnostic
`~/.config/ai-sandbox-projects/proj-alpha/.sandbox.env`.

## Quickstart (on the Mac)

Install the `box` shim (`~/.dev/box`), zsh completion, and Mac-side `.git`
guard per [HOST-SETUP.md](docs/HOST-SETUP.md). Before installing `box`,
run `just <cmd>` from inside the repo dir (`~/oss/ai-sandbox`).

```bash
brew install lima just
cp -R <this-repo> ~/oss/ai-sandbox   # outside ~/ai-projects, mounted :ro into VM
cd ~/oss/ai-sandbox
install -m 0755 bin/box ~/.dev/box

box vm-up                     # create + provision the VM (first run ~5 min)
box build                     # build whiteboard/opencode/deepseek/chamber/pi
box verify                    # smoke tests: VM, images, sandbox semantics, concurrency

# wire up your OpenCode Go + DeepSeek official keys
mkdir -p ~/.ai-secrets && chmod 700 ~/.ai-secrets
cp ~/oss/ai-sandbox/secrets/ai-gateway.env.example \
   ~/.ai-secrets/ai-gateway.env
chmod 600 ~/.ai-secrets/ai-gateway.env
$EDITOR ~/.ai-secrets/ai-gateway.env
box seed-secrets

# OpenCode TUI sandbox (or `box up proj-alpha` using DEFAULT_FLAVOR, default `oc`)
box new proj-alpha
box up proj-alpha-oc          # then re-enter any day: box attach proj-alpha (auto-selects)

# DeepSeek Harness / OpenChamber web UIs — open directly with `box open`
box up proj-alpha-dsh && box open proj-alpha-dsh
box up proj-alpha-ch  && box open proj-alpha-ch

# Pi TUI — same project dir; run `pi` after attach/shell
box up proj-alpha-pi
```

The VM is named `ai-box` by default. Pass another name as the trailing
argument (`box vm-up my-box`, `box build my-box`), or set `VM_NAME=my-box`
in `.just.env` (template: `.just.env.example`). VM guest user/sizing
lives in `.lima.env` (template: `.lima.env.example`, applied at creation;
see [COMMANDS.md](docs/COMMANDS.md)).

Inside a TUI sandbox you land in `/workspace` with every toolchain on PATH
and a private inner `dockerd`. The `-dsh` and `-ch` web UIs run inside
their sandboxes and are proxied on `:4080` (`http://<proj>-dsh.localhost:4080`,
`http://<proj>-ch.localhost:4080`); `box open` handles auth/passwords and
launches your Mac browser. The VM stays agent-less in all cases.

## Daily use

*(Inside `~/ai-projects/<proj>`, `box` infers `<proj>` automatically.)*

| Task | Command |
| --- | --- |
| See projects, states & posture | `box ls [--stats]` (`--stats` adds CPU/RAM, volume sizes, VM disk) |
| Start persistent sandbox | `box up [proj\|-flavor]` (`-oc`, `-dsh`, `-ch`, `-pi`, `-clean`, or `DEFAULT_FLAVOR`) |
| Open `-dsh`/`-ch` Web UI in browser | `box open [proj\|-dsh\|-ch]` (opens URL & copies token URL / UI password) |
| Attach to running sandbox | `box attach [proj\|-flavor]` (bare `<proj>`/CWD auto-selects sole running flavor) |
| One-off task in closed project | `box shell [proj\|-flavor]` (refused while that flavor is up) |
| Take / diff / restore APFS snapshots | `box snapshot [proj] [label]` / `box rollback [proj] [--diff <snap> \| <snap> --path <rel>]` |
| Share host file, dir, or clipboard image ro | `box share [proj] <file>` / `-r <dir>` / `--clip` (`/mnt/shared-ro`) |
| Remove shared host files / clip drops | `box unshare [proj] [item]` / `box unshare --clip [--all]` / `box unshare --all` |
| Print or follow sandbox logs | `box logs [proj\|-flavor] [-f]` |
| Inspect or stream gateway audit logs | `box audit [proj\|.] [-f --notify] [--denied] [--summary]` |
| Reach sandbox ports on Mac | `SANDBOX_PORTS=1` window in `.sandbox.env` or `box expose [proj] <port>` |
| See listeners / release port relays | `box expose [proj]` / `box unexpose [proj]` / `box unexpose --all` |
| Keepalive ping for OpenCode Go | `box activate` |
| New project | `box new <name>` |
| Refresh agent CLIs | `box bump-agents && box build` |
| Update gateway keys | `box seed-secrets` |
| Apply gateway / Web UI proxy route edits | `box gateway-reload` |
| Health check & sync Mac host copies | `box verify` / `box status [--sync]` |
| Reset one flavor | `box clean [name\|-flavor]` (explicit if >1 flavor) / `box purge <name>-flavor` (wipe) |
| Allow agent git push (YOLO) | `SANDBOX_ALLOW_GIT_PUSH=1` in `.sandbox.env` + deploy key in `.ai.env` ([SECURITY.md](docs/SECURITY.md#yolo--agent-managed-git-push--merge-from-sandbox)) |
| Rebuild the VM | `box vm-rebuild` |

The everyday workflow is `box up` once (keep `tmux` + dev servers alive
across days) and `box attach` whenever you return; `box shell` is for
closed-project one-offs. Volumes persist either way. Full reference:
[COMMANDS.md](docs/COMMANDS.md).

## GUI ergonomics

- **DSH (`-dsh`) & OpenChamber (`-ch`) web UIs** run inside their
  sandboxes behind Caddy on `:4080`; run `box open <proj>-dsh` or
  `box open <proj>-ch` to launch directly (OpenChamber is a PWA and also
  supports mobile pairing via its outbound end-to-end-encrypted relay).
- **OpenCode / Pi TUIs** run natively inside the sandbox (use `tmux` for
  long sessions; OpenCode also supports `opencode pair --remote` if needed).
- **Dev servers & IDEs** — expose app ports via `SANDBOX_PORTS=1` or
  `box expose`, and attach VS Code / Cursor directly into the running
  container ([BOOTSTRAP.md](docs/BOOTSTRAP.md#ides--agent-guis-from-the-mac)).

## Repo map

```
vm/ai-box.yaml           the Lima VM manifest (VM pins: sysbox, caddy, registry)
bin/box                  `box` CLI shim template (install to ~/.dev/box — docs/HOST-SETUP.md)
completions/_box         zsh tab completion for `box`
host/                    Mac-side .git guard (`ai-git-guard.zsh`) + gitconfig includeIf template
images/Dockerfile        layered flavors: base→node-core→toolchains→{whiteboard,opencode,deepseek,chamber,pi}
images/docker-bake.hcl   every image pin, one file
images/rootfs/           baked OpenCode config (opencode+chamber), DSH web profile, pi agent config, web-UI launchers
sandbox/compose.sandbox.yaml per-project sandbox template (one file, every project & flavor)
sandbox/compose.ports.yaml   opt-in dev-server window (SANDBOX_PORTS=1 in .sandbox.env)
sandbox/compose.dsh.yaml     dsh override: Caddy Web UI labels + dsh-home volume
sandbox/compose.dsh.ports.yaml  opt-in dsh dev window (same SANDBOX_PORTS switch)
sandbox/compose.chamber.yaml  chamber override: Caddy Web UI labels (state rides home volumes)
sandbox/compose.chamber.ports.yaml  opt-in chamber dev window (same switch)
sandbox/compose.pi.yaml      pi override: pi-home volume + PI_OFFLINE pin (no port — TUI)
sandbox/*.env.example        templates: .sandbox.env (knobs), .ai.env (container env)
gateway/Caddyfile        protocol-blind credential gateway + L7 fence (OpenCode Go + DeepSeek)
gateway/webui.Caddyfile  Caddy Web UI reverse proxy for -dsh and -ch on :4080
gateway/tokens.placeholder.caddy  empty placeholder token maps before sync
scripts/bump.sh          refresh version pins from upstream (four agent CLIs)
scripts/verify.sh        smoke tests: VM, images, sandbox semantics, five-flavor concurrency
scripts/seed-secrets.sh  stream gateway keys from the Mac into VM RAM tmpfs
scripts/gateway-tokens.sh        collect per-project phantom tokens on the Mac
scripts/gateway-apply-tokens.sh  render /run/ai-gateway/tokens.caddy & reload Caddy gracefully
scripts/webui-sync.sh    bootstrap ai-webui.service & sync -dsh/-ch routes to Caddy
scripts/resolve-project.sh  CWD project/flavor resolver for `box` CLI verbs
scripts/resolve-target.sh   DEFAULT_FLAVOR, live/clean auto-selection, and explicit-purge guard
scripts/open.sh          one-click Web UI launcher (`box open`)
scripts/ls.sh            project tree, posture badges, and `--stats` (`box ls`)
scripts/status.sh        VM health, host-file drift/sync, Time Machine checks (`box status`)
scripts/snapshot.sh      APFS CoW snapshots (`box snapshot` + pre-boot auto)
scripts/rollback.sh      list, `--diff`, `--path` restore, and full rollback (`box rollback`)
scripts/compose-masks.sh transient MNT_LOCKED `.git/hooks` + `SANDBOX_MASK` Compose override
scripts/share.sh         stage host files, dirs, or clipboard images (`--clip`) into `/mnt/shared-ro`
scripts/unshare.sh       remove shared host files or clipboard drops (`--clip [--all]`)
scripts/audit.sh         inspect or stream scrubbed gateway audit logs (`box audit`)
scripts/help.sh          grouped CLI reference printed by `box --list`
scripts/go-keepalive.sh  the OpenCode Go keepalive curl (run by `box activate`)
docs/                    ARCHITECTURE / BOOTSTRAP / COMMANDS / HOST-SETUP / ROADMAP / UPDATES / SECURITY / RUNBOOK / AGENT-CONFIG / FAQ / ARCHIVE / OPENAI-PLUS
```

Docs: [ARCHITECTURE](docs/ARCHITECTURE.md) · [BOOTSTRAP](docs/BOOTSTRAP.md)
· [COMMANDS](docs/COMMANDS.md) · [HOST-SETUP](docs/HOST-SETUP.md) ·
[ROADMAP](docs/ROADMAP.md) · [UPDATES](docs/UPDATES.md) ·
[SECURITY](docs/SECURITY.md) · [RUNBOOK](docs/RUNBOOK.md) ·
[AGENT-CONFIG](docs/AGENT-CONFIG.md) · [FAQ](docs/FAQ.md) ·
[ARCHIVE](docs/ARCHIVE.md) · [OPENAI-PLUS](docs/OPENAI-PLUS.md)
