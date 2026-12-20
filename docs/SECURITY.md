# Security model

## What this design defends against

The threat is a **competent-but-confused or injected coding agent** doing
damage: rm-rf'ing the workspace, exfiltrating credentials it can reach,
installing persistence, or hammering shared resources. The model is
containment + credential isolation, not intrusion detection.

## The four walls

| # | Wall | Stops | Doesn't stop |
| --- | --- | --- | --- |
| 0 | Scoped virtiofs mounts: the VM sees only `~/ai-projects` (writable), `~/.config/ai-sandbox-projects` (read-only), and the relocated live `ai-sandbox` repo at `/mnt/ai-sandbox-repo` (read-only) | Any access to `~/.ssh`, `~/.aws`, `~/.ai-secrets`, browser profiles, the rest of the Mac filesystem; agents in `/workspace` tampering with `.sandbox.env`/`.ai.env` (resource caps, ports, startup env) or the live control plane (`Justfile`/`scripts/`) | Damage *within* ~/ai-projects — commit often |
| 1 | sysbox user namespace: sandbox root = unprivileged UID on the VM; no `privileged:true` anywhere | VM takeover from a sandbox; one sandbox touching another's processes/sockets | Resource abuse (handled by wall 3) |
| 2 | Private inner dockerd per sandbox | `docker system prune` etc. hitting other projects; sibling-container port collisions | Anything happening *inside* its own docker |
| 3 | Per-sandbox cgroup ceilings (`cpus`, `mem_limit`, `pids_limit`) + `ulimits.core=0` | One agent starving the shared VM pool; fork bombs; core dumps leaking in-memory tokens/session data | Slow, legal-but-heavy builds |

Resource ceilings default to 4 CPU / 8 GB / 2048 PIDs per sandbox — tune
per project in its `.sandbox.env`, remembering they all share the VM's
pool.

## Credential isolation

The gateway is a **protocol-blind key swapper**. It holds the real keys,
strips a route prefix, forwards the native path to one upstream, and
replaces the dummy `Authorization` value. It does not parse model ids or
translate OpenAI/Anthropic/Gemini payloads.

```
OpenCode TUI / DSH web (sandbox)              VM root namespace
  dummy key + gateway base URL  ──────►  Caddy :4000
                                          /opencode-go → opencode.ai
                                          /deepseek    → api.deepseek.com
                                          inject real Authorization
                                                │ TLS verify upstream
                                                ▼
                                       provider APIs
```

| Flavor | What the sandbox holds | Gateway route | Upstream |
| --- | --- | --- | --- |
| opencode | Per-project phantom `OPENCODE_API_KEY` (`oc_sk_<hex>`) & `DEEPSEEK_API_KEY` (`sk-<hex>`); baked `opencode.json` endpoint-overrides the catalog `opencode-go` provider to `/opencode-go/inference/go/v1` and the catalog `deepseek` provider to `/deepseek/v1` | `/opencode-go`, `/deepseek` | OpenCode Console (`https://opencode.ai/inference/go/v1`); DeepSeek official (`https://api.deepseek.com`) |
| deepseek | Per-project phantom `DEEPSEEK_API_KEY` & `OPENCODE_API_KEY`; baked DSH profile routes the DeepSeek custom provider at `/deepseek/v1` and the catalog `opencode-go` provider at `/opencode-go/...` (pi-ai base URLs rewritten at image build) | `/deepseek`, `/opencode-go` | `https://api.deepseek.com`; OpenCode Console (`https://opencode.ai/inference/go/v1`) |
| chamber | same phantom tokens and baked `opencode.json` endpoint overrides as opencode (its bundled OpenCode engine reads that config) | `/deepseek`, `/opencode-go` | `https://api.deepseek.com`; OpenCode Console (`https://opencode.ai/inference/go/v1`) |
| pi | Per-project phantom `DEEPSEEK_API_KEY` & `OPENCODE_API_KEY`; baked `models.json` overrides the catalog `deepseek` provider onto `/deepseek/v1`, and the image build rewrites the bundled pi-ai `opencode-go` catalog URLs onto `/opencode-go/...` | `/deepseek`, `/opencode-go` | `https://api.deepseek.com`; OpenCode Console (`https://opencode.ai/inference/go/…` per family) |
| whiteboard (`-clean`) / ad-hoc | Per-project phantom `OPENAI_API_KEY` (mirrors `DEEPSEEK_API_KEY`) | `/deepseek` | DeepSeek official |

Properties (for gateway-routed providers):

- `env`, `/proc/self/environ`, memory dumps, config files — all yield
  per-project phantom tokens. Real keys transit only the VM's root
  namespace.
- **L7 method + path allowlists**: `/opencode-go/*` forwards only
  `GET`/`POST` under `/opencode-go/inference/go/*`; `/deepseek/*` forwards
  only `GET`/`POST` under `/v1/*`, `/beta/*`, `/anthropic/*` (account/billing
  endpoints like `/user/balance` return `403`).
- **Per-project phantom tokens + route toggles**: `box new` generates
  project-scoped `SANDBOX_OPENCODE_TOKEN` and `SANDBOX_DEEPSEEK_TOKEN`
  values in `~/.config/ai-sandbox-projects/<project>/.sandbox.env` and
  auto-syncs them to `/run/ai-gateway/tokens.caddy` (gracefully reloaded
  via Caddy's admin Unix socket). Requests with a missing or unknown
  token fail with `401 ai-gateway: ...`. Set `ALLOW_OPENCODE_GO=0` or
  `ALLOW_DEEPSEEK=0` in `.sandbox.env` to revoke a route per project.
- **Docker-bridge-only binding**: Caddy binds only `{$DOCKER_GATEWAY}`
  (never `127.0.0.1`), so Lima never exposes `:4000` on macOS localhost.
- **Structured audit log**: `/var/log/ai-gateway/access.log` records
  JSON lines with `project`, `provider`, `method`, `uri`, `status`,
  `duration`, and `size`, with `Authorization`, `X-Api-Key`,
  `X-Goog-Api-Key`, and `Cookie` headers scrubbed before writing.
- The gateway **default-denies** (`403`) anything not on a provider route
  — a misconfigured CLI fails loudly instead of quietly bypassing.
- Real keys exist on disk ONLY on the Mac at
  `~/.ai-secrets/ai-gateway.env` (`0600`, outside any repo and never
  mounted into the VM). `box vm-up` and `box seed-secrets` stream them
  over SSH into RAM-only tmpfs (`/run/ai-gateway/secrets.env`, `0600`
  `root:root`) inside the VM. Neither is bind-mounted into any sandbox —
  sandboxes see only their `~/ai-projects/<project>` subdirectory.
- OpenCode Go's protocol/model routing happens inside the TUI and Console,
  not in Caddy. One route covers Chat Completions, Responses, Anthropic
  Messages and Gemini; there is no per-model gateway surface to keep in
  sync.

### Third-party providers in the OpenCode flavor

Two modes, deliberately:

1. **Gateway-isolated** — add one route per provider origin (the commented
   `/foo` template in `gateway/Caddyfile`) and a dummy key. The real key
   stays on the VM. Use this for keys you care about.
2. **Direct BYOK** — use OpenCode's native `/connect` or provider config
   with the real key. This is the escape hatch for one-off providers,
   OAuth-only providers, or endpoints that cannot use a custom base URL.
   The key then lives in the sandbox and is exfiltratable; that is the
   trade-off.

### DSH web UI

The DeepSeek Harness flavor runs its web UI **inside the sysbox sandbox**.
No raw container UI port is published on VM loopback; instead, the VM-side
Caddy Web UI proxy (`ai-webui.service` on `127.0.0.1:4080`, forwarded by
Lima to macOS `localhost:4080`) routes `http://<p>-dsh.localhost:4080` to
the container over its compose network. The VM remains agent-less.

- The real DeepSeek key is on the VM only; DSH holds the dummy.
- The DSH UI is reachable by anything that can reach the Mac's localhost
  and by anyone with local access to the Mac. Protect the Mac account;
  stop the container (`box clean <p>-dsh`) when not in use.
- DSH's `--trusted-host` fence accepts `<p>-dsh.localhost:4080`; it does
  not add authentication by itself. Use `box open <p>-dsh` (copies the
  `/?token=…` link to clipboard; or check `box logs <p>-dsh`).

### OpenChamber web UI

The chamber flavor runs the OpenChamber workspace (plus the OpenCode
server it manages) **inside the sysbox sandbox**, same posture: routed by
the VM-side Caddy Web UI proxy (`http://<p>-ch.localhost:4080`, with no
raw UI port published on VM loopback), while the VM stays agent-less.

- The launcher binds `0.0.0.0` INSIDE the sandbox (so Caddy can connect
  over the compose bridge network), so the UI password is mandatory and
  always set: generated per boot and printed to the startup log
  (`box open <p>-ch` copies it automatically, or `box logs <p>-ch`), or
  a stable one via `CHAMBER_UI_PASSWORD` in `.sandbox.env`.
- OpenChamber rotates and holds its bundled OpenCode server's password
  itself (never typed by anyone) and persists its JWT secret under
  `~/.config/openchamber` on the home-config volume.
- **Mobile pairing rides OpenChamber's relay, and the relay cannot read
  the traffic**: the sandbox keeps a single OUTBOUND connection; devices
  and server agree on keys directly; the (default vendor-run) relay
  forwards sealed frames and sees only connection metadata. Per-device
  tokens are revocable in Settings → Remote Instances. A self-hosted
  relay (`OPENCHAMBER_RELAY_URL` in the project's `.ai.env`) removes the
  vendor-metadata share entirely; the relay software is FSL-1.1
  source-available. Direct same-Wi-Fi pairing does not exist behind the
  Lima VM's NAT — the relay is the intended path.
- Browser/PWA access over the proxied localhost origin is plain HTTP
  local-loopback, same trust level as the DSH UI: protect the Mac
  account; `box clean <p>-ch` when not in use.

### Telemetry floor

Usage reporting and update-check traffic are off **by posture**, set in
the shared compose environment (`sandbox/compose.sandbox.yaml`) so every
flavor gets it and no real key or per-project knob is involved:

- `DO_NOT_TRACK=1` — the ecosystem convention; OpenChamber's documented
  opt-out (anonymous usage reports + update checks), also honored by the
  OpenCode v2 binary's traffic classifier.
- `DISABLE_TELEMETRY=1` — OpenCode v2's own switch (verified in the
  shipped binary: either var moves it to "no-telemetry").
- `DSH_TELEMETRY_MODE=DISABLED` — DSH's documented off switch for the
  session-telemetry OTLP exporter its base profile mounts (upstream
  default `FEEDBACK_ONLY`: nothing leaves without an explicit
  `/feedback`; the env makes it `DISABLED`). Product analytics is
  Desktop-only and never mounted by the web profile at all.
- DSH's **other** upload path has no env switch and is pinned off in
  the baked web profile instead: upstream defaults
  `dsh-session-log-deepseek` to enabled, embedding up to 8 MiB of
  canonical session events in a `dsh_session_log` field on every
  official DeepSeek API request — the Settings → General → "Upload
  Session Log when using the official model API" switch. The gateway
  forwards request bodies verbatim, so a sandboxed DSH must not
  contribute one (it only fires through the official `deepseek-official`
  route, which the baked profile hides unless BYOK'd — the pin removes
  even that path). The baked
  `images/rootfs/root/.dsh/profiles/web/cordis.patch.yml` sets it to
  `enabled: false`, which outranks the shipped default AND the settings
  switch (a conflicting UI write is rejected). Opt back in by editing
  that file on the project's dsh-home volume.
- The baked `opencode.json` (opencode + chamber flavors) sets
  `"update": "disable"` — no update-check phone-home from a CLI whose
  version is pinned by the image anyway.
- `PI_OFFLINE=1` (pi flavor, pinned in `sandbox/compose.pi.yaml`'s
  environment so a project's `.ai.env` cannot unset it) — disables
  Pi's pi.dev version check, model-catalog refresh and self-update
  network paths; the baked pi `settings.json` also sets
  `enableAnalytics: false`. The offline pin is additionally
  route-load-bearing (a refreshed pi.dev catalog would undo the
  gateway rewrite of the OpenCode Go URLs) — see
  [AGENT-CONFIG.md](AGENT-CONFIG.md) → "Flavor: pi".

Opting back in means editing the compose file — deliberately not a
per-project knob.

### Subscription OAuth (archived)

The shared `ai-identity` volume for Claude Code / Codex subscription
logins was removed: it put real long-lived refresh tokens inside the
sandbox and shared one auth file across concurrent projects. The design,
costs, and restore notes are in [ARCHIVE.md](ARCHIVE.md). Prefer
`claude setup-token` + a gateway route for Claude. For Codex / ChatGPT
subscriptions, the two designs (scoped shared volume vs refresh-aware
token sidecar) are written up in [OPENAI-PLUS.md](OPENAI-PLUS.md).

## Git auth

Default posture: **sandboxes commit locally; you verify and push from the
Mac.** Two layers enforce this:

1. **Cryptographic boundary (hard wall):** Mac `~/.ssh`, `SSH_AUTH_SOCK`,
   and Keychain are never mounted into the VM or sandbox. Without a
   write-enabled key in `.ai.env` (or an embedded HTTPS PAT in
   `.git/config`), any remote push is rejected server-side by the forge.
   If an agent needs `git fetch`/`pull` on a private repo without push
   rights, register a **read-only Deploy key** on GitHub and put it in
   `GIT_SSH_KEY_B64` while keeping `SANDBOX_ALLOW_GIT_PUSH=0` — GitHub
   enforces no-push server-side even against UID 0 inside the container.
2. **In-container `git push` guardrail (default-deny):** Images bake a
   `/usr/local/bin/git` wrapper plus `/etc/gitconfig`
   `url."sandbox-push-disabled://".pushInsteadOf` rewrites (`https://`,
   `http://`, `ssh://`, `git@`, `git://`) so `git push`, aliases, and
   direct `/usr/bin/git push` calls fail loudly unless
   `SANDBOX_ALLOW_GIT_PUSH=1` is set in the project's read-only
   `~/.config/ai-sandbox-projects/<p>/.sandbox.env`.

**Container-only commit identity (no `.git/config` pollution):** Every
sandbox gets `AI <nonexistent@nullptr.com>` applied to container-local
`/root/.gitconfig` by default (via image `ENV` + `agent-git-auth` at boot,
even without `.ai.env` or `GIT_SSH_KEY_B64`). Never touches
`/workspace/.git/config`, so Mac-side commits keep your real author identity.
Set `GIT_AGENT_NAME` and/or `GIT_AGENT_EMAIL` in `.ai.env` only to override
the defaults for a project (Compose `env_file` beats image `ENV`).

**In-workspace kernel-locked masks (`MNT_LOCKED`):** At container start, `scripts/compose-masks.sh` emits a transient Compose override so outer `dockerd` applies `MNT_LOCKED` bind mounts (un-unmountable even by UID 0 inside Sysbox):
- **Read-only `.git/hooks`** (`SANDBOX_PROTECT_GIT_META=1`, default on when `.git/` exists): mounts `/workspace/.git/hooks` read-only while keeping `/workspace/.git/config` writable for normal remote/tracking operations. Protects macOS GUI Git clients and IDEs alongside `host/ai-git-guard.zsh`, and blocks accidental `rm -rf .git` via `EBUSY`.
- **Secret file masking** (`SANDBOX_MASK=default`): bind-mounts a read-only 0-byte file over `.env` / `.env.*` (excluding `.env.example`, `.env.sample`, `.env.template`, `.env.dist`, `.env.schema`) and common secret files (`*.pem`, `*.key`, `*.p12`, `*.pfx`, `*.jks`, `*.keystore`, `*credentials*.json`, `*service-account*.json`). Set `SANDBOX_MASK=none` to disable or `+*.ext` to extend in `.sandbox.env`.

**Mac-side `.git` guard:** Because `/workspace/.git` is writable inside
sandboxes, install the Mac-side `git` guard and `[includeIf]` config from
[HOST-SETUP.md](HOST-SETUP.md). It blocks tampered hooks/command keys,
repo-local `user.name`/`user.email`, `remote.*.pushurl`/`push`,
`branch.*.pushremote`, and remote URLs containing embedded HTTP(S)
credentials when you run `git` on the Mac.

### YOLO / agent-managed git (push & merge from sandbox)

For throwaway or autonomous ("YOLO") projects where you want the agent
to push branches, open PRs, or merge on the remote without manual
Mac-side review, you must enable **both** the guardrail unlock and a
scoped SSH key:

1. **Create & register a write-enabled SSH key:**
   - Generate a dedicated key on your Mac:
     ```bash
     ssh-keygen -t ed25519 -f ~/.ssh/agent_ed25519 -C "ai-sandbox: <proj>"
     ```
   - Register the `.pub` key on GitHub under **`<repo> → Settings →
     Deploy keys → Add deploy key`** with **Allow write access** checked
     (scopes push rights to that single repo — unlike **Account SSH
     keys** under `github.com/settings/keys`, which grant read/write
     across every repo on your account).
2. **Unlock `git push` in `~/.config/ai-sandbox-projects/<proj>/.sandbox.env`:**
   ```bash
   SANDBOX_ALLOW_GIT_PUSH=1
   ```
   (`docker-entrypoint.sh` strips `/etc/gitconfig`'s `pushInsteadOf`
   block at boot and `/usr/local/bin/git` passes straight through.)
3. **Add the key (and optional identity override) in `~/.config/ai-sandbox-projects/<proj>/.ai.env`:**
   ```bash
   GIT_SSH_KEY_B64=<output of: base64 < ~/.ssh/agent_ed25519 | tr -d '\n'>
   # Optional overrides (default: AI / nonexistent@nullptr.com):
   # GIT_AGENT_NAME=agent
   # GIT_AGENT_EMAIL=agent@example.com
   ```
4. **Restart the sandbox and use an SSH remote:**
   ```bash
   box clean <proj>-<flavor> && box up <proj>-<flavor>
   ```
   Inside the sandbox, verify:
   ```bash
   git remote -v                        # must be git@github.com:<owner>/<repo>.git
   git ls-remote origin                 # proves key + remote + repo access
   ```

*(Middle ground: if a private repo only needs in-sandbox `git fetch`/`pull`
with zero push risk, register the Deploy key with **Allow write access**
unchecked and keep `SANDBOX_ALLOW_GIT_PUSH=0`.)*

Two caveats. `.sandbox.env` and `.ai.env` are read at container start —
always restart an `up` sandbox (`box clean <proj>-<flavor> && box up <proj>-<flavor>`)
after editing them (`box shell` picks them up on the next run). And
GitHub-side branch protection rejects direct pushes to protected
branches — allow them for this flow, or have the agent work on feature
branches.

What a prompt-injected agent gains: push access to whatever the key
covers, without review. Mitigate with per-repo deploy keys, branch
protection on the receiving repo, and opting in only projects whose
AGENTS.md/SPEC.md you actually trust.

The rest of the ladder, in ascending exposure:

2. Mac ssh-agent forwarding (commented block in
   `sandbox/compose.sandbox.yaml`): convenient, but a rogue agent can
   *use* any loaded key (sign, authenticate) without reading key
   material. Per-project trust decision.
3. HTTPS PAT in env — no. That's a real account credential inside a
   sandbox.

## Egress posture (honest scope)

Default: **open egress from sandboxes** (registries, docs, provider APIs
via the gateway). Agents doing real work need the internet; an allowlist
tight enough to be safe is tight enough to break them. Two egress paths
are closed by default:

- **Sandbox → Mac localhost.** Lima's user-mode network would otherwise
  map the Mac's loopback into the guest as `host.lima.internal`
  (192.168.5.2) — a path from any sandbox to unauthenticated dev services
  on your Mac's localhost. `vm/ai-box.yaml` sets
  `networkOpts.hostLoopback: false` (lima ≥ 2.3, vz) to close it; DNS,
  outbound access and `limactl shell` keep working.
- **Sandbox → Mac filesystem.** Only the project bind mount exists
  (wall 0); there is no docker.sock mount, no ssh-agent socket, no
  home sharing.

If you need exfiltration control for a specific project beyond that, the
ladder:

1. Per-project: drop a `DOCKER-USER`-style constraint — not available per
   sandbox netns; skip.
2. VM-wide: run the mitmproxy pattern — `mitmdump` on the VM root ns,
   CA cert baked into an image build-arg variant, `HTTPS_PROXY` set in
   that project's `.ai.env`, allowlist script rejecting non-listed hosts.
   Costs: every new dependency needs an allowlist edit; some CLIs need CA
   wiring (`NODE_EXTRA_CA_CERTS`).
3. Escalate to no-network sandboxes (`network_mode` + internal bridge)
   for pure-offline refactors.

These are documented rather than shipped: enabling them wrong breaks more
work than it protects. Ask before giving an agent the keys to exfiltrate
*to*, not from.

## Known residual risks (accepted)

- **`.git` tampering inside `/workspace`**: mitigated on macOS by the
  `host/ai-git-guard.zsh` wrapper and `[includeIf]` config in
  [HOST-SETUP.md](HOST-SETUP.md).
- **Never sandbox the live `ai-sandbox` control repo**: `box new`/`up`/`shell` refuse if the target directory resolves to the live control repo (`Justfile` and `scripts/`, which run directly on your Mac). Relocate the live checkout outside `~/ai-projects` (e.g. `~/oss/ai-sandbox`, mounted read-only into the VM at `/mnt/ai-sandbox-repo`), and iterate on `ai-sandbox` safely in a separate clone under `~/ai-projects/ai-sandbox-dev` before reviewing and merging on macOS.
- **virtiofs is writable both ways**: a sandbox trashing `/workspace`
  trashes the Mac copy. Mitigate with git and APFS copy-on-write
  snapshots (`box snapshot` / `box rollback`), not with walls.
- **VM kernel escape from a user-ns sandbox**: requires a kernel 0day;
  the pinned kernel raises patch latency slightly (your call, documented
  in UPDATES.md).
- **The gateway VM process** holds real keys in env/RAM; a VM-root
  compromise reads them. Moving the gateway to the Mac removes the VM
  copy if that matters to you.
- **Allowance is shared per enabled project**: any project with
  `ALLOW_OPENCODE_GO=1` / `ALLOW_DEEPSEEK=1` can spend your allowance (it
  cannot read the real key); disable a route per project in its
  `.sandbox.env` (`ALLOW_*=0`), and audit per-project traffic in
  `/var/log/ai-gateway/access.log`.
- **Direct BYOK** keys used inside the OpenCode flavor are real
  credentials in the sandbox by design. Gateway-isolate a provider if
  that is not acceptable.
- **Agent-managed git** (opt-in per project) hands a prompt-injected
  agent push access to whatever the dedicated key covers, without
  review. Scope it with per-repo deploy keys and branch protection; the
  default posture (commit in sandbox, push from the Mac) is unaffected.
- **DSH web UI** is a localhost service with no extra auth layer; the
  sandbox's network namespace and the VM loopback are the boundary. Keep
  DSH inside the sandbox; running it on macOS would bypass sysbox.

## Verifying the walls yourself

Inside any sandbox:

```bash
cat /proc/self/uid_map    # "0 165536 65536" → root inside ≠ root on VM
docker ps                 # empty → private daemon, no siblings
ls /                      # no /mnt/projects → no VM-level view of the host tree
env | grep -i key         # per-project phantom tokens only (unless you opted into direct BYOK)
```

From the Mac: `box verify` asserts all of the above programmatically,
plus gateway route reachability (`/opencode-go`, `/deepseek`), bogus-token
`401` rejection, L7 `403` path blocks, no `127.0.0.1:4000` bind,
scrubbed audit logging, and `caddy validate`.
