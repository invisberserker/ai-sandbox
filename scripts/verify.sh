#!/usr/bin/env bash
# =============================================================================
# verify.sh — smoke tests for the whole stack. Runs INSIDE the VM
# (`just verify` wraps: limactl shell <vm> -- bash <repo>/scripts/verify.sh).
#
# Four sections:
#   VM        : outer daemon, sysbox registration, kernel hold, mirror, gateway
#   images    : toolchain binaries answer --version (fast; entrypoint bypassed)
#   sandbox   : ONE full sysbox boot — inner dockerd up, PRIVATE (docker ps
#               empty), user namespace really in effect, OpenCode functional
#   conc      : all five flavors of ONE dir at once (suffix model) —
#               disjoint volumes, opt-in dsh/chamber windows via !override,
#               pi's plain window + PI_OFFLINE pin, OS-env image
#               precedence, one expose relay
#
# Deliberately NOT set -e: we want the full report, not first-fail abort.
# Exit code is nonzero iff anything failed.
# =============================================================================
set -uo pipefail

PASS=0
FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

image_exists() { docker image inspect "$1" >/dev/null 2>&1; }

# docker0's address is runtime information: the daemon allocates the
# default bridge wherever it fits (172.20.0.0/16 met in the wild, not
# the classic 172.17.0.0/16), so never assume 172.17.0.1 here.
GW_ADDR="$(ip -4 addr show dev docker0 2>/dev/null | grep -o 'inet [0-9.]*' | head -1 | cut -d' ' -f2)"

gw_code() { # gw_code <path> [auth-value]
  local path="$1" auth="${2:-sandbox-dummy}"
  curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer ${auth}" \
    "http://${GW_ADDR}:4000${path}" 2>/dev/null
}

echo "== VM =="
if docker info >/dev/null 2>&1; then ok "outer dockerd is up"; else bad "outer dockerd is up"; fi

if docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q sysbox-runc; then
  ok "sysbox-runc runtime registered"
else
  bad "sysbox-runc runtime registered (provisioning step 4 failed?)"
fi

if apt-mark showhold 2>/dev/null | grep -q '^linux-image'; then
  ok "kernel packages are held (sysbox compatibility)"
else
  bad "kernel packages are held — an upgrade can break sysbox (vm/ai-box.yaml step 2)"
fi

if curl -sf -o /dev/null http://127.0.0.1:5000/v2/; then
  ok "registry mirror responds on /v2/"
else
  bad "registry mirror responds on /v2/ (vm/ai-box.yaml step 5)"
fi

GW_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://${GW_ADDR}:4000/" 2>/dev/null)"
if [ "$GW_CODE" = "403" ]; then
  ok "credential gateway default-denies on / (403)"
else
  bad "credential gateway on / returned '${GW_CODE:-no answer}' (want 403)"
fi

# Needs sudo: /etc/ai-gateway is 0750 root:root (only caddy validate reads
# the file as root normally); the lima user has passwordless sudo.
if sudo /usr/local/bin/caddy validate --config /etc/ai-gateway/Caddyfile \
     --adapter caddyfile >/dev/null 2>&1; then
  ok "gateway Caddyfile validates"
else
  bad "gateway Caddyfile validates (sudo caddy validate on /etc/ai-gateway/Caddyfile)"
fi

# Route smoke tests: a dummy key should reach the upstream and get 200
# (real key seeded) or 401 (key missing/rejected) — never the gateway's
# default-deny 403 and never 502. This catches path/base-URL drift.
C="$(gw_code /opencode-go/inference/go/v1/models oc_sk_sandbox_dummy)"
case "$C" in
  200|401) ok "route /opencode-go reaches OpenCode Console" ;;
  *) bad "route /opencode-go reaches OpenCode Console (got ${C:-no answer})" ;;
esac

C="$(gw_code /deepseek/v1/models sk-deepseek-sandbox-dummy)"
case "$C" in
  200|401) ok "route /deepseek reaches DeepSeek" ;;
  *) bad "route /deepseek reaches DeepSeek (got ${C:-no answer})" ;;
esac

echo "== images (flavors + shared toolchains; build first if missing) =="
# Each check: image exists + the binary answers --version. All flavors
# carry the same toolchains; toolchain binaries are probed once on the
# opencode flavor, agent CLIs on their own flavors.
check_tool() { # check_tool <label> <image> <binary> [args...]
  local label="$1" image="$2" bin="$3"; shift 3
  if ! image_exists "$image"; then bad "$label (image $image missing — run: just build)"; return; fi
  if docker run --rm --entrypoint "$bin" "$image" "$@" >/dev/null 2>&1; then
    ok "$label"
  else
    bad "$label"
  fi
}
check_tool "ai-opencode : opencode" ai-opencode:latest opencode --version
check_tool "ai-deepseek : dsh"      ai-deepseek:latest dsh      --version
check_tool "ai-chamber : openchamber" ai-chamber:latest openchamber --version
check_tool "ai-pi : pi"            ai-pi:latest       pi       --version
check_tool "ai-whiteboard : node"    ai-whiteboard:latest    node     --version
# whiteboard is agent-free BY DESIGN — assert it; a found CLI means a
# layering leak between stages, not a cosmetic issue.
if image_exists ai-whiteboard:latest; then
  if docker run --rm --entrypoint bash ai-whiteboard:latest \
       -c '! command -v claude && ! command -v codex && ! command -v opencode && ! command -v dsh && ! command -v openchamber && ! command -v pi' >/dev/null 2>&1; then
    ok "ai-whiteboard : agent-free (no claude/codex/opencode/dsh/openchamber/pi)"
  else
    bad "ai-whiteboard : contains an agent CLI — stage layering leak, check the Dockerfile"
  fi
fi
if image_exists ai-deepseek:latest; then
  if docker run --rm --entrypoint bash ai-deepseek:latest \
       -c 'test -f "$DSH_HOME/profiles/web/cordis.patch.yml"' >/dev/null 2>&1; then
    ok "ai-deepseek : baked dsh web profile present"
  else
    bad "ai-deepseek : baked dsh web profile missing"
  fi
  # OpenCode Go is a catalog route: the image must rewrite pi-ai's absolute
  # base URLs onto /opencode-go, and the baked profile must name only the
  # compose dummy (no models list, no pasted key). The profile must also
  # pin the session-log upload OFF (upstream defaults it on).
  if docker run --rm --entrypoint bash ai-deepseek:latest -c '
       set -e
       profile="$DSH_HOME/profiles/web/cordis.patch.yml"
       grep -q "opencode-go:" "$profile"
       grep -q "apiKeyEnv: OPENCODE_API_KEY" "$profile"
       grep -A2 "id: session-log-deepseek" "$profile" | grep -q "enabled: false"
       catalog="$(find "$(npm root -g)" -path "*/@earendil-works/pi-ai/dist/providers/data/opencode-go.json" -print -quit)"
       test -n "$catalog" && test -f "$catalog"
       if grep -q "\"baseUrl\":\"https://opencode.ai/inference/go/" "$catalog"; then exit 1; fi
       grep -q "\"baseUrl\":\"http://host.docker.internal:4000/opencode-go/inference/go/" "$catalog"
     ' >/dev/null 2>&1; then
    ok "ai-deepseek : opencode-go routed via gateway; session-log upload pinned off"
  else
    bad "ai-deepseek : opencode-go gateway routing / session-log pin (Dockerfile rewrite / baked profile)"
  fi
fi
if image_exists ai-chamber:latest; then
  # The chamber flavor must seed the home-config volume with the SAME
  # gateway-wired OpenCode config as the opencode flavor (its bundled
  # engine reads the user config the same way), with update checks off,
  # the dummy-key phantom providers disabled (openai = OpenAI,
  # opencode = OpenCode Zen; both auto-load from the compose dummies
  # otherwise), and no key material of its own.
  if docker run --rm --entrypoint bash ai-chamber:latest -c '
       node -e "
         const fs = require(\"node:fs\");
         const c = JSON.parse(fs.readFileSync(\"/root/.config/opencode/opencode.json\", \"utf8\"));
         if (c.update !== \"disable\") process.exit(1);
         const urls = Object.values(c.providers).map(p => p.settings.baseURL);
         if (urls.length < 2 || !urls.every(u => u.startsWith(\"http://host.docker.internal:4000/\"))) process.exit(1);
         if (JSON.stringify(c).match(/(oc_sk_|sk-deepseek)/)) process.exit(1);
         const d = c.disabled_providers || [];
         if (!d.includes(\"openai\") || !d.includes(\"opencode\")) process.exit(1);
       "
     ' >/dev/null 2>&1; then
    ok "ai-chamber : baked config gateway-wired, phantoms disabled"
  else
    bad "ai-chamber : baked config (gateway wiring / disabled_providers)"
  fi
fi
if image_exists ai-pi:latest; then
  # The pi flavor must seed the pi-home volume with gateway-wired agent
  # config (DeepSeek via the models.json provider override; default model
  # + scoped picker via settings.json — enabledModels leads with the
  # exact default because scoped[0] beats defaultModel at startup), hold
  # no key material, and carry a pi package whose bundled catalog AND
  # pi-ai data file are both rewritten off opencode.ai onto the gateway
  # (the CLI reads the bundle; the JSON alone would be a silent bypass).
  # PI_OFFLINE pinning is asserted in the concurrency section, where the
  # rendered compose config is available.
  if docker run --rm --entrypoint bash ai-pi:latest -c '
       set -e
       test -f /root/.pi/agent/models.json
       test -f /root/.pi/agent/settings.json
       node -e "
         const fs = require(\"node:fs\");
         const m = JSON.parse(fs.readFileSync(\"/root/.pi/agent/models.json\", \"utf8\"));
         if (m.providers.deepseek.baseUrl !== \"http://host.docker.internal:4000/deepseek/v1\") process.exit(1);
         const s = JSON.parse(fs.readFileSync(\"/root/.pi/agent/settings.json\", \"utf8\"));
         if (s.defaultProvider !== \"deepseek\" || s.defaultModel !== \"deepseek-flash\") process.exit(1);
         const e = s.enabledModels || [];
         if (e[0] !== \"deepseek/deepseek-flash\" || !e.includes(\"deepseek/*\") || !e.includes(\"opencode-go/*\")) process.exit(1);
         if (JSON.stringify(m).match(/(oc_sk_|sk-deepseek)/) || JSON.stringify(s).match(/(oc_sk_|sk-deepseek)/)) process.exit(1);
       "
       pkg="$(npm root -g)/@earendil-works/pi-coding-agent"
       pia="$pkg/node_modules/@earendil-works/pi-ai/dist"
       test -f "$pia/providers/data/opencode-go.json"
       if grep -rq "https://opencode.ai/inference/go/" "$pkg/dist" "$pia"; then exit 1; fi
       grep -rq "http://host.docker.internal:4000/opencode-go/inference/go/" "$pkg/dist"
       grep -q "http://host.docker.internal:4000/opencode-go/inference/go/" "$pia/providers/data/opencode-go.json"
     ' >/dev/null 2>&1; then
    ok "ai-pi : baked config gateway-wired; bundle+catalog rewritten off opencode.ai"
  else
    bad "ai-pi : baked config / catalog rewrite (Dockerfile pi stage)"
  fi
fi
check_tool "shared: node"                    ai-opencode:latest  node  --version
check_tool "shared: tsc (typescript)"        ai-opencode:latest  tsc   --version
check_tool "shared: rustc"                   ai-opencode:latest  rustc --version
check_tool "shared: go"                      ai-opencode:latest  go    version
check_tool "shared: uv"                      ai-opencode:latest  uv    --version
# agent-git-auth with no GIT_SSH_KEY_B64 exits 0 ("nothing to install") —
# asserting both presence and the safe no-op behavior.
check_tool "shared: agent-git-auth (no-op unless opted in)" ai-whiteboard:latest agent-git-auth

echo "== sandbox semantics (one full sysbox boot — takes a few seconds) =="
if image_exists ai-opencode:latest; then
  OUT="$(docker run --rm --runtime=sysbox-runc ai-opencode:latest bash -lc '
    set -e
    # inner daemon answers
    docker info --format "{{.ServerVersion}}" >/dev/null
    # ...and is PRIVATE to this sandbox (no outer containers leak in)
    [ -z "$(docker ps -aq)" ]
    # user namespace is really in effect: inside-UID 0 maps to a non-zero
    # outside UID (typically 165536) — root inside, unprivileged on the VM
    [ "$(awk "NR==1{print \$2}" /proc/self/uid_map)" != "0" ]
    node --version >/dev/null && rustc --version >/dev/null && opencode --version >/dev/null
    # the uv-managed cpython is really there, and bare python3 points at it
    uv python find >/dev/null && python3 --version >/dev/null
    # inner daemon can start a container (best effort: the pull needs
    # network/mirror; mirror health is asserted in the VM section)
    docker run --rm hello-world >/dev/null 2>&1 || true
  ' 2>&1)"
  RC=$?
  if [ $RC -eq 0 ]; then
    ok "sysbox sandbox: inner docker + isolation + OpenCode + toolchains"
  else
    bad "sysbox sandbox boot (details below)"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
else
  bad "sandbox semantics skipped — ai-opencode:latest missing"
fi

echo "== all flavors, one dir, concurrently (the suffix model) =="
# Boots the same project dir as all FIVE flavors at once: separate
# compose projects (bare name vs -dsh vs -chamber vs -pi vs -clean),
# disjoint volumes/networks, the opt-in ports window merged for both web
# flavors with the dsh/chamber overrides REPLACING the opencode one
# (!override) while pi keeps the plain window, OS-env SANDBOX_IMAGE
# beating --env-file, one ad-hoc expose relay answering on the VM
# loopback, and the designed loud refusal of an in-window relay claim.
# This mirrors what the Justfile's compose wrapper builds for `up <p>` +
# `up <p>-dsh` + `up <p>-chamber` + `up <p>-pi` (+ `up <p>-clean`, the
# windowless leg — see below).
SMOKE="smoke-conc-$$"
SMOKE_DIR="/mnt/projects/$SMOKE"
SMOKE_CFG="$(mktemp -d)"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if ! image_exists ai-opencode:latest || ! image_exists ai-deepseek:latest \
   || ! image_exists ai-whiteboard:latest || ! image_exists ai-chamber:latest \
   || ! image_exists ai-pi:latest; then
  rm -rf "$SMOKE_CFG"
  bad "concurrency smoke skipped — build all five flavors first (just build)"
else
  mkdir -p "$SMOKE_DIR"
  # The conflicting SANDBOX_IMAGE line is deliberate: proves OS env wins.
  # DSH_PORT=3099 and CHAMBER_PORT=3100 are deliberately NOT the 3080/3090
  # defaults: a REAL project may be up on the VM (e.g. the user's own) —
  # the smoke must never claim its port. Same idea as the windows below
  # (3530s / 3540s / 3550s). Config lives in $SMOKE_CFG (/mnt/sandbox-cfg is
  # read-only inside the VM).
  printf '%s\n' \
    'SANDBOX_IMAGE=ai-whiteboard:latest' \
    'SANDBOX_PORTS=1' \
    'PORT_BASE=3530' 'PORT_BASE_END=3539' \
    'DSH_PORT_BASE=3540' 'DSH_PORT_BASE_END=3549' \
    'DSH_PORT=3099' \
    'CHAMBER_PORT_BASE=3550' 'CHAMBER_PORT_BASE_END=3559' \
    'CHAMBER_PORT=3100' \
    > "$SMOKE_CFG/.sandbox.env"

  SANDBOX_IMAGE=ai-opencode:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE" up -d >/dev/null 2>&1 \
    && ok "conc: opencode sandbox boots (project $SMOKE)" \
    || bad "conc: opencode sandbox boots (project $SMOKE)"

  SANDBOX_IMAGE=ai-deepseek:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.dsh.yaml" -f "$REPO_DIR/sandbox/compose.dsh.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-dsh" up -d >/dev/null 2>&1 \
    && ok "conc: dsh sandbox boots alongside (project $SMOKE-dsh)" \
    || bad "conc: dsh sandbox boots alongside (project $SMOKE-dsh)"

  # The -clean leg runs WINDOWLESS on purpose: the smoke env's single
  # PORT_BASE is already claimed by the opencode project — a second
  # claim is the designed loud failure (concurrent window projects need
  # distinct ranges; the dsh/chamber legs show the per-flavor windows
  # instead).
  SANDBOX_IMAGE=ai-whiteboard:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-clean" up -d >/dev/null 2>&1 \
    && ok "conc: whiteboard (-clean) boots alongside the agent flavors" \
    || bad "conc: whiteboard (-clean) boots alongside the agent flavors"

  SANDBOX_IMAGE=ai-chamber:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.chamber.yaml" -f "$REPO_DIR/sandbox/compose.chamber.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-chamber" up -d >/dev/null 2>&1 \
    && ok "conc: chamber sandbox boots alongside (project $SMOKE-chamber)" \
    || bad "conc: chamber sandbox boots alongside (project $SMOKE-chamber)"

  # The pi leg also runs WINDOWLESS (same PORT_BASE collision logic as
  # -clean): its plain-window behavior is asserted on the rendered
  # config below instead of by claiming the range a second time.
  SANDBOX_IMAGE=ai-pi:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    -f "$REPO_DIR/sandbox/compose.pi.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-pi" up -d >/dev/null 2>&1 \
    && ok "conc: pi sandbox boots alongside (project $SMOKE-pi)" \
    || bad "conc: pi sandbox boots alongside (project $SMOKE-pi)"

  if docker ps --filter name="^${SMOKE}-agent-1$" --filter status=running -q | grep -q . \
     && docker ps --filter name="^${SMOKE}-dsh-agent-1$" --filter status=running -q | grep -q . \
     && docker ps --filter name="^${SMOKE}-chamber-agent-1$" --filter status=running -q | grep -q . \
     && docker ps --filter name="^${SMOKE}-pi-agent-1$" --filter status=running -q | grep -q . \
     && docker ps --filter name="^${SMOKE}-clean-agent-1$" --filter status=running -q | grep -q .; then
    ok "conc: all five service containers running side by side"
  else
    bad "conc: all five service containers running side by side"
  fi

  if docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}_inner-docker-data$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-dsh_inner-docker-data$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-dsh_dsh-home$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-chamber_inner-docker-data$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-pi_inner-docker-data$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-pi_pi-home$" \
     && docker volume ls --format '{{.Name}}' | grep -q "^${SMOKE}-clean_inner-docker-data$"; then
    ok "conc: per-flavor volume namespaces (no shared docker stores)"
  else
    bad "conc: per-flavor volume namespaces (no shared docker stores)"
  fi

  CFG="$(SANDBOX_IMAGE=ai-deepseek:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.dsh.yaml" -f "$REPO_DIR/sandbox/compose.dsh.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-dsh" config 2>/dev/null || true)"
  if printf '%s' "$CFG" | grep -q "3540" && printf '%s' "$CFG" | grep -q "3549" \
     && ! printf '%s' "$CFG" | grep -q "3530"; then
    ok "conc: dsh !override replaces the opencode window (compose >= 2.24)"
  else
    bad "conc: dsh !override replaces the opencode window (compose >= 2.24 required?)"
  fi
  # Same env, but without the opt-in dsh ports file: UI only, no dev window.
  CFG_NOPORTS="$(SANDBOX_IMAGE=ai-deepseek:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    -f "$REPO_DIR/sandbox/compose.dsh.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-dsh" config 2>/dev/null || true)"
  if printf '%s' "$CFG_NOPORTS" | grep -q "3080" \
     && ! printf '%s' "$CFG_NOPORTS" | grep -q "3540" \
     && ! printf '%s' "$CFG_NOPORTS" | grep -q "3530"; then
    ok "conc: dsh dev window is opt-in (compose.dsh.ports.yaml only)"
  else
    bad "conc: dsh dev window leaked without SANDBOX_PORTS"
  fi
  if printf '%s' "$CFG" | grep -q "image: ai-deepseek"; then
    ok "conc: OS env SANDBOX_IMAGE beats the --env-file value"
  else
    bad "conc: OS env SANDBOX_IMAGE beats the --env-file value"
  fi

  # Chamber mirrors the dsh checks: the !override window, the opt-in dev
  # window, and the telemetry floor the base compose renders into EVERY
  # flavor's environment block. The env greps accept both renderings:
  # `docker compose config` normalizes list-style entries to map form
  # (`DO_NOT_TRACK: "1"`), so a literal `DO_NOT_TRACK=1` grep would
  # never match — the patterns cover map and list forms alike.
  CFG_CH="$(SANDBOX_IMAGE=ai-chamber:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.chamber.yaml" -f "$REPO_DIR/sandbox/compose.chamber.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-chamber" config 2>/dev/null || true)"
  if printf '%s' "$CFG_CH" | grep -q "3550" && printf '%s' "$CFG_CH" | grep -q "3559" \
     && ! printf '%s' "$CFG_CH" | grep -q "3530" \
     && printf '%s' "$CFG_CH" | grep -qE 'DO_NOT_TRACK(: |=)"?1"?' \
     && printf '%s' "$CFG_CH" | grep -qE 'DISABLE_TELEMETRY(: |=)"?1"?' \
     && printf '%s' "$CFG_CH" | grep -qE 'DSH_TELEMETRY_MODE(: |=)"?DISABLED"?'; then
    ok "conc: chamber !override replaces the opencode window; telemetry floor rendered"
  else
    bad "conc: chamber !override / telemetry floor (compose >= 2.24 required?)"
  fi
  # Same env, but without the opt-in chamber ports file: UI only, no dev window.
  CFG_CH_NOPORTS="$(SANDBOX_IMAGE=ai-chamber:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    -f "$REPO_DIR/sandbox/compose.chamber.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-chamber" config 2>/dev/null || true)"
  if printf '%s' "$CFG_CH_NOPORTS" | grep -q "3000" \
     && ! printf '%s' "$CFG_CH_NOPORTS" | grep -q "3550" \
     && ! printf '%s' "$CFG_CH_NOPORTS" | grep -q "3530"; then
    ok "conc: chamber dev window is opt-in (compose.chamber.ports.yaml only)"
  else
    bad "conc: chamber dev window leaked without SANDBOX_PORTS"
  fi

  # Pi mirrors the chamber config checks with the opposite ports
  # expectation: compose.pi.yaml has NO ports key, so WITH the opt-in
  # ports file merged the plain window survives untouched (no
  # !override), and the routing-load-bearing PI_OFFLINE pin renders into
  # the environment (map form, like the telemetry floor greps above).
  CFG_PI="$(SANDBOX_IMAGE=ai-pi:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.pi.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-pi" config 2>/dev/null || true)"
  if printf '%s' "$CFG_PI" | grep -q "3530" && printf '%s' "$CFG_PI" | grep -qE 'PI_OFFLINE(: |=)"?1"?'; then
    ok "conc: pi keeps the plain ports window; PI_OFFLINE pinned"
  else
    bad "conc: pi ports window / PI_OFFLINE (compose.pi.yaml)"
  fi

  # Relay end-to-end: a listener inside the sandbox, relayed to the VM's
  # loopback via service-name DNS. Port 3611 is OUTSIDE both windows on
  # purpose — an in-window port (3531) is claimed by the smoke project's
  # own PORT_BASE publish already; that refusal gets its own assertion
  # right after (host-docker collision semantics, by design).
  RPORT=3611
  cid="$(docker ps -q --filter name="^${SMOKE}-agent-1$" | head -1)"
  if [ -n "$cid" ]; then
    docker exec -d "$cid" python3 -m http.server $RPORT >/dev/null 2>&1
    sleep 1
    docker rm -f "${SMOKE}-expose-$RPORT" >/dev/null 2>&1 || true
    if docker run -d --rm --name "${SMOKE}-expose-$RPORT" \
         --network "${SMOKE}_default" \
         -p 127.0.0.1:$RPORT:$RPORT \
         --label ai-sandbox.relay="$SMOKE" --label ai-sandbox.target=agent:$RPORT \
         alpine/socat tcp-listen:$RPORT,fork,reuseaddr tcp:agent:$RPORT >/dev/null 2>&1; then
      if curl -sf --max-time 8 "http://127.0.0.1:$RPORT/" >/dev/null 2>&1; then
        ok "conc: expose relay serves loopback via service-name DNS"
      else
        bad "conc: expose relay answered (curl through socat + agent DNS)"
      fi
      docker rm -f "${SMOKE}-expose-$RPORT" >/dev/null 2>&1 || true
    else
      bad "conc: expose relay started (alpine/socat via the mirror?)"
    fi
    # The designed conflict: a relay claiming a port the window already
    # holds must fail loudly — never a silent remap.
    docker rm -f "${SMOKE}-expose-conflict" >/dev/null 2>&1 || true
    if docker run -d --rm --name "${SMOKE}-expose-conflict" \
         --network "${SMOKE}_default" \
         -p 127.0.0.1:3531:3531 \
         --label ai-sandbox.relay="$SMOKE" --label ai-sandbox.target=agent:3531 \
         alpine/socat tcp-listen:3531,fork,reuseaddr tcp:agent:3531 >/dev/null 2>&1; then
      docker rm -f "${SMOKE}-expose-conflict" >/dev/null 2>&1 || true
      bad "conc: in-window relay claim NOT refused (3531 sits inside the 3530-3539 window)"
    else
      ok "conc: in-window relay claim refused loudly (port already allocated)"
    fi
  else
    bad "conc: expose relay — opencode container missing"
  fi

  # The dsh web UI check proves the PUBLISH + launcher are up — any HTTP
  # status counts (DSH auth-fences bare requests: a 401/403 still proves
  # the port answers; the browser flow does the real validation).
  dsh_code=""
  dsh_i=0
  while [ "$dsh_i" -lt 12 ]; do
    dsh_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:3099/" 2>/dev/null || true)"
    case "$dsh_code" in
        ""|000) sleep 5; dsh_i=$((dsh_i + 1)) ;;
        *) break ;;
    esac
  done
  case "$dsh_code" in
      ""|000) bad "conc: dsh web UI on 127.0.0.1:3099 — no HTTP response after ~60s (last code: '${dsh_code:-none}' — boot slow? re-run verify)" ;;
      *) ok "conc: dsh web UI answers on 127.0.0.1:3099 (HTTP $dsh_code — any status proves the publish + launcher are up)" ;;
  esac

  # The chamber web UI check proves the PUBLISH + launcher + the bundled
  # OpenCode server are up — any HTTP status counts (the UI password
  # fences the API; the shell page itself still proves the port answers).
  ch_code=""
  ch_i=0
  while [ "$ch_i" -lt 12 ]; do
    ch_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:3100/" 2>/dev/null || true)"
    case "$ch_code" in
        ""|000) sleep 5; ch_i=$((ch_i + 1)) ;;
        *) break ;;
    esac
  done
  case "$ch_code" in
      ""|000) bad "conc: chamber web UI on 127.0.0.1:3100 — no HTTP response after ~60s (last code: '${ch_code:-none}' — boot slow? re-run verify)" ;;
      *) ok "conc: chamber web UI answers on 127.0.0.1:3100 (HTTP $ch_code — any status proves the publish + launcher are up)" ;;
  esac

  # sweep every smoke relay by label (name-agnostic — covers any variant a
  # killed run might have left), then every project down -v
  relay_ids="$(docker ps -aq --filter label=ai-sandbox.relay="$SMOKE" 2>/dev/null)"
  [ -n "$relay_ids" ] && docker rm -f $relay_ids >/dev/null 2>&1 || true
  SANDBOX_IMAGE=ai-opencode:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE" down -v >/dev/null 2>&1 || true
  SANDBOX_IMAGE=ai-deepseek:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.dsh.yaml" -f "$REPO_DIR/sandbox/compose.dsh.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-dsh" down -v >/dev/null 2>&1 || true
  SANDBOX_IMAGE=ai-chamber:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" -f "$REPO_DIR/sandbox/compose.ports.yaml" \
    -f "$REPO_DIR/sandbox/compose.chamber.yaml" -f "$REPO_DIR/sandbox/compose.chamber.ports.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-chamber" down -v >/dev/null 2>&1 || true
  SANDBOX_IMAGE=ai-pi:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    -f "$REPO_DIR/sandbox/compose.pi.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-pi" down -v >/dev/null 2>&1 || true
  SANDBOX_IMAGE=ai-whiteboard:latest SANDBOX_CFG_DIR="$SMOKE_CFG" docker compose --env-file "$SMOKE_CFG/.sandbox.env" \
    -f "$REPO_DIR/sandbox/compose.sandbox.yaml" \
    --project-directory "$SMOKE_DIR" --project-name "$SMOKE-clean" down -v >/dev/null 2>&1 || true
  rm -rf "$SMOKE_DIR" "$SMOKE_CFG"
  if ! docker ps -aq --filter name="^${SMOKE}" | grep -q . && ! docker volume ls -q | grep -q "^${SMOKE}"; then
    ok "conc: teardown clean (containers, volumes, smoke dir gone)"
  else
    bad "conc: teardown — residue left behind"
  fi
fi

echo
echo "result: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
