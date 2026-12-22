# syntax=docker/dockerfile:1
# =============================================================================
# ai-sandbox images — five flavors, ALL toolchains each; four carry an agent
# =============================================================================
#   base        : OS + system tools + inner docker engine   (changes ~never)
#   node-core   : fnm + pinned Node LTS + tsc    (changes ~quarterly)
#   toolchains  : rust + python(uv) + go — the shared big layer
#                 ↑ shipped directly as ai-whiteboard (NO agent CLI)
#   opencode    : OpenCode TUI — thin volatile tail (OpenCode Go via gateway)
#   deepseek    : DeepSeek Harness (dsh) web UI — thin volatile tail
#   chamber     : OpenChamber web workspace (OpenCode engine) — thin volatile
#                 tail
#   pi          : Pi coding agent TUI — thin volatile tail (both providers
#                 via gateway; see the stage comment for why Go is routed
#                 differently from DeepSeek)
#
# Layer order IS the update strategy (docs/UPDATES.md): the agent CLI is the
# most volatile thing in the stack, so each agent flavor is a tiny stage at
# the very end of a fully shared chain. `just bump-agents && just build`
# rebuilds each agent tail in ~1 minute; toolchains and below come free
# from the layer cache. Every flavor contains the identical toolchain set
# (node/typescript, rust, python, go) and system utils — the four agent
# flavors differ ONLY in which agent CLI (and its provider config) is
# installed; whiteboard carries none (bring your own agent ad-hoc).
#
# Agent CLIs get NO runtime magic: plain binaries on PATH + a baked config
# pointing at the credential gateway (see docs/AGENT-CONFIG.md for the
# provider wiring per CLI). Providers actually used: OpenCode Go and
# DeepSeek official, via the gateway routes in gateway/Caddyfile.
#
# ⚠ VOLUME-SHADOWING RULE (read before touching any RUN that installs under
#   /root): sandbox compose mounts persistent named volumes at /root/.config,
#   /root/.local, (for the dsh flavor) /root/.dsh, and (for the pi flavor)
#   /root/.pi. Two consequences:
#     1. Runtime tools installed there are HIDDEN at runtime — so all
#        installers below use /usr/local/... system paths.
#     2. EXCEPT: when a named volume is FIRST mounted over a path, Docker
#        seeds it with the image's content at that path. We exploit this
#        deliberately for the opencode config (/root/.config/opencode/),
#        OpenChamber's default-project settings
#        (/root/.config/openchamber/settings.json), the DeepSeek Harness
#        profile/workspace registry (/root/.dsh/), and the pi agent config
#        (/root/.pi/agent/) so fresh projects start with gateway-wired
#        defaults, while the volume keeps whatever the user edits afterwards.
#
# All version pins live in docker-bake.hcl — the single source of truth.
# That includes the base image ref: bake passes UBUNTU_IMAGE (digest-pinned
# there) to every stage; the tag-form ARG default below only serves bare
# `docker build` runs that skip bake (UPDATES.md → "The one rule").
# =============================================================================

# --- STAGE: base ---------------------------------------------------------------
# Base ref comes from docker-bake.hcl (UBUNTU_IMAGE, digest-pinned there).
ARG UBUNTU_IMAGE=ubuntu:24.04
FROM ${UBUNTU_IMAGE} AS base

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# System toolkit: what an agent needs before any language runtime exists.
# Curated around the things agents actually reach for — build plumbing
# (cmake/ninja/autotools), archives beyond tar.gz (7z/zstd/bz2), process and
# network debugging (strace/lsof/tcpdump/traceroute/nc/socat), the two DB
# CLIs that test services need (psql/redis-cli), git-lfs for asset repos,
# sqlite3, shellcheck for bash linting. Deliberately still a FLOOR, not the
# ceiling: root inside sysbox can `apt install` anything else at runtime.
# (Deliberately NOT baked: gdb, clang, gh — big, niche, or credential-shaped;
# install at runtime when a task needs them. `yq` is skipped because noble's
# apt ships the old 3.x python implementation, not the v4 syntax agents
# expect — `go install github.com/mikefarah/yq/v4@latest` if needed.)
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential pkg-config autoconf automake libtool cmake ninja-build \
      ca-certificates curl wget git git-lfs jq sqlite3 xxd \
      unzip zip tar xz-utils zstd bzip2 p7zip-full file \
      ripgrep fd-find bat fzf tmux less vim nano \
      htop procps tree rsync lsof strace shellcheck \
      libssl-dev zlib1g-dev libffi-dev \
      iproute2 iptables iputils-ping dnsutils traceroute \
      netcat-openbsd socat tcpdump \
      postgresql-client redis-tools \
      openssh-client gnupg lsb-release sudo \
    # Ubuntu renames fd/bat due to package collisions; agents expect fd/bat.
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && ln -sf /usr/bin/batcat /usr/local/bin/bat \
    && rm -rf /var/lib/apt/lists/*

# Inner docker engine (docker-ce daemon + CLI + buildx + compose). Under
# sysbox each sandbox gets a PRIVATE /var/lib/docker backing store and unix
# socket — the agent gets a real docker all to itself, with natural
# localhost semantics for `docker compose up`.
RUN install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
      > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin \
 && rm -rf /var/lib/apt/lists/*

# Sysbox compatibility (CRITICAL): inside a user-namespace container,
# iptables-nft frequently fails to create the DOCKER-* chains, so the inner
# dockerd either breaks container networking or refuses to start. Legacy
# iptables works under user namespaces. This is THE classic "inner docker
# is broken in sysbox" footgun — do not "modernize" this line.
RUN update-alternatives --set iptables /usr/sbin/iptables-legacy \
 && update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy

# The /workspace bind mount arrives over virtiofs and shows up inside the
# user namespace owned by 65534:65534 — fully usable, but git's ownership
# check refuses it ("dubious ownership"). Files stay writable; only the
# check trips. Scoping to '*' is acceptable INSIDE an ephemeral sandbox.
RUN git config --system --add safe.directory '*'

# Present even when the image runs WITHOUT the compose volume mounts (e.g.
# `docker run` smoke tests) so WORKDIR and cache dirs always exist.
RUN mkdir -p /workspace /var/cache/build-targets

WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["bash"]

# --- STAGE: node-core (node + typescript) -----------------------------------------
# Node lives below toolchains because the agent CLIs (the two agent
# flavors) are npm-distributed. TypeScript ships globally (tsc) for
# repo-less scratch work. Node ≥25 no longer bundles corepack — projects
# needing pnpm/yarn install them directly (npm i -g pnpm yarn).
FROM base AS node-core
ARG FNM_VERSION=unknown
ARG NODE_VERSION=unknown
ARG TYPESCRIPT_VERSION=unknown

# FNM_DIR is a SYSTEM path on purpose: the default (~/.local/share/fnm) is
# shadowed by the /root/.local volume at runtime (see header note). The
# aliases/default symlink gives a stable PATH entry independent of $HOME.
ENV FNM_DIR=/usr/local/share/fnm \
    PATH="/usr/local/share/fnm/aliases/default/bin:${PATH}" \
    npm_config_cache=/var/cache/build-targets/npm

RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) asset="fnm-arm64.zip" ;; \
      amd64) asset="fnm-linux.zip" ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/Schniz/fnm/releases/download/v${FNM_VERSION}/${asset}" -o /tmp/fnm.zip; \
    unzip -q /tmp/fnm.zip -d /tmp/fnm; \
    install -m 0755 /tmp/fnm/fnm /usr/local/bin/fnm; \
    rm -rf /tmp/fnm /tmp/fnm.zip; \
    fnm install "${NODE_VERSION}"; \
    fnm default "${NODE_VERSION}"; \
    npm install -g --no-fund --no-audit "typescript@${TYPESCRIPT_VERSION}"; \
    node --version && npm --version && tsc --version

# --- STAGE: toolchains (rust + python + go — the shared big layer) -----------------
# Everything language-shaped lands here, ONE stage, shared by all flavors.
# This stage is ALSO shipped directly as the `ai-whiteboard` flavor:
# full toolchains + utils + inner docker, ZERO agent CLIs — the clean-slate
# image (npx …, uv tool install …, curl whatever).
# Build time note: this stage is the bulk of the matrix; it only rebuilds
# when a toolchain pin changes (monthly-ish, via just bump-all).
FROM node-core AS toolchains
ARG UV_VERSION=unknown
ARG PYTHON_VERSION=unknown
ARG GO_VERSION=unknown
ARG RUST_TOOLCHAIN=unknown
ARG CARGO_BINSTALL_VERSION=unknown

# --- python via uv -----------------------------------------------------------
# Relocate ALL of uv's state off /root/* (volume-shadowing header note):
# managed pythons, tool venvs and the tool-bin dir must survive the mounts.
# uv ships in toolchains (not per-flavor) — every flavor gets it.
ENV UV_PYTHON_INSTALL_DIR=/usr/local/uv-python \
    UV_TOOL_DIR=/usr/local/uv-tools \
    UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_CACHE_DIR=/var/cache/build-targets/uv \
    UV_PYTHON_PREFERENCE=only-managed

# uv: pinned via direct release tarball (not the astral.sh installer script)
# so the pin in docker-bake.hcl is the whole truth.
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) target="aarch64-unknown-linux-gnu" ;; \
      amd64) target="x86_64-unknown-linux-gnu" ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${target}.tar.gz" \
      | tar -xz -C /tmp; \
    install -m 0755 "/tmp/uv-${target}/uv" "/tmp/uv-${target}/uvx" /usr/local/bin/; \
    rm -rf "/tmp/uv-${target}"; \
    uv --version

# Pinned managed CPython. Intended workflow inside a sandbox: `uv init` /
# `uv venv` / `uv add ...` per project — no global site-packages to pollute.
RUN uv python install "${PYTHON_VERSION}" \
 && uv python find "${PYTHON_VERSION}"

# Bare `python3`/`python` on PATH: agents and shell scripts expect it, and
# the distro ships no python by default. One python in the image — the
# uv-managed interpreter (symlink, so there is nothing else to keep in
# sync). Other minors stay one command away: `uv python install 3.15`.
RUN set -eux; \
    ln -sf "$(uv python find "${PYTHON_VERSION}")" /usr/local/bin/python3 \
 && ln -sf /usr/local/bin/python3 /usr/local/bin/python \
 && python3 --version

# --- go ------------------------------------------------------------------------
# GOCACHE/GOMODCACHE redirected to the build-cache volume (VM-native ext4)
# for the same reason as CARGO_TARGET_DIR below. GOPATH keeps its default
# (/root/go) — NOT one of the shadowed paths; `go install`ed tools being
# ephemeral-with-the-container is acceptable.
ENV PATH="/usr/local/go/bin:${PATH}" \
    GOCACHE=/var/cache/build-targets/go-build \
    GOMODCACHE=/var/cache/build-targets/go-mod

RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) goarch="arm64" ;; \
      amd64) goarch="amd64" ;; \
    esac; \
    curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${goarch}.tar.gz" \
      | tar -xz -C /usr/local; \
    go version

# --- rust ----------------------------------------------------------------------
# RUSTUP_HOME/CARGO_HOME on system paths for uniformity. CARGO_TARGET_DIR
# keeps target/ off the virtiofs-mounted /workspace and on the build-cache
# volume (VM-native ext4) — the single biggest rustc speed win here.
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH="/usr/local/cargo/bin:${PATH}" \
    CARGO_TARGET_DIR=/var/cache/build-targets/cargo

# minimal profile + explicit components: skips rust-docs (~400MB) while
# keeping the analyzer/formatter/linter agents actually use.
RUN set -eux; \
    curl -fsSL https://sh.rustup.rs -o /tmp/rustup-init.sh; \
    sh /tmp/rustup-init.sh -y --profile minimal \
      --default-toolchain "${RUST_TOOLCHAIN}" \
      --component rust-analyzer,rust-src,rustfmt,clippy; \
    rm -f /tmp/rustup-init.sh; \
    rustc --version && cargo --version

# cargo-binstall: prebuilt-binary installs for cargo tools (agents can add
# cargo-llvm-tools etc. in seconds without compiling from source).
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) target="aarch64-unknown-linux-musl" ;; \
      amd64) target="x86_64-unknown-linux-musl" ;; \
    esac; \
    curl -fsSL "https://github.com/cargo-bins/cargo-binstall/releases/download/v${CARGO_BINSTALL_VERSION}/cargo-binstall-${target}.tgz" \
      | tar -xz -C /tmp; \
    install -m 0755 /tmp/cargo-binstall /usr/local/cargo/bin/; \
    rm -f /tmp/cargo-binstall; \
    cargo binstall -V

# --- runtime scripts & git push guardrail (placed at end of toolchains) ------
# Keeping lightweight runtime scripts here instead of in `base` ensures edits
# don't invalidate node-core/Rust/Go/Python build caches on future rebuilds.
COPY rootfs/etc/profile.d/ai-sandbox.sh /etc/profile.d/ai-sandbox.sh
RUN printf '\n# ai-sandbox: shared profile (PATH niceties, aliases)\n[ -f /etc/profile.d/ai-sandbox.sh ] && . /etc/profile.d/ai-sandbox.sh\n' >> /root/.bashrc

COPY --chmod=0755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY --chmod=0755 rootfs/usr/local/bin/sandbox-netguard /usr/local/bin/sandbox-netguard
COPY --chmod=0755 rootfs/usr/local/bin/agent-git-auth /usr/local/bin/agent-git-auth
COPY --chmod=0755 rootfs/usr/local/bin/git /usr/local/bin/git

# Default container-only git commit identity (applied to ~/.gitconfig at boot
# by agent-git-auth). Overridden by GIT_AGENT_NAME / GIT_AGENT_EMAIL in a
# project's .ai.env (Compose env_file beats image ENV; do NOT set these in
# compose.sandbox.yaml `environment:`, which would override .ai.env).
ENV GIT_AGENT_NAME=AI \
    GIT_AGENT_EMAIL=nonexistent@nullptr.com

# Belt-and-suspenders push guardrail: rewrite remote push URLs in /etc/gitconfig
# so aliases or direct /usr/bin/git invocations fail unless SANDBOX_ALLOW_GIT_PUSH=1
# strips this section at boot. clone/fetch/pull/ls-remote remain untouched.
RUN /usr/bin/git config --system --add url."sandbox-push-disabled://".pushInsteadOf "https://" \
 && /usr/bin/git config --system --add url."sandbox-push-disabled://".pushInsteadOf "http://" \
 && /usr/bin/git config --system --add url."sandbox-push-disabled://".pushInsteadOf "ssh://" \
 && /usr/bin/git config --system --add url."sandbox-push-disabled://".pushInsteadOf "git@" \
 && /usr/bin/git config --system --add url."sandbox-push-disabled://".pushInsteadOf "git://"

# --- STAGE: opencode flavor --------------------------------------------------------
# Thin tail: OpenCode TUI + gateway-wired OpenCode Go provider config.
FROM toolchains AS opencode
ARG OPENCODE_VERSION=unknown
# OpenCode v2 ships as @opencode/cli on npm (docs: `npm install -g
# @opencode/cli`, or `curl -fsSL https://opencode.ai/v2/install | bash`).
# The legacy `opencode-ai` package is the frozen v1 line — do not go back.
# Pinned so docker-bake.hcl stays the whole truth.
RUN npm install -g --no-fund --no-audit "@opencode/cli@${OPENCODE_VERSION}" \
 && npm cache clean --force \
 && opencode --version
# Provider config (OpenCode Go + DeepSeek official through the gateway),
# in the v2 config schema ("endpoint override" pattern from the OpenCode
# v2 providers docs): the catalog `opencode-go` provider keeps its
# package/models and only its settings.baseURL is pointed at the gateway;
# the dummy key arrives through the provider's standard env vars, which
# compose sets. The catalog `deepseek` provider gets the same override,
# pointed at the SAME /deepseek route the dsh flavor uses — routes are
# per-upstream, not per-harness, so no new Caddy block. Without it, /models'
# "DeepSeek" entries would send the DEEPSEEK_API_KEY dummy straight to
# api.deepseek.com (loud auth failure); with it, the gateway swaps in
# REAL_DEEPSEEK_API_KEY in transit.
# Lives under /root/.config/opencode/ — a named-volume path, so Docker
# seeds a FRESH flavor volume with this file on first mount; user edits
# persist on the volume afterwards. See docs/AGENT-CONFIG.md before
# changing models. NOTE: a v1-format config (singular `provider` +
# `options.*`) is silently IGNORED by v2 — keep this file in v2 shape.
# The chamber flavor bakes this SAME file (its bundled OpenCode engine
# reads the user config the same way), so the two stay one contract.
# "update": "disable" is deliberate: the image PINS the CLI, so
# in-sandbox update checks are noise + phone-home traffic — refreshing is
# `just bump-agents && just build`, never an in-container upgrade.
# "disabled_providers": ["openai","opencode"] suppresses the two catalog
# providers the sandbox's DUMMY keys would otherwise auto-activate from
# the environment (OPENAI_API_KEY -> OpenAI, OPENCODE_API_KEY -> OpenCode
# Zen). They are phantom routes: the real credentials belong to the
# gateway routes below, so letting them light up only invites requests
# with a worthless dummy. OpenAI is re-enable-able the documented way
# once a real key exists on the Mac (docs/AGENT-CONFIG.md -> "Phantom
# catalog providers"); OpenCode Zen is intentionally disabled for good.
COPY rootfs/root/.config/opencode/opencode.json /root/.config/opencode/opencode.json

# --- STAGE: deepseek flavor (DeepSeek Harness web UI) --------------------------------
# DSH is a web app, not a TUI. It runs INSIDE a sysbox sandbox (the VM stays
# agent-less); the browser on macOS reaches it through the DSH port override
# (sandbox/compose.dsh.yaml + `just up <project>-dsh`).
#
# Provider wiring is baked into the web profile and points at the gateway:
#   deepseek-gateway  http://host.docker.internal:4000/deepseek/v1
#   opencode-go       http://host.docker.internal:4000/opencode-go/...  (catalog)
# The sandbox holds only DEEPSEEK_API_KEY / OPENCODE_API_KEY dummies; the
# gateway swaps them for REAL_DEEPSEEK_API_KEY / REAL_OPENCODE_API_KEY in
# transit. DeepSeek is a hand-declared OpenAI-compatible provider with its
# compat switches. OpenCode Go reuses pi-ai's own catalog provider (per-model
# native protocols, compat and reasoning), so its absolute base URLs are
# repointed at the gateway below instead of restated in the profile.
#
# /root/.dsh is a named volume at runtime (compose.dsh.yaml): Docker seeds a
# fresh flavor volume from the image content on first mount; later edits persist.
FROM toolchains AS deepseek
ARG DSH_VERSION=unknown
ENV DSH_HOME=/root/.dsh
RUN npm install -g --no-fund --no-audit "@deepseek-ai/dsh@${DSH_VERSION}" \
 && npm cache clean --force \
 && dsh --version
# pi-ai's opencode-go catalog carries absolute upstream base URLs, and DSH has
# no per-model baseURL override (a route-level one would force a single wire
# protocol on every model). Repoint the catalog at the gateway's /opencode-go
# route instead: the profile then reuses pi-ai's own catalog provider
# unchanged, every model keeps its native protocol (OpenAI Chat/Responses,
# Anthropic, Gemini), and the sandbox never needs a real key. The assertions
# make a pi-ai layout change fail this build loudly instead of silently
# reaching opencode.ai with the dummy.
RUN set -eux; \
    found=0; \
    for catalog in $(find "$(npm root -g)" -path '*/@earendil-works/pi-ai/dist/providers/data/opencode-go.json' -print); do \
      found=1; \
      test -f "$catalog"; \
      sed -i 's#"baseUrl":"https://opencode.ai/inference/go/#"baseUrl":"http://host.docker.internal:4000/opencode-go/inference/go/#g' "$catalog"; \
      if grep -q '"baseUrl":"https://opencode.ai/inference/go/' "$catalog"; then \
        echo "llm-pi-ai: opencode-go catalog still points at opencode.ai: $catalog" >&2; exit 1; \
      fi; \
      grep -q '"baseUrl":"http://host.docker.internal:4000/opencode-go/inference/go/' "$catalog"; \
      node -e 'const fs = require("node:fs"); const j = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); const bad = Object.values(j).flatMap(m => Object.values(m)).filter(m => m && typeof m === "object" && (!m.baseUrl || !m.baseUrl.startsWith("http://host.docker.internal:4000/opencode-go/inference/go/"))); if (bad.length) { console.error("llm-pi-ai: opencode-go catalog entries not routed via the gateway: " + bad.map(m => m.id).join(", ")); process.exit(1) }' "$catalog"; \
    done; \
    test "$found" = 1
COPY rootfs/root/.dsh/profiles/web/cordis.patch.yml /root/.dsh/profiles/web/cordis.patch.yml
COPY --chmod=0755 rootfs/usr/local/bin/dsh-seed-workspace /usr/local/bin/dsh-seed-workspace
COPY --chmod=0755 rootfs/usr/local/bin/dsh-web /usr/local/bin/dsh-web
# The entrypoint still supervises the inner dockerd; this CMD runs DSH as
# the session process. `just attach`/`docker compose exec agent bash` gives
# a shell alongside it.
CMD ["/usr/local/bin/dsh-web"]

# --- STAGE: chamber flavor (OpenChamber web workspace) -----------------------------
# OpenChamber (openchamber.dev) is an independent MIT web/PWA workspace
# AROUND the OpenCode engine — not an opencode fork. @openchamber/web
# bundles the matching OpenCode server (its managed child process), so ONE
# pin (OPENCHAMBER_VERSION) governs the whole stack; the bare `opencode`
# TUI stays the opencode flavor's business. It runs INSIDE the sysbox
# sandbox like the dsh flavor — the VM stays agent-less; the browser on
# macOS reaches it through the chamber port override (compose.chamber.yaml
# + `just up <project>-ch`).
#
# Provider wiring reuses the opencode flavor's config VERBATIM: OpenChamber
# models config exactly like OpenCode does — user config (~/.config/opencode/
# opencode.json, layered under its own per-instance plugin config), project
# config, models.dev catalog. The baked endpoint overrides point every
# provider request at the credential gateway (deepseek + opencode-go); the
# dummy keys arrive via compose env like in every other flavor. OpenChamber
# also exposes Settings → Providers → "Other / Custom" for ad-hoc
# OpenAI-compatible routes, which can point at gateway routes the same way.
#
# /root/.config is the seeded home-config volume (compose.sandbox.yaml):
# Docker seeds a fresh flavor volume with the baked file on first mount;
# user edits persist. OpenChamber's own state (~/.config/openchamber) and
# the engine's sessions (~/.local/share/opencode) ride the standard
# home-config/home-local volumes — no flavor-specific volume needed.
#
# npm 12 note: keep the plain `npm install -g` (same contract as the other
# agent stages). Its install-scripts governance runs direct-dep postinstall
# scripts (only warns) and blocks only TRANSITIVE scripts —
# @openchamber/web's native deps (node-pty, @parcel/watcher) ship prebuilt
# binaries, so nothing needs a script. The node-pty require() below makes a
# future prebuildless release fail the BUILD loudly instead of breaking
# terminals at runtime.
FROM toolchains AS chamber
ARG OPENCHAMBER_VERSION=unknown
RUN set -eux; \
    npm install -g --no-fund --no-audit "@openchamber/web@${OPENCHAMBER_VERSION}"; \
    npm cache clean --force; \
    node -e 'const pty = require(require("node:path").join(process.argv[1], "@openchamber/web", "node_modules", "node-pty")); if (typeof pty.spawn !== "function") { process.exit(1) }' "$(npm root -g)"; \
    openchamber --version
COPY rootfs/root/.config/opencode/opencode.json /root/.config/opencode/opencode.json
# Seed OpenChamber's default project: a fresh home-config volume gets
# settings.json with /workspace registered and active, so the UI opens on the
# bind-mounted project instead of asking for a directory to add.
COPY rootfs/root/.config/openchamber/settings.json /root/.config/openchamber/settings.json
COPY --chmod=0755 rootfs/usr/local/bin/chamber-web /usr/local/bin/chamber-web
# The entrypoint still supervises the inner dockerd; this CMD runs the
# OpenChamber web workspace as the session process. `just attach`/`docker
# compose exec agent bash` gives a shell alongside it.
CMD ["/usr/local/bin/chamber-web"]

# --- STAGE: pi flavor (Pi coding agent TUI) --------------------------------------
# Pi is a TUI like opencode (no web UI, no published port): the image keeps
# the base CMD ["bash"] and the user runs `pi` in the sandbox shell/tmux.
#
# Provider wiring splits in two, because the two upstreams differ:
#   deepseek    — ONE uniform baseUrl (https://api.deepseek.com). The baked
#                 models.json (seeded below) overrides the built-in
#                 provider's baseUrl onto http://host.docker.internal:4000/
#                 deepseek/v1; pi's composer replaces every model's baseUrl
#                 with the provider one, catalog compat merges through, and
#                 compat detection keys on the provider id — verified live
#                 (max_tokens/thinkingFormat survive the override).
#   opencode-go — per-FAMILY baseUrls in pi-ai's catalog
#                 (/inference/go/anthropic, /openai/v1, /google/v1beta,
#                 /systemone/v1). A single provider-level baseUrl override
#                 would flatten them (anthropic models would request
#                 /v1/v1/messages under the openai prefix — wrong upstream
#                 path), and models.json has no per-model baseUrl override
#                 for BUILT-IN models (modelOverrides cannot set baseUrl).
#                 So instead the catalog's absolute URLs are repointed at
#                 build time — the same prefix rewrite the deepseek stage
#                 applies for DSH, preserving each family's suffix, so the
#                 gateway receives the exact native path per family.
#
# ⚠ The rewrite must reach the BUNDLED catalog, not just the data file:
# the `pi` CLI is a bundled build whose chunks embed the catalog JSON, so
# patching only pi-ai's dist/providers/data/opencode-go.json leaves the
# binary pointing at opencode.ai (verified empirically). The RUN below
# discovers the bundle files by content (grep for the prefix — hashed chunk
# names change per release) and patches those AND the data JSON (for
# library/SDK consumers). The assertions make any upstream layout change
# fail HERE, loudly: ≥1 bundle file patched, zero upstream-prefix hits
# left in the package, every catalog model on the gateway prefix, and the
# CLI still starts.
#
# ⚠ PI_OFFLINE is load-bearing for this routing (set in
# sandbox/compose.pi.yaml's environment, which beats .ai.env): without it,
# Pi overlays a newer pi.dev catalog over the bundled one (dynamic models
# win by id, absolute URLs and all) and caches it in the agent dir's
# models-store.json — where it would be restored on later runs even after
# offline mode is re-enabled. It also disables the version check and
# self-update paths (image pin is truth; refresh via bump-agents+build).
#
# --ignore-scripts: upstream's own install contract (pi needs no lifecycle
# scripts; its supply-chain docs install with --ignore-scripts). Pinned so
# docker-bake.hcl stays the whole truth.
#
# /root/.pi is a named volume at runtime (compose.pi.yaml): Docker seeds a
# fresh flavor volume from the image content on first mount; later edits
# persist. Sessions, auth store and the models-store cache ride that
# volume with the config.
FROM toolchains AS pi
ARG PI_VERSION=unknown
RUN set -eux; \
    npm install -g --ignore-scripts --no-fund --no-audit "@earendil-works/pi-coding-agent@${PI_VERSION}"; \
    npm cache clean --force; \
    pi --version
RUN set -eux; \
    pkg="$(npm root -g)/@earendil-works/pi-coding-agent"; \
    pia="$pkg/node_modules/@earendil-works/pi-ai/dist"; \
    test -f "$pia/providers/data/opencode-go.json"; \
    bundle_hits="$(grep -rl 'https://opencode.ai/inference/go/' "$pkg/dist" || true)"; \
    test -n "$bundle_hits"; \
    printf '%s\n' "$bundle_hits" | while read -r f; do \
      sed -i 's#https://opencode.ai/inference/go/#http://host.docker.internal:4000/opencode-go/inference/go/#g' "$f"; \
    done; \
    sed -i 's#https://opencode.ai/inference/go/#http://host.docker.internal:4000/opencode-go/inference/go/#g' "$pia/providers/data/opencode-go.json"; \
    if grep -rq 'https://opencode.ai/inference/go/' "$pkg/dist" "$pia"; then \
      echo "llm-pi: upstream opencode-go prefix still present after rewrite" >&2; exit 1; \
    fi; \
    grep -rq 'http://host.docker.internal:4000/opencode-go/inference/go/' "$pkg/dist"; \
    grep -q 'http://host.docker.internal:4000/opencode-go/inference/go/' "$pia/providers/data/opencode-go.json"; \
    node -e 'const fs = require("node:fs"); const j = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); const bad = Object.values(j).flatMap(m => Object.values(m)).filter(m => m && typeof m === "object" && "baseUrl" in m && !m.baseUrl.startsWith("http://host.docker.internal:4000/opencode-go/inference/go/")); if (bad.length) { console.error("llm-pi: opencode-go catalog entries not routed via the gateway: " + bad.map(m => m.id).join(", ")); process.exit(1) }' "$pia/providers/data/opencode-go.json"; \
    PI_OFFLINE=1 PI_CODING_AGENT_DIR=/tmp/pi-build-smoke OPENCODE_API_KEY=oc_sk_sandbox_dummy pi --list-models opencode-go >/dev/null; \
    pi --version
COPY rootfs/root/.pi/agent/models.json /root/.pi/agent/models.json
COPY rootfs/root/.pi/agent/settings.json /root/.pi/agent/settings.json
# No CMD override: like the opencode flavor, the session process is bash
# and the user runs `pi` (in tmux for long sessions, via just attach).
