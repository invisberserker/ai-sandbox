# =============================================================================
# docker-bake.hcl — SINGLE SOURCE OF TRUTH for every image pin
# =============================================================================
# `just build` stamps TWO tags per image:
#     ai-<flavor>:latest    — what compose.sandbox.yaml consumes by default
#     ai-<flavor>:YYYYMMDD  — what a project pins via IMAGE_TAG in its
#                             .sandbox.env for a known-good, reproducible day
#
# Refresh pins with `just bump-agents` / `just bump-all` (scripts/bump.sh
# queries npm / GitHub / upstream dist indexes, then rewrites the defaults
# below). Edit manually any time; the file is the contract — keep the
# `variable "X" { default = "..." }` shape: bump.sh rewrites by pattern.
#
# Five flavor images, identical toolchains; four carry one agent stack
# each, one carries none (see Dockerfile):
#   ai-opencode     bare project name; OpenCode TUI + baked opencode.json
#                    (DeepSeek default + OpenCode Go endpoint-overrides)
#   ai-deepseek     -dsh suffix; DeepSeek Harness web UI + baked web profile
#   ai-chamber      -chamber suffix; OpenChamber web workspace (independent
#                    MIT GUI around the OpenCode engine; @openchamber/web
#                    bundles its matching OpenCode server) + the SAME baked
#                    opencode.json as the opencode flavor
#   ai-pi           -pi suffix; Pi coding agent TUI + baked agent config
#                    (DeepSeek via models.json override; OpenCode Go via
#                    build-time catalog rewrite — see the Dockerfile stage)
#   ai-whiteboard   -clean suffix; NO agent CLI — full toolchains + utils,
#                    for working with any agent ad-hoc (npx …, uv tool
#                    install …, or download whatever the task needs)
#
# The ubuntu base digest lives ONLY here. The Dockerfile takes the whole
# base image ref as the UBUNTU_IMAGE build-arg, and bake passes it to every
# target below (shared_base), so all flavors build from the same pinned
# ref. The tag-form ARG default in the Dockerfile only serves bare
# `docker build` runs that skip bake.
# =============================================================================

# Date tag stamp: `just build` exports IMAGE_TAG=$(date +%Y%m%d); bake
# uses a same-named env var as the variable value (unset → "latest").
variable "IMAGE_TAG" {
  default = "latest"
}

# --- base image (digest-pinned: reproducible; `just bump-all` refreshes it) ----
variable "UBUNTU_DIGEST" {
  default = "sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391"
}

# --- node-core (stable-ish cadence) ----------------------------------------------
variable "FNM_VERSION" {
  default = "1.39.0"
}
# MAJOR pinned: `bump-all` only ever takes newer releases WITHIN the major
# it reads from the line below (scripts/bump.sh). Moving majors (e.g. 26 →
# 28) is a deliberate, manual edit — see UPDATES.md.
variable "NODE_VERSION" {
  default = "26.15.0" # current LTS line
}
variable "TYPESCRIPT_VERSION" {
  default = "7.0.2"
}

# --- shared toolchains (monthly-ish cadence — `just bump-all`) ---------------------
variable "UV_VERSION" {
  default = "0.13.15"
}
# Python stays on 3.14, not 3.15 (checked 2026-12): the core data stack
# has 3.15 wheels, but TensorFlow 2.22, ONNX Runtime 1.32 and
# scikit-image 0.26 top out at 3.14 — a general-purpose sandbox would
# regress on those installs. Revisit when they publish 3.15 wheels (or
# the sandbox no longer needs them). `uv python install 3.15` covers
# edge cases. NOT auto-bumped — a minor bump changes interpreter
# semantics; edit by hand.
variable "PYTHON_VERSION" {
  default = "3.14" # uv resolves the latest patch of this minor
}
variable "GO_VERSION" {
  default = "1.27.5"
}
variable "RUST_TOOLCHAIN" {
  default = "1.100.1"
}
variable "CARGO_BINSTALL_VERSION" {
  default = "1.30.0"
}

# --- agent CLIs (VOLATILE — refresh weekly-ish with `just bump-agents`) ------------
# Each pin rebuilds exactly ONE thin flavor stage on top of the shared
# toolchains layer (≈1 min per flavor with warm cache).
# OpenCode v2 ships as @opencode/cli on npm (docs: `npm install -g
# @opencode/cli` / `curl -fsSL https://opencode.ai/v2/install | bash`);
# the legacy `opencode-ai` package is the frozen v1 line.
variable "OPENCODE_VERSION" {
  default = "2.5.1"
}
variable "DSH_VERSION" {
  default = "0.2.2-rc.5" # upstream "latest" dist-tag is itself an rc — accepted
}
# OpenChamber (the chamber flavor) is a single pin for TWO pieces: the
# OpenChamber web workspace AND the OpenCode server it bundles — its
# managed engine moves with @openchamber/web, not with OPENCODE_VERSION
# above (which governs only the opencode TUI flavor). Node ≥ 24.14
# required; the pinned Node LTS in this file satisfies it.
variable "OPENCHAMBER_VERSION" {
  default = "2.10.0"
}
# Pi (the pi flavor) ships as @earendil-works/pi-coding-agent on npm;
# installed with --ignore-scripts (upstream's install contract — pi needs
# no lifecycle scripts). Node ≥22.19 required; the pinned Node LTS above
# satisfies it.
variable "PI_VERSION" {
  default = "1.10.0"
}

# --- shared args (everything below needs the pinned base ref) --------------------
shared_base = {
  UBUNTU_IMAGE = "ubuntu:24.04@${UBUNTU_DIGEST}"
}
shared_common = {
  FNM_VERSION        = "${FNM_VERSION}"
  NODE_VERSION       = "${NODE_VERSION}"
  TYPESCRIPT_VERSION = "${TYPESCRIPT_VERSION}"
}
shared_toolchains = {
  UV_VERSION             = "${UV_VERSION}"
  PYTHON_VERSION         = "${PYTHON_VERSION}"
  GO_VERSION             = "${GO_VERSION}"
  RUST_TOOLCHAIN         = "${RUST_TOOLCHAIN}"
  CARGO_BINSTALL_VERSION = "${CARGO_BINSTALL_VERSION}"
}

# --- targets --------------------------------------------------------------------------
# Only flavor images are bake targets (and therefore tagged/exported). The
# `base` and `node-core` Dockerfile stages are intermediate: every flavor
# target builds through them as dependencies, but they get no target and
# no tag of their own — ai-base as a standalone image was never consumed
# (ai-whiteboard is that stack plus the toolchains), and an untagged
# intermediate keeps the image list lean. Layers still cache normally.

# whiteboard = the shared toolchains stage, shipped directly: node+ts, rust,
# python(uv), go, system utils, inner docker — zero agent CLIs, a clean slate.
target "whiteboard" {
  dockerfile = "Dockerfile"
  target     = "toolchains"
  args       = merge(shared_base, shared_common, shared_toolchains)
  tags = ["ai-whiteboard:latest", "ai-whiteboard:${IMAGE_TAG}"]
}

target "opencode" {
  dockerfile = "Dockerfile"
  target     = "opencode"
  args       = merge(shared_base, shared_common, shared_toolchains, { OPENCODE_VERSION = "${OPENCODE_VERSION}" })
  tags = ["ai-opencode:latest", "ai-opencode:${IMAGE_TAG}"]
}

target "deepseek" {
  dockerfile = "Dockerfile"
  target     = "deepseek"
  args       = merge(shared_base, shared_common, shared_toolchains, { DSH_VERSION = "${DSH_VERSION}" })
  tags = ["ai-deepseek:latest", "ai-deepseek:${IMAGE_TAG}"]
}

target "chamber" {
  dockerfile = "Dockerfile"
  target     = "chamber"
  args       = merge(shared_base, shared_common, shared_toolchains, { OPENCHAMBER_VERSION = "${OPENCHAMBER_VERSION}" })
  tags = ["ai-chamber:latest", "ai-chamber:${IMAGE_TAG}"]
}

target "pi" {
  dockerfile = "Dockerfile"
  target     = "pi"
  args       = merge(shared_base, shared_common, shared_toolchains, { PI_VERSION = "${PI_VERSION}" })
  tags = ["ai-pi:latest", "ai-pi:${IMAGE_TAG}"]
}

# `just build` builds all five flavors. whiteboard is the shared toolchains
# stage itself (zero marginal cost beyond its tag); the four agent tails
# stack on top of the same layers.
group "default" {
  targets = ["whiteboard", "opencode", "deepseek", "chamber", "pi"]
}
