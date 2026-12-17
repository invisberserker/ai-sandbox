# Architecture

This document records what the system is, why it is this shape, and which
decisions are load-bearing. If you change a manifest, check the matching
section here first.

## The three tiers

```
Tier 0  macOS host
        Source of truth for code (~/ai-projects/<proj>), per-project
        sandbox config (~/.config/ai-sandbox-projects/<proj>, shared
        into the VM read-only), live control repo (~/dev/ai-sandbox,
        shared into the VM read-only at /mnt/ai-sandbox-repo), and
        secrets (~/.ai-secrets, 0600, streamed into VM RAM on `vm-up` /
        `seed-secrets`, never mounted).
        The stack can write only ~/ai-projects (plus
        ~/.config/ai-sandbox-projects on `just new`); nothing else on
        the Mac is touched.

Tier 1  Lima VM "ai-box"  (vm/ai-box.yaml)
        A disposable appliance: outer dockerd, sysbox runtime, credential
        gateway, registry mirror. No project code, no toolchains, no
        long-lived state worth backing up.

Tier 2  Per-flavor sandboxes  (sandbox/compose.sandbox.yaml)
        sysbox-runc "system containers" — the ONLY place agents and
        toolchains execute. One project dir can run up to five flavors
        (`<name>`, `<name>-dsh`, `<name>-ch`, `<name>-pi`,
        `<name>-clean`) as separate compose projects. Ephemeral root
        filesystems; state only in per-flavor named volumes.
```

### Tier 0 boundary

Lima mounts three paths: `~/ai-projects → /mnt/projects` (writable),
`~/.config/ai-sandbox-projects → /mnt/sandbox-cfg` (read-only), and the
live control repo `~/dev/ai-sandbox → /mnt/ai-sandbox-repo` (read-only). The
rest of the Mac home — including `~/.ai-secrets` — does not exist from
the VM's perspective: not read-only, absent. This is the strongest
isolation property in the whole design and it costs nothing. Keeping
per-project configs (`.sandbox.env`, `.ai.env`) outside the writable
workspace mount means an agent in `/workspace` cannot rewrite its own
CPU/RAM/PID ceilings, ports, or startup env. Real API keys are streamed
over SSH on `just vm-up` / `just seed-secrets` into RAM-only tmpfs
(`/run/ai-gateway/secrets.env`), so they never sit on the VM disk or in
a virtiofs share. Everything else (user namespaces, cgroup limits, the
gateway) is defense-in-depth behind it.

### Tier 1: why one VM and not N

The alternatives considered (from the design discussions this repo
descends from):

| Option | Verdict | Why |
| --- | --- | --- |
| N VMs (Vagrant/Parallels/VMware) | rejected | N kernels, fragmented pinned RAM, provider port-forward bugs, slow shared folders |
| Lima per project | rejected for daily use | same math: 6-8 GiB per VM for safe Rust builds × 4 projects = dead Mac |
| **One Lima VM + containers** | **chosen** | one kernel, one RAM pool shared dynamically, one image layer cache, virtiofs only where it's fast enough |
| Docker `sbx` | rejected | closed-source binary, mandatory OAuth login to boot a *local* microVM — a rug-pull waiting to happen; otherwise architecturally similar to what we build here |
| DinD sidecars on the Mac's own Docker | rejected | `privileged: true` breaks the boundary, duplicated layer caches, blast radius on your daily-driver daemon |
| Multipass | rejected | Ubuntu-only, sshfs mounts, no auto port-forwarding |

Lima specifics that earned it: `vmType: vz` (Apple Virtualization.framework
— the same hypervisor sbx uses), `mountType: virtiofs` (only host sharing
fast enough for source trees), automatic port-forwarding of anything the
guest binds, declarative YAML, zero accounts, 100% open source.

### Tier 2: why sysbox and not plain containers

A sandbox needs to be *simultaneously* powerful (real root, real docker for
`docker compose up` integration tests) and contained (no `privileged: true`,
no shared daemon). The options:

| Runtime | Real root inside | Own docker | privileged? | Verdict |
| --- | --- | --- | --- | --- |
| plain runc | ✗ (or root = VM root) | socket mount → sibling containers, port collisions | – | fallback only |
| runc + dind sidecar | ✓ | ✓ | **✓ required** | rejected: privileged container on the VM = VM-root-equivalent |
| **sysbox-runc** | ✓ | ✓ private inner daemon | ✗ | **chosen** |

Sysbox achieves it with unprivileged user namespaces: UID 0 inside maps to
a high unprivileged UID (≈165536) on the VM; sysbox-fs virtualizes the
/proc & /sys bits a user-ns can't fake; sysbox-mgr provisions a private
backing store for the inner `/var/lib/docker`. Escape from the inner docker
still lands inside an unprivileged user namespace on the VM.

**The cost, accepted knowingly:** sysbox validates against specific
kernels. We pin the noble GA 6.8 kernel and disable unattended upgrades
(`vm/ai-box.yaml` step 2) so an apt upgrade can't silently break every
sandbox. The escape path is documented in
[UPDATES.md](UPDATES.md#4-moving-off-the-pinned-kernel), and a plain-runc
fallback profile ships commented in compose.sandbox.yaml for emergencies.

## localhost semantics — the detail that shaped everything

The requirement: inside a sandbox, `docker compose up -d postgres` then
connecting to `localhost:5432` must *just work*, and two projects must be
able to do it *simultaneously*. That is what selecting sysbox buys: the
inner daemon publishes ports into the sandbox's own network namespace,
where "localhost" already points.

The flip side (a classic surprise, internalized in
[RUNBOOK.md](RUNBOOK.md#two-network-layers)): ports inside the sandbox's
namespace are invisible to Lima's auto-forward. To reach them from the
Mac, a sandbox can publish a per-flavor window (`SANDBOX_PORTS=1` +
`PORT_BASE`, merged from `sandbox/compose.ports.yaml`) or a one-off relay
(`just expose`); Lima then forwards the VM-side publish. Dev servers run
*directly* in the sandbox (not via inner docker) are in the same
situation.

## Image layering = update strategy

Agent CLIs churn weekly; toolchains monthly; OS bases ~never. The stack
ships five flavors — `ai-opencode` (bare name), `ai-deepseek` (`-dsh`),
`ai-chamber` (`-ch`), `ai-pi` (`-pi`), and `ai-whiteboard`
(`-clean`) — with **identical toolchains** (node/typescript, rust,
python, go); four carry one baked agent stack, whiteboard is a clean
slate (bring your own ad-hoc). Stages are ordered by churn so a volatile
bump invalidates the least cache:

```
base          ubuntu digest-pinned, system tools, inner docker-ce, sysbox tweaks
  └ node-core     fnm + pinned Node LTS + tsc
                  (base + node-core are intermediate stages only — built
                  as dependencies, never tagged/exported as images)
      └ toolchains   rust (rustup+binstall) + python (uv+managed CPython) + go
          │          ↑ also shipped directly as ai-whiteboard (zero agents)
          ├ opencode   OpenCode TUI + baked opencode.json (Go + DeepSeek)  ← thin
          ├ deepseek   DeepSeek Harness web UI + baked web profile          ← volatile
          ├ chamber    OpenChamber web workspace (bundled OpenCode engine,
          │            same baked opencode.json)                            ← volatile
          └ pi         Pi coding agent TUI + baked agent config (DeepSeek
                       override; OpenCode Go catalog rewrite)               ← volatile
```

A `just bump-agents && just build` rebuilds only the four agent tails
(~1 min each with warm cache); the heavy toolchains layer is shared
beneath all flavors — including whiteboard, which IS that layer — and only
moves on monthly toolchain bumps. Agents get no runtime
magic — plain binaries on PATH plus a baked provider config (or plain env)
pointing at the credential gateway; per-CLI wiring lives in
[AGENT-CONFIG.md](AGENT-CONFIG.md). Versions are pinned in one file
(`docker-bake.hcl`) and refreshed by `scripts/bump.sh`; `just build` tags
each image `:latest` plus `:YYYYMMDD` so projects can pin known-good days.

Two conventions matter if you edit the Dockerfile:

- **Runtime tools never install under `/root/.config`, `/root/.local`,
  `/root/.dsh`, or `/root/.pi`** — those are volume paths; image content
  there is hidden after the first mount (volume shadowing). All
  installers point at `/usr/local/...`. The one deliberate exception is
  provider *config* for first-mount seeding: OpenCode's `opencode.json`
  (opencode + chamber flavors), the DSH web profile, and Pi's agent
  config (`models.json` + `settings.json`).
- **Build caches redirect to `/var/cache/build-targets`** (a volume on the
  VM's native ext4) via `CARGO_TARGET_DIR`, `GOCACHE`, `GOMODCACHE`,
  `npm_config_cache`, `UV_CACHE_DIR`. Never compile across the virtiofs
  `/workspace` mount: source syncs fine, but 10k-file incremental build I/O
  does not.

## Credential gateway

Pattern lifted from Docker sbx, self-hosted: sandboxes hold per-project
phantom tokens (`SANDBOX_OPENCODE_TOKEN`, `SANDBOX_DEEPSEEK_TOKEN` in
`~/.config/ai-sandbox-projects/<p>/.sandbox.env`) and gateway-routed base
URLs. The gateway is **protocol-blind**: it enforces an L7 method + path
allowlist per upstream, authenticates the project's phantom token
against `/run/ai-gateway/tokens.caddy`, strips the route prefix, forwards
the rest of the path to one fixed upstream, and swaps in the real key
from `/run/ai-gateway/secrets.env`. It does not know model ids and does
not translate OpenAI/Anthropic/Gemini payloads — those stay with the
harness and the upstream.

Two active routes, one per upstream:

- `/opencode-go/*` → `https://opencode.ai`. Each harness owns the
  per-model protocol choice; the origin serves every API family
  (`/v1/chat/completions`, `/v1/responses`, `/v1/messages`,
  `/v1/models/<id>:…`) through one Caddy block, so adding a Go model
  requires no gateway change. The OpenCode TUI points its catalog
  `opencode-go` provider at `/opencode-go/inference/go/v1`; the dsh web
  flavor reuses pi-ai's catalog provider, whose absolute base URLs the
  image build rewrites onto the same route; the chamber flavor's bundled
  engine reads the same baked `opencode.json` override as the TUI; the pi
  flavor's bundled pi-ai catalog is rewritten onto the same route at
  build time too (its CLI embeds the catalog in its bundle chunks, so the
  rewrite patches those chunks plus the pi-ai data file — a single
  provider `baseUrl` override would flatten the catalog's per-family
  base URLs). Pi's flavor additionally pins `PI_OFFLINE=1`: online, Pi
  would overlay a pi.dev catalog over the bundled one and silently undo
  that rewrite.
- `/deepseek/*` → `https://api.deepseek.com`. One route per upstream, not
  per harness: the DeepSeek Harness web flavor's OpenAI-compatible
  custom provider rides it, and so does the OpenCode flavor's baked
  endpoint-override of the catalog `deepseek` provider, and the pi
  flavor's baked `models.json` provider override — all point at
  `/deepseek/v1`.

The gateway listens only on the VM's docker0 bridge
(`host.docker.internal:4000`, never `127.0.0.1` — so Lima never exposes
`:4000` on macOS localhost); Caddy terminates plain HTTP, enforces L7
allowlists + per-project phantom tokens, injects the real key header, and
proxies over TLS upstream while writing scrubbed JSON audit logs to
`/var/log/ai-gateway/access.log`. For gateway-routed providers, real
keys exist on disk only on the Mac (`~/.ai-secrets/`) and in VM RAM
(`/run/ai-gateway/secrets.env`, root:root 0600, streamed from the Mac),
never on the VM disk or in any env visible to a sandbox. The commented
`/foo` block in `gateway/Caddyfile` is the gateway-isolated template for
a third-party provider; per-CLI usage is in
[AGENT-CONFIG.md](AGENT-CONFIG.md).

Why base-URL swapping and not a MITM proxy by default: zero CA management,
zero overhead on package traffic, deterministic routing; and every agent
in the set can be pointed at an OpenAI/Anthropic-compatible base URL.
MITM remains the escalation when a tool hardcodes a provider host or uses
interactive OAuth that a static key cannot replace.

Why Caddy: path routing, `map`-based phantom token verification, header
surgery, env-injected secrets, TLS verification/SNI on by default,
scrubbed structured JSON logging, zero-downtime `caddy reload` over its
admin Unix socket (`/var/lib/caddy/admin.sock`), and first-class
streaming/WebSocket pass-through. nginx cannot read env vars without a
render step (a second on-disk key copy), and its upstream TLS
verification defaults are the wrong way for a process injecting live
keys. The Caddyfile uses host-only upstreams; provider base paths are
carried by the harness base URL, so there are no `rewrite` tricks to
maintain. `caddy validate` runs during provisioning and before the
gateway starts or reloads.

## Registry mirror (and why image pulling repeats at all)

Docker inside this VM behaves exactly like docker on a Mac — and that is
precisely why the mirror exists. The subtlety is that an image cache is
**per-daemon, never per-machine**: it lives in each daemon's own
`/var/lib/docker`. On macOS you run ONE daemon (inside Docker
Desktop's/OrbStack's hidden utility VM), so every project shares one store
and `postgres:16` is downloaded exactly once, ever.

This stack deliberately runs **one daemon per sandbox** (that's the sysbox
isolation: private docker, private store, safe `docker compose up`). Docker
cannot share one image store across concurrent daemons — they corrupt each
other's locks/metadata, and sharing would re-couple projects — so each
inner daemon gets its own `/var/lib/docker` on a per-flavor named volume.
Consequence: proj-a's agent, proj-a-dsh's agent and proj-b's agent pulling
`postgres:16` means three downloads and three on-disk copies, because none
of the daemons can see another's store. (The OUTER side never duplicates:
the flavor images are built once on the outer daemon and all sandbox
containers share them copy-on-write. Only images pulled by INNER daemons
— test services like postgres/redis — repeat per project-flavor.)

The pull-through mirror (the `REGISTRY_IMAGE` pin in `vm/ai-box.yaml`,
step 5) deduplicates the **network**, not the disk: every daemon (outer
via `daemon.json`, inner via the entrypoint's `--registry-mirror`) pulls
through it, the first fetch of any image goes to Docker Hub, and all later
fetches by any project are served at local-disk speed. It also makes the
post-`vm-rebuild` warm-up cheap, since the mirror's cache dies with the VM
but refills once per image instead of once per project. Disk duplication
per project-flavor remains by design — the isolation you bought — and
`just purge <dead-project>[-dsh|-ch|-pi|-clean]` reclaims it.

## Ephemerality ladder

0. **APFS CoW snapshots (`just snapshot <p>`, `just rollback <p>`)** — `just up` (when
   not already running) and `just shell` snapshot `~/ai-projects/<p>` to
   `~/.ai-snapshots/<p>/<timestamp>/` (`cp -cR`, keeping the newest 3), and
   `just snapshot <p> [label]` creates manual mid-session checkpoints (never
   pruned by auto retention). Inspect diffs with `just rollback <p> --diff <snap>`,
   restore a single file/dir with `--path <relpath>`, or full-restore.
1. **`just shell <p>[-dsh|-ch|-pi|-clean]`** — new container each run: OS-level
   mutations (global packages, /etc, rogue cron) vanish; volumes persist.
2. **`just purge <p>[-dsh|-ch|-pi|-clean]`** — also deletes that flavor's volumes
   (inner images, caches, agent state; the `-dsh` form includes the
   `dsh-home` volume, the `-pi` form `pi-home`).
3. **`just nuke` / `vm-rebuild`** — VM deleted; survivors are exactly the
   things that live on the Mac (source, `~/.config/ai-sandbox-projects`,
   `~/.ai-snapshots`, secrets). The rebuild is minutes because everything
   else is code.

## Deliberately out of scope

Phase 2 ergonomics and defense-in-depth (including the shipped Caddy Web UI
proxy, `box share`/`unshare`, `box audit`, and remaining planned items) is
tracked in [ROADMAP.md](ROADMAP.md). Permanently out of scope:

- X11/VNC GUI (browser port-forwards + IDE attach-into-container cover the
  real needs — see BOOTSTRAP §IDEs & agent GUIs)
- multi-VM golden-image cloning (single-VM model made it moot)
- CI pipelines, multi-host fleets
