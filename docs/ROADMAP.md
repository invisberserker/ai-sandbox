# Roadmap

Where `ai-sandbox` stands today and what is planned next to raise isolation
depth and daily ergonomics without giving up multi-flavor workflows or
protocol-blind gateway simplicity.

## Completed — Phase 1 Foundation

| Area | What shipped | Reference |
| --- | --- | --- |
| Workspace control-plane isolation | Moved `.sandbox.env` and `.ai.env` out of writable `/workspace` to `~/.config/ai-sandbox-projects/<name>/` (mounted read-only at `/mnt/sandbox-cfg`); validated names/tags and removed `Justfile` shell interpolation | [COMMANDS.md](COMMANDS.md), [ARCHITECTURE.md](ARCHITECTURE.md) |
| RAM-only gateway secrets | Dropped the `/mnt/secrets` VM mount and `/etc/ai-gateway/secrets.env` disk copy; `vm-up` / `seed-secrets` stream keys over SSH into `/run/ai-gateway/secrets.env` (`0600` tmpfs) | [SECURITY.md](SECURITY.md), [BOOTSTRAP.md](BOOTSTRAP.md) |
| Gateway L7 fence & phantom tokens | Dropped `127.0.0.1:4000` bind, enforced inference-only `GET`/`POST` path allowlists, generated per-project phantom tokens + `ALLOW_*` toggles with graceful reloads over `/var/lib/caddy/admin.sock`, and added scrubbed JSON audit logs (`/var/log/ai-gateway/access.log`) | [SECURITY.md](SECURITY.md), [RUNBOOK.md](RUNBOOK.md) |
| Container & workspace safety nets | Added `ulimits: { core: 0 }`, automatic APFS copy-on-write snapshots before `up`/`shell` (`~/.ai-snapshots/`), and `just rollback` | [COMMANDS.md](COMMANDS.md) |
| Mac-side `.git` & CLI ergonomics | Added `host/ai-git-guard.zsh`, `host/ai-sandbox.gitconfig` (`[includeIf]`), and the `box` shim (`bin/box` → `~/.dev/box`) + zsh completion | [HOST-SETUP.md](HOST-SETUP.md) |

---

## Phase 2 — Planned Defense-in-Depth & Ergonomics

### 1. Opt-in domain-allowlisted egress (`nono proxy` or CONNECT egress proxy)

- **Goal:** Prevent prompt-injected agents on sensitive projects from
  exfiltrating workspace code to arbitrary internet hosts while avoiding
  MITM CA certificate headaches.
- **Proposed design:** Run a CONNECT-tunnel egress proxy (such as standalone
  `nono proxy` with `--network-profile developer`, `api.deepseek.com`,
  `opencode.ai`, DNS-rebinding/IMDS CIDR blocks, and interactive runtime
  host approval) opt-in per project (`SANDBOX_EGRESS=allowlist`), keeping
  Caddy for LLM credential injection.
- **Architectural constraints / trade-offs:** Simply adding Docker
  `internal: true` to a sandbox network is **not** enough — an internal
  bridge has no default route, which breaks `host.docker.internal`
  (`docker0` `:4000` gateway and `:5000` registry mirror). Enforcing hard
  egress fail-closed requires either a dual-homed proxy/gateway sidecar
  bridging the internal sandbox network to `docker0`/internet, or VM-side
  `nftables` rules, plus explicit handling for inner `dockerd` image pulls,
  OpenChamber's outbound mobile relay, and SSH `git push` (port 22).

### 2. Mac-hosted credential gateway (optional tier-0 key isolation)

- **Goal:** Remove real API keys from VM RAM entirely so even a full VM
  kernel/root compromise cannot read `REAL_DEEPSEEK_API_KEY` or
  `REAL_OPENCODE_API_KEY`.
- **Proposed design:** Run the Caddy credential gateway as a Mac-side
  `launchd` service (optionally seeded from macOS Keychain or 1Password
  CLI on interactive start), exposed into the VM over an explicit Lima
  reverse tunnel / Unix socket rather than VM memory.
- **Architectural constraints / trade-offs:** Because `vm/ai-box.yaml` sets
  `networkOpts.hostLoopback: false` to block sandboxes from reaching
  Mac localhost services, the VM cannot call `host.lima.internal:4000`;
  traffic must ride a dedicated reverse-forwarded socket/port scoped only
  to the VM gateway. If paired with macOS Keychain, locked-screen
  scheduled `box activate` runs would require Keychain unlock or keeping
  `~/.ai-secrets/ai-gateway.env` (`0600` under FileVault) as the headless
  fallback.

### 3. Caddy reverse proxy for `-dsh` and `-chamber` Web UIs

- **Goal:** Replace per-project port juggling (`DSH_PORT=3080/3081`,
  `CHAMBER_PORT=3090/3091`) and in-container `CHAMBER_UI_PASSWORD` with
  named local origins (`https://<proj>-dsh.localhost`,
  `https://<proj>-chamber.localhost`) and VM-side authentication outside the
  sandbox's control.
- **Proposed design:** Route Web UI traffic through a VM-side Caddy virtual
  host with VM-managed auth cookies/basic auth and optional local TLS.
- **Architectural constraints / trade-offs:** `vm/ai-box.yaml` forwards
  guest `0.0.0.0:1024-65535` (and Lima auto-forwards guest `127.0.0.1`)
  directly to macOS `127.0.0.1`. Fronting `-dsh`/`-chamber` with Caddy
  only improves the auth boundary if raw container port publishing is
  replaced by Caddy reaching the container over its compose network (or an
  internal-only VM interface not forwarded by Lima).

### 4. In-container capability sandboxing (`nono` / Landlock on Linux 6.8)

- **Goal:** Protect baked agent configurations and stop destructive tool
  invocations inside high-risk/untrusted repos even though the agent runs
  as UID 0 inside the user namespace.
- **Proposed design:** Install `nono` (using Linux 6.8's Landlock ABI v4+)
  inside the container images to wrap agent launches with read-only locks on
  `/root/.config/opencode/opencode.json`,
  `/root/.dsh/profiles/web/cordis.patch.yml`, and `/root/.pi/agent/*`, plus
  per-command policies blocking destructive operations.
- **Architectural constraints / trade-offs:** Must preserve write access
  for legitimate session state (`~/.local/share/opencode`, OpenChamber
  runtime state, DSH SQLite/session storage) and inner `docker` socket
  access without breaking toolchains.

### 5. Ephemeral single-file host sharing (`box share <proj> <file>`)

- **Goal:** Feed an external screenshot, PDF, or spec from outside
  `~/ai-projects/<proj>` into `-dsh` or `-chamber` without copying it into
  the repo or broadening Lima's `virtiofs` mounts.
- **Proposed design:** A host-side `box share <proj> <file>` command that
  validates the source is a regular non-symlink file, copies it into a
  per-project staging directory under `~/.config/ai-sandbox-projects/<proj>/shared/`,
  and exposes it read-only inside the sandbox (e.g. `/mnt/shared-ro`).
- **Architectural constraints / trade-offs:** Requires a deterministic
  cleanup path (`clean` / `unshare`) so sensitive host files don't linger
  across sessions.

### 6. Audit log CLI (`box audit [proj]`)

- **Goal:** Make `/var/log/ai-gateway/access.log` effortless to inspect
  from the Mac without remembering `limactl shell ... | jq` pipelines.
- **Proposed design:** Add `box audit [proj] [-f]` to summarize per-project,
  per-provider request counts, surface `401`/`403` denials, or stream live
  JSON entries formatted cleanly.
- **Architectural constraints / trade-offs:** Thin read-only wrapper over
  `limactl shell "$vm" -- sudo tail` / `jq`; zero impact on VM runtime.

### 7. Subscription OAuth / Codex token sidecar

- **Goal:** Allow ChatGPT Plus / Codex subscription usage without placing
  long-lived refresh tokens inside sandboxes.
- **Proposed design:** Implement Version B (refresh-aware token sidecar on
  the VM publishing only short-lived access tokens) as detailed in
  [OPENAI-PLUS.md](OPENAI-PLUS.md).
- **Architectural constraints / trade-offs:** Depends on Codex CLI's
  token-reread behavior vs in-memory caching (see the validation checklist
  in [OPENAI-PLUS.md](OPENAI-PLUS.md)).

---

## Explicitly Out of Scope

See [ARCHITECTURE.md](ARCHITECTURE.md) §"Deliberately out of scope" for items
that remain permanently outside this project's design (X11/VNC desktop
GUIs, multi-VM golden-image cloning, CI/multi-host fleet orchestration).
