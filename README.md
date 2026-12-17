# ai-sandbox

Ephemeral, disposable coding environments for AI agents — one clean Lima VM
on your Mac, Docker inside it, and per-flavor sysbox containers where
agents run wild without touching anything that matters.

```
┌─ macOS (Apple Silicon) ──────────────────────────────────────────────┐
│  ~/ai-projects/<proj>   ~/.config/ai-sandbox-projects/  ~/.ai-secrets│
│      │ source of truth       │ .sandbox.env / .ai.env     │ real keys│
│      │ virtiofs (writable)   │ ro share → VM              │ SSH→RAM  │
│  ┌───▼───────────────────────▼────────────────────────────▼─────┐   │
│  │ Lima VM "ai-box"  (vz, Ubuntu 24.04, appliance)              │   │
│  │   outer dockerd ── registry mirror :5000 ── gateway :4000    │   │
│  │        │ runtime: sysbox-runc (rootless user-ns)             │   │
│  │   ┌────┴──────────┐  ┌───────────────┐  ┌───────────────┐    │   │
│  │   │ sandbox proj-a │  │ sandbox proj-b│  │ sandbox ...   │    │   │
│  │   │ inner dockerd  │  │ inner dockerd │  │               │    │   │
│  │   │ agent flavors  │  │ agent flavors │  │               │    │   │
│  │   │ phantom tokens │  │               │  │               │    │   │
│  │   └───────────────┘  └───────────────┘  └───────────────┘    │   │
│  └──────────────────────────────────────────────────────────────┘   │
└──────────────────────────────────────────────────────────────────────┘
```

## Why this shape

- **One VM, many containers** — containers share one kernel, one RAM pool
  and one image cache; N VMs (Vagrant-style) fragment memory and duplicate
  everything.
- **Agents in sysbox containers, never on the VM** — each sandbox is a
  rootless user-namespace "system container": the agent has real root
  *inside* (apt install works) with a private docker daemon and network
  namespace, and maps to an unprivileged UID on the VM. No
  `privileged: true` anywhere. The VM itself stays agent-less.
- **Ephemeral by tier** — fresh container OS every `just shell`; source,
  build caches and inner images persist in per-flavor volumes; the whole
  VM is reproducible from one YAML.
- **Keys never enter a sandbox** — for gateway-routed providers, agents
  hold per-project phantom tokens (`~/.config/ai-sandbox-projects/<proj>`);
  real keys live on disk only on your Mac and are streamed into VM RAM at
  boot. A protocol-blind gateway on the VM validates the phantom token,
  enforces inference-only L7 paths, strips the prefix, swaps in the real
  key, and writes scrubbed JSON audit logs. It forwards OpenCode Go's
  OpenAI/Anthropic/Gemini traffic untouched, and DeepSeek's official API
  untouched. Direct BYOK is the explicit exception (see the OpenCode
  flavor notes).
- **Update-friendly** — image layers are ordered by churn so weekly agent
  CLI bumps rebuild in minutes (`just bump-agents && just build`).

Full rationale, trade-offs and the alternatives that were rejected
(Docker `sbx`, DinD sidecars on the host daemon, per-project VMs):
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Flavors

Five image flavors, **identical toolchains** (node/typescript, rust,
python, go + the usual utils: jq, tmux, ripgrep, fd, fzf, bat, git, inner
docker) — four carry an agent stack, one carries none:

| Flavor | Suffix | Agent | Default provider (via gateway) |
| --- | --- | --- | --- |
| `ai-opencode` | — | OpenCode TUI | DeepSeek official (baked default); OpenCode Go available |
| `ai-deepseek` | `-dsh` | DeepSeek Harness (dsh) web UI | DeepSeek official API; OpenCode Go available (catalog route) |
| `ai-chamber` | `-ch` | OpenChamber web workspace (bundles the OpenCode engine) | DeepSeek official (same baked config as `ai-opencode`); OpenCode Go available |
| `ai-pi` | `-pi` | Pi coding agent TUI | DeepSeek official (baked default); OpenCode Go available |
| `ai-whiteboard` | `-clean` | — none — | any, ad-hoc (npx/uv/curl whatever the task needs) |

DeepSeek official is the baked default for `ai-opencode`: the config
endpoint-overrides the catalog `deepseek` provider onto the same
`/deepseek` route the dsh flavor uses. OpenCode Go is wired the same way
via `/opencode-go`; pick either in `/models`, and the gateway swaps the
dummy for your real key in transit (no second route, no key in the
sandbox). The dsh flavor gets the same treatment through its web profile:
its catalog `opencode-go` route rides `/opencode-go` (the image build
rewrites pi-ai's absolute base URLs onto it), so OpenCode Go is
selectable in DSH too while the sandbox holds only dummies.

The chamber flavor is the third consumer of the same two routes. It is
an independent MIT web workspace (openchamber.dev) around the OpenCode
engine — not a fork — and `@openchamber/web` bundles its matching
OpenCode server, so one pin (`OPENCHAMBER_VERSION`) governs the whole
stack. Its engine reads the same baked `opencode.json` endpoint
overrides, so DeepSeek + OpenCode Go are gateway-routed and dummy-keyed
exactly like the TUI flavor; browser + PWA + mobile pairing ride on top
(see GUI ergonomics below). Where `-dsh` gives you DeepSeek's own web
harness, `-ch` gives you the OpenCode engine with a web face —
same project dir, same keys posture, pick per project or run both.

The pi flavor is the fourth consumer of the same two routes. Pi
(earendil-works) is a minimal TUI coding agent whose provider library
(pi-ai) is the same one DSH rides — but its CLI bundles the model
catalog into its own build, so the image rewrites the catalog's
`opencode.ai` base URLs onto `/opencode-go` at build time (per API
family, like DSH), while DeepSeek rides a baked `models.json` provider
override. `PI_OFFLINE=1` is pinned for the flavor: online, Pi would
overlay a fresh pi.dev catalog over the bundled one and silently undo
the gateway rewrite (see [AGENT-CONFIG.md](docs/AGENT-CONFIG.md) →
"Flavor: pi").

**Flavors are per-invocation, not per-project**: the flavor is a suffix
on the project name — `just up proj-alpha` runs the OpenCode sandbox,
`just up proj-alpha-dsh` the DeepSeek Harness one, `just up
proj-alpha-ch` the OpenChamber one, `just up proj-alpha-pi` the Pi
one, `just up proj-alpha-clean` the
agent-free whiteboard, all mounting the same `~/ai-projects/proj-alpha`
dir. They coexist as separate compose projects (disjoint containers,
volumes, networks); `~/.config/ai-sandbox-projects/proj-alpha/.sandbox.env`
stays one flavor-agnostic file outside the writable workspace.

The OpenCode flavor is also the base harness for third-party providers:
use OpenCode's native provider catalog with direct BYOK, or add a
gateway-isolated route if you care about that provider's key. The
commented route template lives in `gateway/Caddyfile`; step-by-step usage
and the matching OpenCode provider config are in
[docs/AGENT-CONFIG.md](docs/AGENT-CONFIG.md).

## Quickstart (on the Mac)

See [HOST-SETUP.md](docs/HOST-SETUP.md) to install the `box` CLI shim
(`~/.dev/box`), zsh completion, and the Mac-side `.git` guard so you can
run `box ls`, `box up`, etc. from any directory.

```bash
brew install lima just
cp -R <this-repo> ~/dev/ai-sandbox   # outside ~/ai-projects, mounted :ro into VM
cd ~/dev/ai-sandbox

just vm-up                    # create + provision the VM (first run ~5 min)
just build                    # build whiteboard/opencode/deepseek/chamber/pi
just verify                   # smoke tests: VM, images, sandbox semantics, concurrency

# wire up your OpenCode Go + DeepSeek official keys
mkdir -p ~/.ai-secrets && chmod 700 ~/.ai-secrets
cp ~/dev/ai-sandbox/secrets/ai-gateway.env.example \
   ~/.ai-secrets/ai-gateway.env
chmod 600 ~/.ai-secrets/ai-gateway.env
$EDITOR ~/.ai-secrets/ai-gateway.env
just seed-secrets

# OpenCode TUI sandbox
just new proj-alpha
just up proj-alpha            # then re-enter any day: just attach proj-alpha

# DeepSeek Harness web UI — another flavor on the SAME project dir
just up proj-alpha-dsh        # prints http://proj-alpha-dsh.localhost:4080

# OpenChamber web workspace (OpenCode engine) — another agent flavor
just up proj-alpha-ch         # prints http://proj-alpha-ch.localhost:4080 + password hint

# Pi TUI — same project dir again; run `pi` after attach/shell
just up proj-alpha-pi
```

The VM is named `ai-box` by default. Prefer your own name? Name it at
creation and keep passing it — `just vm-up my-box`, then `just build
my-box`, `just shell proj-alpha my-box` — or make it the standing
default: `cp .just.env.example .just.env` and set `VM_NAME=my-box`
(auto-loaded by every `just` command). A dedicated guest **user** (not
your macOS username) or different sizing: `cp .lima.env.example
.lima.env` and set e.g. `user.name=boxer` — applied at VM creation;
`just vm-rebuild` to change. Either way, every VM-touching command
takes the name as its trailing argument
([COMMANDS.md](docs/COMMANDS.md)).

Inside an OpenCode sandbox you land in `/workspace` (the project dir,
live-synced from the Mac) with `opencode` and every toolchain on PATH.
`docker` / `docker compose` work against the sandbox's private daemon.
The DSH and chamber flavors start their web UIs inside the same kind of
sandbox and are fronted by the VM-side Caddy Web UI proxy (`ai-webui`);
open the printed `http://<proj>-dsh.localhost:4080` or
`http://<proj>-ch.localhost:4080` URL in your Mac browser. The VM stays
agent-less in all cases.

## Daily use

| Task | Command |
| --- | --- |
| See what projects and sandboxes exist | `just ls [--stats]` (tree: projects, posture badges, flavors, live states, web UI URLs, relays, shared files, optional CPU/RAM/disk stats) |
| Open a project for work (stays running) | `just up proj-alpha` — opencode / `just up proj-alpha-dsh` — deepseek / `just up proj-alpha-ch` — chamber / `just up proj-alpha-pi` — pi |
| Open `-dsh`/`-ch` Web UI in browser | `just open proj-alpha-dsh` / `just open proj-alpha-ch` (auto-auth link or copies UI password) |
| Get back into it — same container, any day | `just attach proj-alpha` (or `-dsh` / `-ch` / `-pi`) |
| One-off task in a closed project | `just shell proj-alpha` (refused while that flavor is up) |
| Take / diff / restore APFS snapshots | `just snapshot proj-alpha [label]` / `just rollback proj-alpha [--diff <snap> \| <snap> --path <rel>]` |
| Share host file, dir, or clipboard image ro | `just share proj-alpha <file>` / `-r <dir>` / `--clip` (`/mnt/shared-ro`) |
| Remove shared host files / clip drops | `just unshare proj-alpha [item]` / `just unshare --clip [--all]` / `just unshare --all` |
| Print a sandbox's log (web UI password/token) | `just logs proj-alpha-dsh` / `just logs proj-alpha-ch` (add `-f` to follow live) |
| Inspect or stream gateway audit logs | `just audit [proj-alpha\|.] [-f --notify] [--denied] [--summary]` |
| Reach a sandbox port on the Mac | opt-in window (`SANDBOX_PORTS=1` in `.sandbox.env`) or `just expose proj-alpha 3000` |
| See what's listening / release ports | `just expose proj-alpha` / `just unexpose proj-alpha` / `just unexpose --all` |
| Keepalive ping for the OpenCode Go plan | `just activate` |
| New project | `just new <name>` |
| Refresh agent CLIs | `just bump-agents && just build` |
| Update gateway keys | `just seed-secrets` |
| Apply gateway / Web UI proxy route edits | `just gateway-reload` |
| Health check & sync Mac host copies | `just verify` / `just status [--sync]` |
| Reset one flavor | `just clean <name>[-dsh|-ch|-pi|-clean]` (keep data) / `just purge <name>[-dsh|-ch|-pi|-clean]` (wipe) |
| Allow agent to push on a YOLO project | `SANDBOX_ALLOW_GIT_PUSH=1` in `.sandbox.env` + deploy key in `.ai.env` ([SECURITY.md](docs/SECURITY.md#yolo--agent-managed-git-push--merge-from-sandbox)) |
| Rebuild the VM | `just vm-rebuild` |
| Custom or second VM name | append it: `just up proj-alpha my-box` — or set `VM_NAME` once in `.just.env` |

*(Once `box` is installed per [HOST-SETUP.md](docs/HOST-SETUP.md), substitute `box` for `just` in any command above from any directory — and when inside `~/ai-projects/<proj>`, `box` infers `<proj>` automatically.)*

The default working mode for real projects: `just up` once — the
sandbox is a dev machine that stays powered on — `tmux` inside so the
TUI survives detach, and `just attach` whenever you return, even days
later. `just shell` is the one-off verb for closed projects: quick
task, exit, container gone. Volumes — including OpenCode's session
history — persist either way.

Every verb — arguments, defaults, prompts, and which to pick when two
look similar — is documented in the command reference:
[COMMANDS.md](docs/COMMANDS.md).

## GUI ergonomics

- **DeepSeek Harness is a web app** — it runs inside the sandbox, fronted
  by the VM-side Caddy Web UI proxy at `http://<proj>-dsh.localhost:4080`.
  This is a first-class mode, not a workaround.
- **OpenChamber is a web app too** — same shape, OpenCode engine: the
  `-ch` flavor serves the OpenChamber workspace (a PWA — the browser's
  "Install" address-bar option works over localhost) at
  `http://<proj>-ch.localhost:4080`. The launcher prints the UI password on
  every boot (`just logs <p>-ch`); set `CHAMBER_UI_PASSWORD` in
  `.sandbox.env` for a stable one. Its mobile app pairs with the deployed
  instance through OpenChamber's **outbound, end-to-end-encrypted relay**
  (Settings → Remote Instances → Add a device → "Anywhere" scope) — the
  sandbox keeps only an outbound connection, the relay can't read session
  content, and per-device tokens are revocable. Direct same-Wi-Fi pairing
  doesn't exist behind the Lima VM's NAT — the relay is the intended path.
- **OpenCode is a TUI** — run it natively over ssh + tmux. That is its
  intended form. Its own browser access exists if you want it once in a
  while: inside the sandbox, `opencode service set hostname 0.0.0.0`,
  then from the Mac `just expose <p> 49374`, then `opencode pair --url
  http://localhost:49374` prints one-time links (plus a QR for the phone —
  `pair --remote` pairs from anywhere through OpenTunnel). The web client
  is OpenCode's own app — fine for steering/approving, but the TUI flavor
  has no equivalent of OpenChamber's workspace features; that's what
  `-ch` is for.
- **Web UIs just work** — anything the agent serves on a port (vite,
  storybook, API docs) reaches your Mac's localhost via the opt-in window
  (`SANDBOX_PORTS=1` + `PORT_BASE`/`PORT_BASE_END` in the project's
  `.sandbox.env`, merged by `just up`) or `just expose <name> <port>`.
  See docs/RUNBOOK.md → "Two network layers".
- **IDE / agent-GUI** — VS Code or Cursor on the Mac **attaches into the
  running sandbox container** (Dev Containers → Attach to Running
  Container, over a docker context pointing at the VM). IDE extensions
  then run inside the sandbox and reuse the baked CLIs + gateway wiring.
  Provider *web* GUIs that run agents in their clouds bypass your sandbox
  and keys entirely.
  Full setup: [BOOTSTRAP.md](docs/BOOTSTRAP.md) §IDEs & agent GUIs.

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
scripts/open.sh          one-click Web UI launcher (`box open`)
scripts/ls.sh            project tree, posture badges, and `--stats` (`box ls`)
scripts/status.sh        VM health, host-file drift/sync, Time Machine checks (`box status`)
scripts/snapshot.sh      APFS CoW snapshots (`box snapshot` + pre-boot auto)
scripts/rollback.sh      list, `--diff`, `--path` restore, and full rollback (`box rollback`)
scripts/compose-masks.sh transient MNT_LOCKED `.git/hooks` + `SANDBOX_MASK` Compose override
scripts/share.sh         stage host files, dirs, or clipboard images (`--clip`) into `/mnt/shared-ro`
scripts/unshare.sh       remove shared host files or clipboard drops (`--clip [--all]`)
scripts/audit.sh         inspect or stream scrubbed gateway audit logs (`box audit`)
scripts/go-keepalive.sh  the OpenCode Go keepalive curl (run by `just activate`)
docs/                    ARCHITECTURE / BOOTSTRAP / COMMANDS / HOST-SETUP / ROADMAP / UPDATES / SECURITY / RUNBOOK / AGENT-CONFIG / FAQ / ARCHIVE / OPENAI-PLUS
```

Docs: [ARCHITECTURE](docs/ARCHITECTURE.md) · [BOOTSTRAP](docs/BOOTSTRAP.md)
· [COMMANDS](docs/COMMANDS.md) · [HOST-SETUP](docs/HOST-SETUP.md) ·
[ROADMAP](docs/ROADMAP.md) · [UPDATES](docs/UPDATES.md) ·
[SECURITY](docs/SECURITY.md) · [RUNBOOK](docs/RUNBOOK.md) ·
[AGENT-CONFIG](docs/AGENT-CONFIG.md) · [FAQ](docs/FAQ.md) ·
[ARCHIVE](docs/ARCHIVE.md) · [OPENAI-PLUS](docs/OPENAI-PLUS.md)
