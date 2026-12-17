# Bootstrap

From bare Mac to first sandbox session. Commands run **on the Mac** unless
noted (`box` after installing the shim in [HOST-SETUP.md](HOST-SETUP.md),
or `just` from `~/oss/ai-sandbox` before then). Agents — including `-dsh`
and `-ch` web UIs — run inside sandboxes in the VM.

## 0. Prerequisites

- Apple Silicon Mac, macOS 13+ (Virtualization.framework requirement for
  `vmType: vz`), ~25 GB free disk.
- [Homebrew](https://brew.sh), then:

  ```bash
  brew install lima just
  limactl --version   # needs lima >= 2.3: the VM manifest uses
                      # networkOpts.hostLoopback and stable vz/virtiofs/
                      # mountPoint features
  ```

- RAM sanity: see the sizing table in `vm/ai-box.yaml` (defaults assume a
  32 GB Mac; customize at creation via `.lima.env` — see step 2).

## 1. Place the repo

Keep the live `ai-sandbox` control repo outside `~/ai-projects` (recommended:
`~/oss/ai-sandbox`, mounted read-only into the VM at `/mnt/ai-sandbox-repo`;
`~/ai-projects/ai-sandbox` also still works if you don't relocate it):

```bash
mkdir -p ~/oss
cp -R /path/to/ai-sandbox ~/oss/ai-sandbox
cd ~/oss/ai-sandbox
```

## 2. Create the VM

```bash
box vm-up
```

Creates and provisions `ai-box` (~5 min first run: packages → kernel pin →
docker-ce → sysbox → mirror → gateway → DNS), streams `~/.ai-secrets` into
VM RAM, and syncs phantom tokens. Custom VM name: `box vm-up my-box` (or
`VM_NAME=my-box` in `.just.env`). Custom guest user or sizing: `.lima.env`
(`.lima.env.example`, creation-time only).

Verify the appliance:

```bash
box vm-shell
docker info | grep -A3 Runtimes   # inside VM: sysbox-runc present
```

## 3. Build the images

```bash
box build              # whiteboard, opencode, deepseek, chamber, pi
box verify             # VM, images, gateway, sysbox & five-flavor smoke tests
```

## 4. Secrets (do once)

```bash
mkdir -p ~/.ai-secrets && chmod 700 ~/.ai-secrets
cp ~/oss/ai-sandbox/secrets/ai-gateway.env.example \
   ~/.ai-secrets/ai-gateway.env
chmod 600 ~/.ai-secrets/ai-gateway.env
$EDITOR ~/.ai-secrets/ai-gateway.env   # OpenCode Go + DeepSeek keys
box seed-secrets
```

Real keys stay on your Mac and in VM RAM (`/run/ai-gateway/secrets.env`,
`0600` tmpfs), never on VM disk or inside sandboxes. After editing gateway
*routes*, run `box gateway-reload`.

## 5. First sandbox

### OpenCode TUI

One-off sanity check (install `box` per [HOST-SETUP.md](HOST-SETUP.md) so
`box ...` works anywhere and infers `<proj>` inside `~/ai-projects/<proj>`):

```bash
box new proj-alpha
box shell proj-alpha
```

You land in `/workspace` (= `~/ai-projects/proj-alpha` on the Mac,
live-synced). Sanity checks inside:

```bash
opencode --version       # your flavor's agent CLI
cargo --version && go version && uv --version && tsc --version
                         # every flavor carries ALL toolchains
docker run --rm hello-world   # PRIVATE inner daemon works
cat /proc/self/uid_map   # 0 → 165536-ish: root inside, unprivileged outside
```

**How you'll actually work: two modes.** Ephemeral refers to the
container OS, not to your project's memory. For real work, open the
project and attach to it — the sandbox becomes a dev machine that
stays powered on, so the live context (running TUI, tmux, dev servers)
accumulates across days and project switches:

```bash
box up proj-alpha-oc     # start persistent background sandbox (or `box up proj-alpha` via DEFAULT_FLAVOR)
box attach proj-alpha    # auto-selects sole running flavor; `attach` alias enters tmux; Ctrl-b d; exit
box attach proj-alpha    # days later — still running
```

`box clean proj-alpha-oc` stops the container while keeping volumes (caches,
inner images, OpenCode session history under `~/.local/share/opencode`).
`box shell` is for one-offs in closed projects (refused while that flavor
is `up`; see [COMMANDS.md](COMMANDS.md)).

### DeepSeek Harness web UI

```bash
box new dsh-proj
box up dsh-proj-dsh      # starts http://dsh-proj-dsh.localhost:4080
box open dsh-proj-dsh    # opens browser & copies first-auth token URL to clipboard
```

### OpenChamber web workspace (OpenCode engine)

```bash
box new chamber-proj
box up chamber-proj-ch   # starts http://chamber-proj-ch.localhost:4080
box open chamber-proj-ch # copies boot password to clipboard & opens browser
```

See [AGENT-CONFIG.md](AGENT-CONFIG.md) for `-dsh` / `-ch` details.

### Pi coding agent TUI

```bash
box new pi-proj
box up pi-proj-pi
box attach pi-proj-pi    # then run: pi
```

Sessions persist on `pi-home`. See [AGENT-CONFIG.md](AGENT-CONFIG.md) →
Flavor: pi.

### Whiteboard (no agent CLI)

```bash
box new tools-proj
box up tools-proj-clean  # toolchains + inner docker, no baked agent
```

## 6. Wiring a real repo

`box new` ensures `~/ai-projects/<name>` exists and writes
`~/.config/ai-sandbox-projects/<name>/.sandbox.env` outside writable
`/workspace`:

```bash
git clone <url> ~/ai-projects/my-app
box new my-app
box shell my-app
```

Three config files, zero overlap:

| File | Where it lives | Who reads it | Enters sandbox? |
| --- | --- | --- | --- |
| `.env` | `~/ai-projects/<name>/` | your app only | masked empty by `SANDBOX_MASK=default` unless opted out |
| `.sandbox.env` | `~/.config/ai-sandbox-projects/<name>/` | docker compose (`--env-file`) | only explicit `${VAR}` interpolations (`DSH_TRUSTED_HOSTS`, `CHAMBER_UI_PASSWORD`, phantom tokens) |
| `.ai.env` | `~/.config/ai-sandbox-projects/<name>/` | compose `env_file` | yes (all lines; template: `sandbox/ai.env.example`) |

Git by default: `.git/hooks` is mounted read-only (`SANDBOX_PROTECT_GIT_META=1`),
and sandboxes commit locally while you verify and push from macOS (install
the Mac-side `.git` guard in [HOST-SETUP.md](HOST-SETUP.md)). For YOLO
agent pushes, see [SECURITY.md](SECURITY.md) → "Git auth".

## 7. Ports to the Mac (when you need them)

Opt into a contiguous window in `.sandbox.env` (`SANDBOX_PORTS=1` +
`PORT_BASE` / `PORT_BASE_END`, or `DSH_PORT_BASE` / `CHAMBER_PORT_BASE`)
for `box up`:

```bash
box up proj-alpha-oc && box attach proj-alpha
```

For one-off ports (or `box shell`), run `box expose proj-alpha 3000`
(`box expose proj-alpha` lists listeners; `box unexpose` releases). See
[RUNBOOK.md](RUNBOOK.md#two-network-layers).

## IDEs & agent GUIs from the Mac

The DSH and OpenChamber flavors are already web GUIs running inside the
sandbox; open their localhost URLs directly. For everything else, the GUI that fits is
**VS Code (or Cursor) on the Mac, attached INTO the sandbox container** —
window and chrome on macOS, agent + code + credentials contract inside the
sandbox. Provider web/desktop GUIs that run the agent in the provider's
cloud still bypass the sandbox + gateway; skip those.

The container running the agent **is** the dev environment: it is
reachable directly from macOS through attach/ports, with no extra macOS
VS Code dev container.

One-time setup:

```bash
# make lima's generated ssh config visible (docker-over-ssh needs it too)
echo 'Include ~/.lima/*/ssh.config' >> ~/.ssh/config

# point your Mac's docker CLI at the VM daemon via ssh
docker context create ai-box --docker "host=ssh://lima-ai-box"
```

Per project (sandbox must be RUNNING for attach — use `up`, with the
`-dsh` suffix for the DeepSeek flavor):

```bash
box up proj-alpha           # sandbox runs in the background
# VS Code: Dev Containers → "Attach to Running Container..." → ai-box context
```

Notes:
- Pick the `ai-box` docker context in VS Code's Docker view; `vscode-server`
  persists across container resets.
- Terminal purists: `box attach proj-alpha` (or `proj-alpha-oc`). Never run agents via Remote-SSH
  directly into `lima-ai-box`.

## Day-2 short list

- Weekly: `box bump-agents && box build && box verify`
- Health / sync host copies: `box verify`, `box status [--sync]`
- Reference & Mac hardening: [COMMANDS.md](COMMANDS.md), [HOST-SETUP.md](HOST-SETUP.md), [RUNBOOK.md](RUNBOOK.md)
- Reset one flavor: `box clean <p>-flavor` / `box purge <p>-flavor`
- Snapshots: `box snapshot <p> [label]` / `box rollback <p> [--diff <snap> | <snap> --path <rel>]`
- Rebuild VM: `box vm-rebuild` (sizing in `.lima.env`)
