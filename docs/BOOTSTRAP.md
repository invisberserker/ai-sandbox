# Bootstrap

From bare Mac to first sandbox session. Commands run **on the Mac**
unless a line says otherwise. Agents — including the DSH and OpenChamber
web UIs — run inside sandboxes in the VM.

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
`~/dev/ai-sandbox`, mounted read-only into the VM at `/mnt/ai-sandbox-repo`;
`~/ai-projects/ai-sandbox` also still works if you don't relocate it):

```bash
mkdir -p ~/dev
cp -R /path/to/ai-sandbox ~/dev/ai-sandbox
cd ~/dev/ai-sandbox
```

## 2. Create the VM

```bash
just vm-up
```

This runs `limactl start --name=ai-box vm/ai-box.yaml`: downloads the
Ubuntu 24.04 arm64 cloud image, boots it under vz, runs the seven
provisioning steps (packages → kernel pin → docker-ce → sysbox → registry
mirror → credential gateway → VM DNS resolver), streams `~/.ai-secrets`
into VM RAM, and syncs per-project phantom tokens. Lima blocks until the
probes pass — a failed probe is a loud failure at boot, not a mystery
later. First run: ~5 min.

Want the VM under a different name? `just vm-up my-box` — then keep
passing it (`just build my-box`, `just shell proj-a my-box`), or make
it standing: `cp .just.env.example .just.env` and set `VM_NAME=my-box`
there (auto-loaded by every `just` command, gitignored). A dedicated
guest **user** (not your macOS username) or custom sizing:
`cp .lima.env.example .lima.env` — applied at VM creation
(`just vm-rebuild` to change). Every VM-touching command works the
same way.

Verify the appliance:

```bash
just vm-shell          # poke around; exit with `exit`
docker info | grep -A3 Runtimes   # inside the VM: sysbox-runc present
```

## 3. Build the images

```bash
just build             # the five flavors: whiteboard, opencode, deepseek, chamber, pi
just verify            # full smoke test — everything below should PASS
```

`verify` checks the VM services, all five images (OpenCode, dsh,
chamber, pi, and the agent-free whiteboard), the shared toolchains
(node/tsc, rust, go, python-via-uv), the gateway routes, boots one real
sysbox sandbox to prove the inner dockerd + isolation semantics, then
runs all five flavors of one dir concurrently to prove the suffix model.

## 4. Secrets (do once)

The gateway runs with placeholder keys until you do this; agent requests to
OpenCode Go / DeepSeek will fail with 401s until then (loud, by design).

```bash
mkdir -p ~/.ai-secrets && chmod 700 ~/.ai-secrets
cp ~/dev/ai-sandbox/secrets/ai-gateway.env.example \
   ~/.ai-secrets/ai-gateway.env
chmod 600 ~/.ai-secrets/ai-gateway.env
$EDITOR ~/.ai-secrets/ai-gateway.env   # OpenCode Go + DeepSeek keys
just seed-secrets
```

For gateway-routed providers, the keys now exist in exactly one file on
the Mac — outside `~/ai-projects` and never mounted into the VM.
`just vm-up` and `just seed-secrets` stream them into RAM-only tmpfs
(`/run/ai-gateway/secrets.env`, `0600` `root:root`) inside the VM. If
the VM is ever started outside `just vm-up`, keys stay absent in RAM
(provider requests fail loudly with 401) until `just seed-secrets` runs.
Sandboxes never see any real key file. Direct BYOK keys (OpenCode
third-party providers) are the explicit exception.

After editing gateway *routes* (not keys), run `just gateway-reload` to
copy the repo Caddyfile to the VM, validate it, gracefully reload the
gateway, and sync project phantom tokens.

## 5. First sandbox

### OpenCode TUI

First touch — a one-off session to sanity-check the machinery (once `box`
is installed per [HOST-SETUP.md](HOST-SETUP.md), you can run `box ...`
from any directory — and inside `~/ai-projects/<name>`, `box` infers the
project name automatically):

```bash
cd ~/dev/ai-sandbox
just new proj-alpha
just shell proj-alpha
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
just up proj-alpha        # project "open": sandbox runs in the background
just attach proj-alpha   # tmux new -A -s agent; opencode; Ctrl-b d; exit
just attach proj-alpha   # two days later — tmux attach -t agent: still there
```

Start the TUI inside either mode with `opencode` (provider wiring:
[AGENT-CONFIG.md](AGENT-CONFIG.md)); the baked `attach` alias
(tmux create-or-attach) is the habit that makes the TUI survive
detach. `Ctrl-b d` leaves it running — which is also what lets an
agent keep WORKING while you're away: kick off a long task, detach,
switch projects, and come back to progress, not a checkpoint.

`just clean proj-alpha` closes the project when you want it off: the
live processes die, but the volumes persist — source caches, inner
images, OpenCode config/auth, and its session history under
`~/.local/share/opencode` — so a past conversation can be resumed
from the TUI instead of re-primed from scratch. `just shell` remains
the one-off verb: a short, well-defined task in a closed project — a
quick edit, an inspection, asking an agent for a dad joke — fresh
container in, gone at exit. (Never `shell` into a flavor that's already
`up` — the recipe refuses; see [COMMANDS.md](COMMANDS.md).)

### DeepSeek Harness web UI

```bash
just new dsh-proj
just up dsh-proj-dsh      # prints http://dsh-proj-dsh.localhost:4080
```

Open the URL in a macOS browser. The UI runs inside the sysbox sandbox
and is routed by the VM-side Caddy Web UI proxy (`ai-webui.service`);
the VM stays agent-less. See [AGENT-CONFIG.md](AGENT-CONFIG.md) for the
DSH model wiring.

### OpenChamber web workspace (OpenCode engine)

```bash
just new chamber-proj
just up chamber-proj-ch   # prints http://chamber-proj-ch.localhost:4080 + password hint
```

Same web-app shape, OpenCode engine: an independent MIT workspace
(bundled server, PWA, mobile pairing through an end-to-end-encrypted
outbound relay) wired to the same two gateway routes. The UI password
is printed on every boot (`just logs <p>-ch`) or fixed via
`CHAMBER_UI_PASSWORD`. See [AGENT-CONFIG.md](AGENT-CONFIG.md) → Flavor:
chamber.

### Pi coding agent TUI

```bash
just new pi-proj
just up pi-proj-pi           # TUI flavor like opencode — no URL printed
just attach pi-proj-pi       # then run: pi
```

Same TUI shape as the opencode flavor, wired to the same two gateway
routes (DeepSeek by baked `models.json` override; OpenCode Go by a
build-time rewrite of Pi's bundled model catalog). Sessions persist on
the flavor's `pi-home` volume. See [AGENT-CONFIG.md](AGENT-CONFIG.md) →
Flavor: pi.

### Whiteboard (no agent CLI)

```bash
just new tools-proj
just up tools-proj-clean   # ai-whiteboard: toolchains + inner docker, no agent
```

Use this for ad-hoc commands (`npx`, `uv tool run`, `curl`, a custom
install) without a baked agent. It has the same full toolchain set as the
four agent flavors.

## 6. Wiring a real repo

`just new` ensures `~/ai-projects/<name>` exists and writes
`~/.config/ai-sandbox-projects/<name>/.sandbox.env` — outside the
writable workspace so it is safe on an existing checkout and untouchable
by agents inside `/workspace` (re-running `just new` on an older repo
also migrates any legacy in-workspace `.sandbox.env`/`.ai.env` files):

```bash
git clone <url> ~/ai-projects/my-app
just new my-app                # creates ~/.config/ai-sandbox-projects/my-app/.sandbox.env
just shell my-app
```

The knobs file lives outside your repo and is deliberately **not**
`.env`. Your repo probably has its own `.env` (the standard dotenv
convention) — the sandbox never reads it, and your app never reads the
sandbox's. Three files, three different consumers, no merging:

| File | Where it lives | Who reads it | Enters the sandbox? |
| --- | --- | --- | --- |
| `.env` | `~/ai-projects/<name>/` | your application only | only if your app loads it |
| `.sandbox.env` | `~/.config/ai-sandbox-projects/<name>/` | docker compose (via `--env-file` on `/mnt/sandbox-cfg:ro`) | not as a file — compose only substitutes its `${VAR}` placeholders when rendering the config; a value enters only where the compose files interpolate it into `environment:` (e.g. `DSH_TRUSTED_HOSTS` in the dsh override, `CHAMBER_UI_PASSWORD` in the chamber override) |
| `.ai.env` | `~/.config/ai-sandbox-projects/<name>/` | compose `env_file` block (via `/mnt/sandbox-cfg:ro`) | yes — every line is injected into the container at start |

When you do want a `.ai.env` — entrypoint knobs, tool env, proxy vars,
or the dummy key for an extra gateway route — copy
`sandbox/ai.env.example` into `~/.config/ai-sandbox-projects/<name>/.ai.env`;
it includes the full recipe for putting a third-party provider behind the
gateway. Remove unused project configs from
`~/.config/ai-sandbox-projects/<name>` when you delete a project (`just ls`
flags stale config directories automatically).

Git by default: the sandbox commits, you push from the Mac — install the
Mac-side `.git` guard and `[includeIf]` config in
[HOST-SETUP.md](HOST-SETUP.md) so an agent cannot tamper with `.git/hooks`
or `.git/config` to execute commands on your Mac. For projects you
offload completely — the agent commits AND pushes with its own dedicated
key, no per-diff review — the recipe is in `sandbox/ai.env.example` and
[SECURITY.md](SECURITY.md) → "Git auth" (one `.ai.env` line; per-repo
deploy key recommended over an account key).

Or clone straight into the tree: `git clone <url> ~/ai-projects/my-app`,
then `just new my-app` as above.

## 7. Ports to the Mac (web UIs, dev servers) — when you need them

For known, contiguous dev ports, opt into a window in the project's
`.sandbox.env` and run the sandbox in long mode:

```bash
# in ~/.config/ai-sandbox-projects/proj-alpha/.sandbox.env
SANDBOX_PORTS=1
PORT_BASE=5173
PORT_BASE_END=5199
```

```bash
just up proj-alpha
just attach proj-alpha
```

Mac `localhost:N` maps to sandbox port N. The `-dsh` and `-ch`
flavors use their own `DSH_PORT_BASE` / `CHAMBER_PORT_BASE` windows
(also only when `SANDBOX_PORTS=1`); the `-pi` flavor, like the bare one,
uses the plain `PORT_BASE` window. For one-off or
scattered ports — or a live `just shell` session — use a relay instead:
`just expose proj-alpha 3000` (LEFT = Mac port, RIGHT = sandbox port);
`just expose proj-alpha` lists listeners, and `just unexpose` releases.

Read [RUNBOOK.md](RUNBOOK.md#two-network-layers) before inventing port
schemes — two layers of forwarding are involved.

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
just up proj-alpha          # sandbox runs in the background
# VS Code: Dev Containers → "Attach to Running Container..." → select
# ai-box context → the proj-alpha agent container.
```

Notes:

- Pick the `ai-box` docker context in VS Code's Docker view if attach
  lists nothing.
- VS Code server + extensions persist on the `vscode-server` volume, so
  re-attaching after container resets is quick.
- Terminal purists: `just attach proj-alpha` gives a plain shell into the
  same running sandbox (tmux lives there too).
- **Remote-SSH into `lima-ai-box` directly** is fine for VM-level poking
  (logs, docker, mirror) — but don't run agents there: outside the
  sandbox, on the VM's global OS, is exactly where agents must not be.
- Cursor works the same way (Remote-SSH / container attach are inherited
  from its VS Code base).

## Day-2 short list

- Weekly: `just bump-agents && just build && just verify`
- Something's off: `just verify`, then [RUNBOOK.md](RUNBOOK.md)
- Every verb on one page: [COMMANDS.md](COMMANDS.md)
- Mac ergonomics & `.git` guard (`box` shim, zsh completion): [HOST-SETUP.md](HOST-SETUP.md)
- Reset one flavor: `just clean <p>[-dsh|-ch|-pi|-clean]` / `just purge <p>[-dsh|-ch|-pi|-clean]`
- Restore workspace from APFS snapshot: `just snapshot <p> [label]` / `just rollback <p> [--diff <snap> | <snap> --path <rel>]`
- Nuke & pave the VM: `just vm-rebuild`
- Change VM size: set `cpus`/`memory`/`disk` in `.lima.env`, then `just vm-rebuild`
