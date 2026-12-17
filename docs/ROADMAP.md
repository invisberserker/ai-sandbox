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

## Completed — Phase 2 Ergonomics

| Area | What shipped | Reference |
| --- | --- | --- |
| Caddy Web UI proxy & `-ch` suffix | Added `ai-webui.service` (`gateway/webui.Caddyfile` + `scripts/webui-sync.sh`) routing `http://<proj>-dsh.localhost:4080` and `http://<proj>-ch.localhost:4080` directly to container bridge IPs without publishing raw UI ports (`DSH_PORT`/`CHAMBER_PORT`), renamed `-chamber` to `-ch` (keeping image `ai-chamber`), and preserved `just expose` and `.sandbox.env` dev port windows | [COMMANDS.md](COMMANDS.md), [ARCHITECTURE.md](ARCHITECTURE.md) |
| Ephemeral host sharing | Added `box share <proj> <file>` / `box share <proj> -r <dir>` and `box unshare <proj> [item]` / `box unshare --all` staging regular non-symlink files read-only at `/mnt/shared-ro` via `/mnt/sandbox-cfg`, plus `shared` display in `box ls` | [COMMANDS.md](COMMANDS.md), [SECURITY.md](SECURITY.md) |
| Gateway audit log CLI | Added `box audit [proj] [-f] [-n N] [--denied] [--summary] [--raw]` with `kubectl logs -f`-style streaming and filtering over `/var/log/ai-gateway/access.log` | [COMMANDS.md](COMMANDS.md), [RUNBOOK.md](RUNBOOK.md) |
| Sandbox git-push & identity guardrails | Added default-deny `git push` inside sandboxes (`SANDBOX_ALLOW_GIT_PUSH=0` via `/usr/local/bin/git` + `/etc/gitconfig` `pushInsteadOf`), fixed `agent-git-auth` to write `GIT_AGENT_NAME`/`GIT_AGENT_EMAIL` to container-only `~/.gitconfig` at boot, and tightened `host/ai-git-guard.zsh` against repo-local `user.*`, `pushurl`, and embedded HTTP(S) credentials | [SECURITY.md](SECURITY.md), [HOST-SETUP.md](HOST-SETUP.md) |

---

## Phase 2 — Planned Defense-in-Depth

### 1. Opt-in domain-allowlisted egress (`nono proxy` or CONNECT egress proxy)

- **Goal:** Prevent prompt-injected agents on sensitive projects from
  exfiltrating workspace code to arbitrary internet hosts while avoiding
  MITM CA certificate headaches.
- **Proposed design:** Run a CONNECT-tunnel egress proxy (such as standalone
  `nono proxy` with `--network-profile developer`, `api.deepseek.com`,
  `opencode.ai`, DNS-rebinding/IMDS CIDR blocks, and optional runtime host
  approval) opt-in per project (`SANDBOX_EGRESS=allowlist`), keeping Caddy
  for LLM credential injection.
- **Architectural constraints / trade-offs:** Simply adding Docker
  `internal: true` to a sandbox network is **not** enough — an internal
  bridge has no default route, which breaks `host.docker.internal`
  (`docker0` `:4000` gateway and `:5000` registry mirror). Enforcing hard
  egress fail-closed requires either a dual-homed proxy/gateway sidecar
  bridging the internal sandbox network to `docker0`/internet, or VM-side
  `nftables` rules, plus explicit handling for inner `dockerd` image pulls,
  OpenChamber's outbound mobile relay, and SSH `git push` (port 22). Note
  also that interactive host approval can get clumsy quickly when agents
  run web searches or ad-hoc `curl` calls, so any enforcement needs low
  daily friction to be worth enabling.

### 2. In-container destructive-operation policy (`nono` / command guards)

- **Goal:** Block remaining high-blast-radius destructive tool invocations
  (such as unbounded `rm -rf` outside safe scratch paths) inside untrusted
  repos, even though the agent runs as UID 0 inside the user namespace.
  Sandboxes are ephemeral and baked agent configs
  (`/root/.config/opencode/opencode.json`,
  `/root/.dsh/profiles/web/cordis.patch.yml`, `/root/.pi/agent/*`) do not
  hold real secrets, so the focus is preventing accidental or injected
  destructive actions rather than locking down baked config files. (Remote
  `git push` lockdown and container-only git identity already shipped in
  Phase 2 above; note that hard cryptographic push prevention comes from
  keeping write SSH keys out of sandboxes or using read-only deploy keys.)
- **Proposed design:** Wrap agent invocations with per-command policies or
  `nono`/Landlock path guards that allow normal workspace edits and build
  tooling while blocking catastrophic destructive operations.
- **Architectural constraints / trade-offs:** Must preserve write access
  for `/workspace`, legitimate session state (`~/.local/share/opencode`,
  OpenChamber runtime state, DSH SQLite/session storage), build caches,
  and inner `docker` socket access without breaking toolchains.

---

## Lowest Priority / Deferred

### A. Mac-hosted credential gateway (optional tier-0 key isolation)

- **Goal:** Remove real API keys from VM RAM entirely so even a full VM
  kernel/root compromise cannot read `REAL_DEEPSEEK_API_KEY` or
  `REAL_OPENCODE_API_KEY`.
- **Proposed design:** Run the Caddy credential gateway as a Mac-side
  `launchd` service (optionally seeded from macOS Keychain / Touch ID or
  1Password CLI on interactive start), exposed into the VM over an
  explicit Lima reverse tunnel / Unix socket rather than VM memory.
- **Architectural constraints / trade-offs:** Very low practical security
  gain over VM-RAM tmpfs (`0600` root-only) relative to complexity;
  because `vm/ai-box.yaml` sets `networkOpts.hostLoopback: false`, traffic
  must ride a dedicated reverse-forwarded socket/port, and locked-screen
  scheduled `box activate` runs would require headless fallback.

### B. Subscription OAuth / Codex token sidecar

- **Goal:** Allow ChatGPT Plus / Codex subscription usage without placing
  long-lived refresh tokens inside sandboxes.
- **Proposed design:** Implement Version B (refresh-aware token sidecar on
  the VM publishing only short-lived access tokens) as detailed in
  [OPENAI-PLUS.md](OPENAI-PLUS.md).
- **Architectural constraints / trade-offs:** Deferred until an active
  subscription makes it relevant — upstream OAuth/token flows and Codex
  CLI token-reread behavior ([OPENAI-PLUS.md](OPENAI-PLUS.md)) are likely
  to evolve before then.

---

## Explicitly Out of Scope

See [ARCHITECTURE.md](ARCHITECTURE.md) §"Deliberately out of scope" for items
that remain permanently outside this project's design (X11/VNC desktop
GUIs, multi-VM golden-image cloning, CI/multi-host fleet orchestration).
