# The `just` command reference

`just --list` prints the menu (each recipe's one-line doc comment);
this page is the manual — arguments, defaults, prompts, and which verb
to pick when two look similar. Every command runs **on the Mac**; each
wraps the two-hop path (limactl → docker inside the VM) so you never
type the incantation. `brew install just` if you haven't. To run `box`
instead of `cd ~/ai-projects/ai-sandbox && just` from any directory,
install `bin/box` to `~/.dev/box` (see [HOST-SETUP.md](HOST-SETUP.md)).

Every command that touches the VM takes its name as the trailing
argument — `just vm-up my-box`, `just build my-box`, `just shell
proj-alpha my-box`. Omit it and the name falls back to `$VM_NAME`, then
to `ai-box`. `$VM_NAME` can come from your shell (`VM_NAME=my-box just …`
beats the file) or — no export needed — from `.just.env` at the repo
root, which `just` auto-loads: uncomment `VM_NAME=…` there (template:
`.just.env.example`) and every command in this directory targets your
box. Build-time customization (guest username, `cpus`/`memory`/`disk`)
lives in `.lima.env` instead — each `path=value` line becomes a
`limactl --set` at VM creation (template: `.lima.env.example`); it is
addressing vs. building: two files, two jobs. The repo stays at
`~/ai-projects/ai-sandbox` either way. The private recipes
(`compose`, `running_containers`, `sweep_relays`, `_gateway_sync`,
`_snapshot`, `_bake`) are the internal plumbing behind the verbs below
— not part of the API.

## VM lifecycle

| Command | What it does |
| --- | --- |
| `just vm-up [vm]` | Create + provision the VM from `vm/ai-box.yaml` (first run ~5 min: seven provisioning steps, gated by readiness probes). Safe to re-run: on an existing VM it starts it instead of re-creating, and prompts to migrate Lima mounts if an older VM predates `/mnt/sandbox-cfg` or still has `/mnt/secrets`. Also applies + verifies the VM user's docker group, streams `~/.ai-secrets` into VM RAM, and syncs per-project phantom tokens. `.lima.env` (guest user, sizing) applies at creation. |
| `just vm-stop [vm]` | Stop the VM. Nothing is deleted. |
| `just vm-shell [vm]` | Interactive shell ON the VM — logs, docker, the mirror. Don't run agents there ([SECURITY.md](SECURITY.md)). |
| `just status [VM] [--sync]` | One screen of health: lima state, kernel holds, docker/sysbox versions, VM disk, local images, sha256 drift checks for installed Mac host copies (`--sync` previews diffs and prompts to update), and Time Machine exclusion checks for `~/.lima` and `~/.ai-snapshots`. |
| `just vm-rebuild [vm]` | Delete + recreate the VM, then rebuild the images. **No prompt** — it acts immediately. Survivors: source, `~/.config/ai-sandbox-projects`, `~/.ai-snapshots`, and `~/.ai-secrets` on the Mac; casualties: outer image cache, per-flavor volumes, mirror cache. |
| `just nuke [vm]` | Delete the VM entirely — prompts y/N. Same survivors as `vm-rebuild`; recreate with `just vm-up <vm> && just build <vm>` (the recipe prints it with your name filled in). |

## Images

| Command | What it does |
| --- | --- |
| `just build [vm]` | Build the five flavor images (`ai-whiteboard`, `ai-opencode`, `ai-deepseek`, `ai-chamber`, `ai-pi`) inside the VM — only these are tagged; the shared `base`/`node-core` stages build through as intermediates. Stamps two tags per image: `:latest` (what sandboxes consume) and `:YYYYMMDD`; a project pins a known-good day with `IMAGE_TAG=YYYYMMDD` in its `.sandbox.env`. |
| `just bump-agents` | Refresh the four agent CLI pins (`OPENCODE_VERSION`, `DSH_VERSION`, `OPENCHAMBER_VERSION`, `PI_VERSION`) from npm — the weekly habit. The chamber pin covers its whole stack (the package bundles its OpenCode server). Follow with `just build`. |
| `just bump-all` | Refresh every image pin (node patches within the pinned major, typescript, fnm, uv, go, rust, cargo-binstall, base digest) — the monthly-ish habit. Follow with `just build && just verify`. |
| `just verify [vm]` | Smoke tests inside the VM: services, images, toolchains, gateway routes, one full sysbox boot, and all five flavors of one dir running concurrently. Exits nonzero if anything fails; run it whenever something feels off. |

## Projects

Every project verb requires a one-time `just new <name>` (it creates the
project's flavor-agnostic `.sandbox.env` in
`~/.config/ai-sandbox-projects/<name>/`); the commands fail with a hint
if it's missing (or offer to migrate legacy in-workspace files).
`just ls` flags any orphaned directories left in
`~/.config/ai-sandbox-projects/` after you delete a project under
`~/ai-projects/` so stale configs don't accumulate unnoticed.

**Flavors are per-invocation.** Every project verb takes the project
name with an optional flavor suffix: `<name>` runs the OpenCode TUI
sandbox, `<name>-dsh` the DeepSeek Harness one, `<name>-ch` the
OpenChamber one, `<name>-pi` the Pi TUI one, `<name>-clean` the
agent-free whiteboard one. All mount
the same `~/ai-projects/<name>` dir as **separate compose projects** —
disjoint containers, volumes and networks — so they can run at the same
time over one source tree (the dsh one routes its UI via Caddy and
persists `dsh-home`; the ch one routes the OpenChamber UI via Caddy; the
pi one persists `pi-home` and publishes nothing). A
project name
must never itself end in a reserved flavor suffix (`-dsh`, `-ch`,
`-pi`, `-clean`); `new` rejects each.

**CWD-aware project inference:** When you invoke `box` (or `just`) inside `~/ai-projects/<name>/…`, project verbs (`up`, `shell`, `attach`, `logs`, `open`, `clean`, `purge`, `snapshot`, `rollback`, `expose`, `unexpose`, `share`, `unshare`) infer `<name>` automatically; you can also pass just a flavor suffix (`box up -dsh`, `box open -ch`, `box logs -dsh -f`), or `.` for `box audit .`. An explicit `<name>` argument always overrides CWD, and the live control repo is never inferred.

| Command | What it does |
| --- | --- |
| `just ls [--stats] [vm]` | One-screen tree of `~/ai-projects`: every dir (scaffolded or not, repo marked), non-default posture badges (`[git-push ports:… tag:… no-oc no-ds hooks-rw unmasked]`), the flavors that have EVER been used — decided by their docker volumes, which both `shell` and `up` create and only `purge` removes — and each flavor's live state: `● up` (hint: attach), `◐ shell` (a live one-off session), `○ stopped` (volumes kept; hint: up). Pass `--stats` for live container CPU/RAM usage, per-flavor volume sizes, and VM disk headroom in one roundtrip. Also flags projects with unmigrated in-workspace configs (`legacy config — just new <name>`) and orphaned directories in `~/.config/ai-sandbox-projects/` whose project directory no longer exists (`stale config`). `expose` relays and the `-dsh` / `-ch` Caddy Web UI URLs hang underneath as indented child rows, and any host files/dirs staged via `box share` appear as a project-level `shared` row. On a TTY, statuses are color-coded, a running web UI URL is a clickable link, and `NO_COLOR` (or a pipe) disables styling. Read-only; with the VM down it degrades to the project list, posture badges, and a warning. |
| `just new <name>` | Scaffold `~/ai-projects/<name>` and `~/.config/ai-sandbox-projects/<name>/.sandbox.env` — keeps sandbox config outside `/workspace` so agents cannot tamper with limits, ports, or startup env. Safe and idempotent on an existing repo checkout (also migrates legacy in-workspace `.sandbox.env`/`.ai.env`). `<name>`: starts with a letter or digit, lowercase letters/digits/`-`/`_`, never a reserved flavor suffix. Pin a known-good image tag with `IMAGE_TAG=YYYYMMDD` in `.sandbox.env`. |
| `just shell [name\|-flavor] [vm]` | One-off session: fresh container, **removed at exit** — fresh OS each run, volumes persist. Takes an automatic APFS copy-on-write snapshot first (`SANDBOX_SNAPSHOT=0` to opt out; newest 3 kept via `SANDBOX_SNAPSHOT_KEEP`). For short, well-defined tasks in a CLOSED project. **Refused while ANY container of that flavor is running**: an up'd sandbox → use `attach`; a live/forgotten `shell` session → it holds the inner docker store, and the message names the container and how to remove it. |
| `just up [name\|-flavor] [vm]` | Open the project for work: the sandbox runs in the background and **keeps running** — live context (agent TUI, tmux, dev servers) accumulates across days and project switches. Takes an automatic APFS copy-on-write snapshot before starting if the container isn't already running (`SANDBOX_SNAPSHOT=0` to opt out). Also required for the ports window and IDE attach. Refused while a live `shell` session of that flavor holds the store. The `-dsh` form syncs Caddy and prints `http://<proj>-dsh.localhost:4080` plus the first-auth hint; `-ch` syncs Caddy and prints `http://<proj>-ch.localhost:4080` plus the password hint; `-pi` prints nothing extra (TUI like the bare flavor — run `pi` inside). |
| `just attach [name\|-flavor] [vm]` | Your everyday entry once the flavor is `up`: bash inside the running sandbox. Exit the exec without stopping anything. |
| `just open [name\|-dsh\|-ch] [--print] [vm]` | One-click Web UI launcher: for `-dsh`, extracts the live `/deepseek?token=…` link from container logs and opens it in your macOS browser; for `-ch`, copies the boot UI password to your macOS clipboard (`pbcopy`) and opens `http://<proj>-ch.localhost:4080`. With a bare project name (or CWD), auto-selects whichever of `-dsh`/`-ch` is running (and lists both if both are up). Pass `--print` to inspect without opening. |
| `just logs [name\|-flavor] [vm] [-f]` | Print the running sandbox's startup/supervisor log — last 100 lines, then exit, like `docker logs`/`kubectl logs`. The web-UI launchers print here on every boot — dsh: its URL and the first-auth `/deepseek?token=…` link; ch: its URL and the generated UI password. `-f`/`--follow` streams live instead (the flag and the VM name work in either order); Ctrl+C then ends the follow quietly (the stream's designed exit, not a failure). Refused without an up'd container: a live `shell` session's log is the raw TUI escape stream, which floods the terminal ([FAQ](FAQ.md) → "docker logs"). |
| `just clean [name\|-flavor] [vm]` | `compose down` for that flavor: containers + network + its expose relays (and updates Caddy Web UI routes for `-dsh`/`-ch`); volumes kept. Reminds if `/mnt/shared-ro` still has shared files. |
| `just purge [name\|-flavor] [vm]` | Prompts y/N, then wipes THAT FLAVOR's volumes (dsh: including dsh-home; pi: including pi-home). Source on the Mac untouched. Relays swept first, Web UI routes updated, and reminds if `/mnt/shared-ro` still has shared files. |
| `just share [name] [-r] [path] \| --clip` | Copy a regular non-symlink host file (`box share proj spec.pdf`), directory (`box share proj -r ./docs`), or macOS clipboard image (`box share [proj] --clip`) into `~/.config/ai-sandbox-projects/<base>/shared/`, mounted read-only at `/mnt/shared-ro` (live without restarts). `--clip` saves a PNG (`clip-<ts>.png`), prunes old clipboard drops to `SANDBOX_CLIP_KEEP` (default `5`, `0` disables), and copies `/mnt/shared-ro/clip-<ts>.png` back to the Mac clipboard. Called with no path, lists currently shared items. |
| `just unshare [name] [item] \| --clip [--all] \| --all` | Remove ephemerally shared host files from `/mnt/shared-ro` — one item (`box unshare proj spec.pdf`), all items of a project (`box unshare proj`), clipboard drops only (`box unshare [proj] --clip` or `box unshare --clip --all`), or every shared item across all projects (`box unshare --all`). |
| `just snapshot [name] [label]` | Take a manual, instant 0-byte APFS copy-on-write checkpoint (`<timestamp>-<label>`, default label `manual`) under `~/.ai-snapshots/<name>/`. Safe mid-session while containers are running; never pruned by automatic pre-boot retention. |
| `just rollback [name] [--diff <snap> \| <snap> [--path <rel>]] [vm]` | Lists APFS snapshots (both auto and manual), previews changes with `--diff <snap>` (excludes `.git` unless `--include-git`; safe while running), restores a single file or directory with `<snap> --path <relpath>`, or restores the full `~/ai-projects/<name>` workspace to `<snap>` (refuses full restore while containers run, moves current dir to `pre-rollback-*` keeping newest 3). Exclude `~/.ai-snapshots/` from Time Machine (`box status` checks this). |
| `just expose [name\|-flavor] [HOST[:CONTAINER]] [vm]` | Forward one sandbox port to macOS localhost, docker `-p` / `kubectl port-forward` order: LEFT = the port you open on the Mac, RIGHT = the port the app listens on inside; a single port maps the same number both sides (e.g. `just expose test 3200:3100` opens Mac `:3200` onto sandbox `:3100`). No spec = discovery: listeners + relay status. The relay targets the compose service name over the project's own network, so sandbox recreates are absorbed via DNS. The VM's own listeners are off-limits (`:4000` gateway, `:4080` Web UI proxy, `:5000` mirror) — a claim there fails loudly with a hint. |
| `just unexpose [name\|-flavor] [HOST[:CONTAINER]] [vm]` | Release relays — three widening scopes: one claim (`unexpose test 3001`), that flavor's relays (`unexpose test`), every relay on the VM (`unexpose --all`, the "start clean" form — no prompt, relays carry no data). `--all` takes the project-name slot, so the VM follows it: `unexpose --all my-box` (not `unexpose my-box --all`). |
| `just activate [vm]` | The unattended OpenCode Go keepalive — the idle-morning ritual as one command. Scaffolds the recipe-owned burner project `go-keepalive`, runs `scripts/go-keepalive.sh` in a one-off sandbox (`shell` semantics, TTY-less, cron/launchd-safe): one gateway-routed curl asking for a dad joke — a 200 reply opens/refreshes the plan's **5-hour rolling window**; anything else fails loudly with the [RUNBOOK](RUNBOOK.md) decode. Then: `purge` minus the y/N (`down -v` — the project is seconds old), removes `~/ai-projects/go-keepalive` and `~/.config/ai-sandbox-projects/go-keepalive`, and re-syncs gateway tokens to revoke the burner token. No prompts, no residue; a run killed midway is healed by the next. Never use `go-keepalive` as a real project name. |

DSH notes: all `-dsh` and `-ch` Web UIs are routed by Caddy on VM port
`4080` (`WEBUI_PORT`, default `4080`) using distinct hostnames
(`http://<proj>-dsh.localhost:4080`, `http://<proj>-ch.localhost:4080`) —
no per-project UI port juggling needed. A dev-server window is still
opt-in with `SANDBOX_PORTS=1` and then needs its own `DSH_PORT_BASE` /
`CHAMBER_PORT_BASE` window (and `just expose` works anytime). First DSH
boot flow: `just up <p>-dsh`, then `just logs <p>-dsh` for the
`/deepseek?token=…` link — open it once in a macOS browser and you're
authenticated.

Pi notes: `just up <p>-pi` starts a bash sandbox like the bare flavor —
run `pi` inside (attach + tmux for long sessions). No port knob and no
password; with `SANDBOX_PORTS=1` it uses the plain `PORT_BASE` window.
Its agent home persists on the `pi-home` volume, and `PI_OFFLINE=1` is
pinned by `compose.pi.yaml` — leave it alone (see
[AGENT-CONFIG.md](AGENT-CONFIG.md) → "Flavor: pi").

## Secrets & gateway

| Command | What it does |
| --- | --- |
| `just seed-secrets [vm]` | Stream `~/.ai-secrets/ai-gateway.env` into VM RAM (`/run/ai-gateway/secrets.env`, root-only tmpfs) and restart the gateway. Also runs automatically on `just vm-up`. Run after editing **keys**. |
| `just gateway-reload [vm]` | Copy the repo's `gateway/Caddyfile`, placeholder, and `gateway/webui.Caddyfile` to the VM, `caddy validate`, gracefully reload the gateway, and sync project phantom tokens + Web UI routes. Run after editing **routes**. |
| `just audit [proj\|.] [-f] [-n N] [--denied] [--notify] [--summary] [--raw] [--vm vm]` | Inspect or stream scrubbed gateway audit logs (`/var/log/ai-gateway/access.log`) without `limactl shell … \| jq` pipelines. Works like `kubectl logs`: `.` resolves from CWD, `-f`/`--follow` streams live (`--notify` triggers macOS notifications on `401`/`403`/denied entries), `-n` sets tail count (default 50, or `all`), `--denied` filters `401`/`403`, and `--summary` tabulates counts, req/h, `p50`/`p95` latency, and bytes per project and provider. |

Keys vs routes vs project tokens: `seed-secrets` streams key *values*
into VM RAM; `gateway-reload` moves route *config* and gracefully
reloads Caddy. Per-project phantom tokens and `ALLOW_OPENCODE_GO` /
`ALLOW_DEEPSEEK` changes in `.sandbox.env` auto-sync gracefully over the
admin socket on `vm-up`, `new`, `up`, `shell`, `activate`, and
`gateway-reload`.

## More than one VM

The default VM is named `ai-box`, and every verb above targets it
silently. A second instance — say, a scratch VM for trying a sysbox or
Ubuntu bump — is just a name:

```bash
just vm-up scratch-box
just build scratch-box
just new tryout && just shell tryout scratch-box
just nuke scratch-box          # deletes ONLY this VM
```

Each VM keeps its own images, mirror and inner volumes, but both mount
the same `~/ai-projects` source on the Mac, so a project can run in
either (or both) with independent inner state. Two caveats: ports —
every VM forwards its loopback to the same macOS `127.0.0.1`, so projects
with `SANDBOX_PORTS=1` running in parallel VMs need distinct window ranges
(or pass `WEBUI_PORT=4081` if both VMs run Web UIs simultaneously) — and RAM: one VM is the intended
shape; N VMs fragment memory and duplicate caches
([ARCHITECTURE.md](ARCHITECTURE.md) → "Why this shape"). For a
name you use permanently, put `VM_NAME=my-box` in the repo-root
`.just.env` (auto-loaded, gitignored; template: `.just.env.example`) —
no trailing argument, no export.

## Picking the right verb

- **`shell` vs `up` + `attach`** — the two working modes. **`up` +
  `attach` is the default for project work**: `up` leaves the sandbox
  running like a dev machine that stays powered on, so live context —
  the running TUI, tmux layout, dev servers — accumulates; detach
  today, `attach` two days later, and it's all where you left it — or
  further along: the agent keeps WORKING while you're away (kick off a
  long task, detach, come back to progress, not a checkpoint).
  Several projects can stay open at once (idle cost is small; the VM
  sizing assumes 2-4 concurrent sandboxes). **`shell` is the
  deliberate one-off** (`compose run --rm`): fresh container, removed
  at exit — right for a short, well-defined task in a CLOSED project;
  past conversations still resume from the volume (see below), so even
  one-offs start warm. ⚠ Never `shell` into a flavor that's already
  `up` — even for a one-second look-inside: the one-off container mounts
  the same `inner-docker-data` volume, and two inner daemons on one
  docker store corrupt it. The `shell` recipe refuses and points at
  `attach` — and it also refuses when a live/forgotten `shell` session
  is still holding the store (same corruption, name the container to
  remove). Raw docker won't stop you, so don't bypass the guard. A
  DIFFERENT flavor is fine: its store is disjoint.

  Either way the volumes persist: source, build caches, inner docker
  images, agent config/auth — and the engines' session history
  (`~/.local/share/opencode` for the OpenCode engine, on the
  `home-local` volume), so a past conversation can be resumed even
  after `clean`. What only `up` preserves is the live process tree.
- **`activate` vs a manual `shell`** — `activate` IS a `shell` run,
  scripted: same fresh-container `compose run --rm`, but the session is
  the repo's one-liner curl (`scripts/go-keepalive.sh`) instead of a
  keyboard, the project is the recipe-owned `go-keepalive` burner, and
  the exit sweeps it (`down -v` + `rm -rf`). It exists because the
  OpenCode Go plan's 5-hour rolling window opens on ANY request: one
  cheap dad-joke ping on an idle morning — no typing, no residue.
- **`clean` vs `purge` vs `vm-rebuild`/`nuke`** — the ephemerality
  ladder ([ARCHITECTURE.md](ARCHITECTURE.md) → "Ephemerality ladder"):
  `clean` drops the container OS, `purge` also drops that flavor's
  volumes, `vm-rebuild`/`nuke` drop the whole VM — every flavor's
  volumes with it. Suffix-scoped: `clean proj-dsh` touches only the dsh
  sandbox of that dir; `clean proj-ch` only the chamber one; `clean proj-clean` only the whiteboard one.
- **ports window vs `just expose`** — the two ways to reach a sandbox
  port from the Mac, mirroring compose `ports:` vs `kubectl
  port-forward`: a **declared window** in `.sandbox.env`
  (`SANDBOX_PORTS=1` + `PORT_BASE..`; default off; for projects with
  known, contiguous dev ports; identity mapping; `just up` only) vs an
  **imperative relay** (`just expose`; any port; works on live `shell`
  sessions too; natural claim, loud conflict). Window claims release
  with `clean`; relays with `unexpose` — or `unexpose --all` for a
  fleet reset.
- **`bump-agents` vs `bump-all`** — weekly agent-CLI pins vs monthly
  everything. Both need a following `just build`, and running sandboxes
  keep their old image until restarted.

Prereqs for all of it: VM up, images built, keys seeded —
[BOOTSTRAP.md](BOOTSTRAP.md) if you're starting from zero.
