# Roadmap

Catalog of ideas postponed for future iteration, ordered by priority. For
what is already shipped and how it works, see [COMMANDS.md](COMMANDS.md),
[ARCHITECTURE.md](ARCHITECTURE.md), and [SECURITY.md](SECURITY.md).

---

## Medium-Low — Defense-in-Depth

### 1. Opt-in domain-allowlisted egress (`nono proxy` or dual-homed CONNECT sidecar)

- **Goal:** Prevent prompt-injected agents on sensitive projects from
  exfiltrating workspace code to arbitrary internet hosts while avoiding
  MITM CA certificate headaches.
- **Proposed design:** Run a non-MITM HTTP CONNECT egress proxy (such as
  standalone `nono proxy` with `--network-profile developer` or an
  `ai-jail`-style CONNECT proxy, with DNS-rebinding/IMDS CIDR blocks) opt-in
  per project (`SANDBOX_EGRESS=allowlist`), keeping Caddy for LLM credential
  injection.
- **Architectural constraints / trade-offs:** Simply adding Docker
  `internal: true` to a sandbox network is **not** enough — an internal
  bridge has no default route, which breaks `host.docker.internal`
  (`docker0` `:4000` gateway and `:5000` registry mirror). The cleanest
  fail-closed pattern without VM `nftables` surgery or MITM CA certs is a
  **dual-homed egress sidecar** attached to both the `internal: true` sandbox
  network and the outer bridge, forwarding `:4000`/`:5000` plus allowlisted
  `CONNECT` domains. Still requires explicit handling for inner `dockerd`
  image pulls, OpenChamber's outbound mobile relay, and SSH `git push`
  (port 22), and interactive host approval can add daily friction during web
  searches or ad-hoc `curl` calls.

### 2. In-container destructive-operation policy (`nono` / Landlock / agent hooks)

- **Goal:** Block remaining high-blast-radius destructive tool invocations
  (such as unbounded `rm -rf` outside safe scratch paths) inside untrusted
  repos, even though the agent runs as UID 0 inside the user namespace.
- **Proposed design:** Pair hard kernel floors (`MNT_LOCKED` mounts + optional
  `nono`/Landlock path guards) with **agent-semantic guardrails** (OpenCode's
  `permission` rules in baked `opencode.json` + a lightweight Pi extension hook
  under `/root/.pi/agent/extensions`) so models get clear, actionable refusals
  instead of cryptic `EPERM` retry loops.
- **Architectural constraints / trade-offs:** Must preserve write access for
  `/workspace`, legitimate session state (`~/.local/share/opencode`,
  OpenChamber runtime state, DSH SQLite/session storage), build caches, and
  inner `docker` socket access without breaking toolchains.

### 3. Gateway burst circuit-breaker & emergency `box freeze`

- **Goal:** Bound API allowance burn from a runaway unattended agent loop
  without destroying live forensic state.
- **Proposed design:** A lightweight VM systemd watcher tailing
  `/var/log/ai-gateway/access.log` to enforce per-project `SANDBOX_MAX_RPM` /
  `SANDBOX_MAX_REQ_HOUR` ceilings (auto-revoking the project's token in
  `/run/ai-gateway/tokens.caddy` via `admin.sock`), plus an optional
  `box freeze` / `unfreeze` kill switch (`docker pause` + token revocation).
- **Trade-offs:** Adds a new VM background daemon and rare-use CLI verbs;
  existing `ALLOW_*=0` and `box clean` suffice for normal daily use.

---

## Low — Dynamic-Workflow & Power-User Ideas

### 4. Ephemeral `overlayfs` workspace (`--overlay` / `diff` / `apply`)

- **Goal:** Run agents on untrusted external repos or speculative refactors
  without touching `~/ai-projects/<proj>` until changes are reviewed (with
  native VM ext4 write speeds).
- **Proposed design:** Mount `/mnt/projects/<proj>` read-only at
  `/mnt/workspace-ro` with a VM-local `overlayfs` upperdir on `/workspace`,
  paired with `diff` / `apply` / `discard` lifecycle handling.
- **Trade-offs:** Significant mount/whiteout lifecycle complexity; APFS
  snapshots + `box rollback` + git already cover undo for trusted projects.

### 5. Per-flavor parallel `git worktree` support

- **Goal:** Run multiple flavors (e.g. OpenCode and Pi) **simultaneously** on
  the same repo on separate branches without colliding in `/workspace`.
- **Proposed design:** Opt-in `box up <proj>-pi --branch <name>` creating and
  mounting an isolated `git worktree` (or APFS CoW clone) per flavor, with
  cleanup on `clean`/`purge`.
- **Trade-offs:** Extra worktree `.git`-pointer and cleanup plumbing; only
  pays off when regularly racing multiple agents concurrently on one repo.

### 6. Generic non-LLM Caddy routes & Keychain / 1Password secret seeding

- **Goal:** Isolate third-party REST API tokens (GitHub read-only `GET`,
  Linear, Sentry, search APIs) behind Caddy phantom tokens and avoid plaintext
  keys in `~/.ai-secrets/ai-gateway.env`.
- **Proposed design:** Declarative `/ext/<service>/*` Caddy routes with method
  allowlists, plus optional `keychain:<service>` / `op://…` lookup in
  `scripts/seed-secrets.sh` (keeping Caddy in VM RAM unchanged).
- **Trade-offs:** `gateway/Caddyfile` already provides a commented `/foo/*`
  template for one-off routes, and Keychain/1Password prompts can complicate
  unattended post-reboot `box activate` runs.

### 7. Opt-out inner Docker (`SANDBOX_DOCKER=0`) & nested `bwrap` (`mcp-jail`)

- **Goal:** Shave boot time / ~100–150 MB RAM on repos that never need Docker,
  and micro-sandbox untrusted third-party MCP servers inside Sysbox using
  nested `bubblewrap` (stripping phantom tokens, hiding `/var/run/docker.sock`,
  enforcing `--new-session` / `--die-with-parent`).
- **Trade-offs:** Negligible RAM impact on a 16 GiB VM and breaks uniform
  every-sandbox-has-Docker expectations; `mcp-jail` only matters if running
  untrusted third-party MCP servers.

### 8. Direct `tmux` attach (`box attach -t`), command exec (`-- <cmd>`), & headless `box run`

- **Goal:** One-hop entry into an in-sandbox `tmux` session (`tmux new -A -s
  agent`), one-off command execution, or scripted non-interactive prompts
  (`pi -p` / `opencode run`) in ephemeral containers.
- **Trade-offs:** Plain `box attach` + manual `attach` alias is intuitive for
  interactive TUI work, and there is no CI / headless automation workflow
  requiring `box run` today.

### 9. Policy dry-run (`box inspect`) & `box new --profile <strict|dev|yolo>`

- **Goal:** Preview resolved mounts/limits/routes (plus lint `.ai.env` for
  accidentally pasted real keys or `PATH=` overrides) before boot, and
  scaffold `.sandbox.env` posture presets on `box new`.
- **Trade-offs:** Adds CLI surface better handled by `box ls` posture badges
  and readable `.sandbox.env` comments for a personal project count.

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
