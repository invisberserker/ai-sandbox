#!/usr/bin/env bash
# =============================================================================
# docker-entrypoint.sh — inner dockerd supervisor for ai-sandbox images
# =============================================================================
# Runs as PID 1 inside sysbox sandboxes. Two jobs:
#
#   1. Bring up the sandbox's PRIVATE inner dockerd, so the agent has real
#      docker with natural localhost semantics (`docker compose up -d
#      postgres` → localhost:5432 works, dies with the sandbox, invisible to
#      other projects).
#
#   2. SUPERVISE it. /var/lib/docker inside a sandbox is a PERSISTENT named
#      volume. A naive `exec "$@"` entrypoint makes the session PID 1; on
#      `docker stop` the inner dockerd gets SIGKILLed after the grace period
#      — mid-write, on a persistent volume — which is how image stores get
#      corrupted and sandboxes start failing "mysteriously". This script
#      forwards stop signals to the session, then shuts dockerd down cleanly.
#
# Debug knobs (set via compose env or docker run -e):
#   SANDBOX_DEBUG=1        print docker version at boot + dockerd log tail
#                          on exit
#   SANDBOX_DNS=<ip>       pin the inner daemon's DNS upstream (trusted
#                          as-is — skips the boot-time gateway probe)
#   SANDBOX_NO_MIRROR=1    don't point the inner daemon at the VM registry
#                          mirror (for running images outside this VM)
#   SANDBOX_MIRROR_HOST=h  override mirror host (default host.docker.internal)
#   SANDBOX_NO_DOCKERD=1   don't start the inner dockerd at all — the
#                          fallback profile (runtime: runc + outer docker
#                          socket mount) sets this. The session is still
#                          supervised; `docker` talks to the OUTER daemon.
#                          Also skips the stale-socket cleanup, which would
#                          try to rm the bind-mounted outer socket (EBUSY
#                          under set -e = instant container death).
# =============================================================================
set -Eeuo pipefail

log() { printf '[sandbox-init] %s\n' "$*" >&2; }

# --- 1. Clear stale state from any previous unclean run -----------------------
# Pid/socket files live in the container's ephemeral layer, but leftovers in
# image layers or volume state can wedge dockerd on boot. SKIPPED under
# SANDBOX_NO_DOCKERD: on the fallback profile that path is a bind-mounted
# OUTER socket, and rm'ing a mountpoint is EBUSY — fatal under set -e.
if [ -z "${SANDBOX_NO_DOCKERD:-}" ]; then
  rm -f /var/run/docker.pid /var/run/docker.sock \
        /run/docker.pid /run/docker.sock \
        /run/containerd/containerd.pid \
        /run/docker/plugins/sandbox-netguard.sock \
        /run/sandbox-netguard/policy.json \
        /run/sandbox-netguard/serve.pid \
        /run/sandbox-netguard/stopping
  # Drop any leftover docker0 so a new --bip always takes effect cleanly.
  ip link del docker0 2>/dev/null || true
fi

# --- 2. Build-cache directories (named volume at /var/cache/build-targets) ----
mkdir -p "${CARGO_TARGET_DIR:-/var/cache/build-targets/cargo}" \
         "${GOCACHE:-/var/cache/build-targets/go-build}" \
         "${GOMODCACHE:-/var/cache/build-targets/go-mod}" \
         "${npm_config_cache:-/var/cache/build-targets/npm}" \
         "${UV_CACHE_DIR:-/var/cache/build-targets/uv}"

# --- 2b. Git push guardrail & container-only agent identity -------------------
# By default, /etc/gitconfig rewrites remote push URLs to sandbox-push-disabled://
# (complementing the /usr/local/bin/git wrapper). Strip that block only when
# SANDBOX_ALLOW_GIT_PUSH=1 is opted in via .sandbox.env. Also apply
# GIT_AGENT_NAME/EMAIL (and GIT_SSH_KEY_B64 if set) at boot so non-interactive
# web UIs (-dsh/-ch) and agent subprocesses inherit them without touching
# /workspace/.git/config.
if [ "${SANDBOX_ALLOW_GIT_PUSH:-0}" = "1" ]; then
  /usr/bin/git config --system --remove-section 'url.sandbox-push-disabled://' 2>/dev/null || true
fi
if [ -x /usr/local/bin/agent-git-auth ]; then
  /usr/local/bin/agent-git-auth --quiet || true
fi

# --- 3. Inner dockerd flags (skipped entirely under SANDBOX_NO_DOCKERD) -------
# DNS: outer compose gives this sandbox resolv.conf 127.0.0.11 (docker's
# embedded DNS). The inner daemon REFUSES 127.x upstreams and would silently
# fall back to 8.8.8.8 — surprise egress. The default gateway is the usual
# candidate (the VM bridge is EXPECTED to forward to the VM's resolver) —
# but nothing in the provisioning installs that forwarder, and this stack
# is also run dogfooded/nested where the outer gateway has no :53 listener
# at all: either way, blindly trusting the gateway left every inner
# container with dead DNS. So VERIFY the candidate with a live query
# before trusting it (dnsutils is baked into the base image), and fall
# back loudly — unlike dockerd's own silent 8.8.8.8.
dns_probe() { # dns_probe <ip> — true iff <ip>:53 answers a DNS query
  [ -n "${1:-}" ] || return 1
  dig +time=1 +tries=1 "@$1" docker.com A >/dev/null 2>&1
}
if [ -z "${SANDBOX_NO_DOCKERD:-}" ]; then
  HOST_GW="$(ip route show default 2>/dev/null | awk '{print $3; exit}' || true)"
  if [ -n "${SANDBOX_DNS:-}" ]; then
    INNER_DNS="${SANDBOX_DNS}"    # explicit pin — trusted as-is
  elif dns_probe "${HOST_GW:-}"; then
    INNER_DNS="${HOST_GW}"        # the intended case: bridge forwards DNS
  else
    log "gateway ${HOST_GW:-<none>} has no DNS listener — inner containers get 1.1.1.1 (pin another with SANDBOX_DNS)"
    INNER_DNS="1.1.1.1"
  fi

  # Registry mirror: the VM's pull-through cache (vm/ai-box.yaml step 5) so
  # the Nth sandbox pulling postgres:16 is a LAN-speed operation.
  # NOTE the matching --insecure-registry: the mirror speaks plain HTTP and,
  # seen from inside the sandbox, is NOT on loopback (dockerd only implies
  # insecure for 127.x) — without the flag every pull through the mirror
  # fails TLS negotiation.
  MIRROR_ARGS=()
  if [ -z "${SANDBOX_NO_MIRROR:-}" ]; then
    MIRROR_HOST="${SANDBOX_MIRROR_HOST:-host.docker.internal}"
    MIRROR_ARGS=(--registry-mirror "http://${MIRROR_HOST}:5000"
                 --insecure-registry "${MIRROR_HOST}:5000")
    log "using registry mirror http://${MIRROR_HOST}:5000"
  fi

  NETGUARD_DIR="/run/sandbox-netguard"
  NETGUARD_POLICY="${NETGUARD_DIR}/policy.json"
  NETGUARD_SOCK="/run/docker/plugins/sandbox-netguard.sock"
  NETGUARD_PID_FILE="${NETGUARD_DIR}/serve.pid"
  NETGUARD_STOP_FILE="${NETGUARD_DIR}/stopping"
  NETGUARD_LOG="/var/log/sandbox-netguard.log"
  mkdir -p "${NETGUARD_DIR}" /run/docker/plugins

  PLAN_ARGS=(--policy "${NETGUARD_POLICY}" --dns "${INNER_DNS}" --emit-flags)
  if [ -n "${MIRROR_HOST:-}" ]; then
    PLAN_ARGS+=(--mirror-host "${MIRROR_HOST}")
  fi
  mapfile -t NET_POOL_ARGS < <(/usr/local/bin/sandbox-netguard plan "${PLAN_ARGS[@]}")
  if [ "${#NET_POOL_ARGS[@]}" -lt 2 ]; then
    log "ERROR: sandbox-netguard plan failed to produce --bip and --default-address-pool flags"
    exit 1
  fi

  # Supervise the AuthZ plugin (fail-closed if it disappears mid-request).
  (
    while [ ! -f "${NETGUARD_STOP_FILE}" ]; do
      /usr/local/bin/sandbox-netguard serve \
        --policy "${NETGUARD_POLICY}" \
        --socket "${NETGUARD_SOCK}" \
        --pid-file "${NETGUARD_PID_FILE}" \
        >>"${NETGUARD_LOG}" 2>&1 || true
      [ -f "${NETGUARD_STOP_FILE}" ] && break
      sleep 0.2
    done
  ) &
  NETGUARD_SUP_PID=$!

  NETGUARD_READY=false
  for _ in $(seq 1 50); do                 # up to 5s
    if /usr/local/bin/sandbox-netguard ping --socket "${NETGUARD_SOCK}"; then
      NETGUARD_READY=true
      break
    fi
    if ! kill -0 "${NETGUARD_SUP_PID}" 2>/dev/null; then
      log "ERROR: sandbox-netguard exited on startup. Log tail:"
      tail -n 30 "${NETGUARD_LOG}" >&2 || true
      exit 1
    fi
    sleep 0.1
  done
  if [ "${NETGUARD_READY}" != true ]; then
    log "ERROR: timed out waiting for sandbox-netguard. Log tail:"
    tail -n 30 "${NETGUARD_LOG}" >&2 || true
    exit 1
  fi

  log "starting inner dockerd (dns=${INNER_DNS})"
  dockerd \
    --host=unix:///var/run/docker.sock \
    --storage-driver=overlay2 \
    --dns="${INNER_DNS}" \
    --ip6tables=false \
    --authorization-plugin=sandbox-netguard \
    "${NET_POOL_ARGS[@]}" \
    "${MIRROR_ARGS[@]+"${MIRROR_ARGS[@]}"}" \
    >/var/log/dockerd.log 2>&1 &
  DOCKERD_PID=$!

  # ip6tables=false: dual-stack NAT setup under user namespaces is flaky on
  # several kernel/nft combinations; IPv4-only NAT is the boring, reliable
  # choice for a dev sandbox. Revisit only with a concrete need.

  # --- 4. Readiness: fail LOUD (with logs), never by hanging ---------------------
  READY=false
  for _ in $(seq 1 240); do               # up to 60s; cold volume mounts can be slow
    if docker info >/dev/null 2>&1; then READY=true; break; fi
    if ! kill -0 "${DOCKERD_PID}" 2>/dev/null; then
      log "ERROR: inner dockerd crashed on startup. Log tail:"
      tail -n 50 /var/log/dockerd.log >&2 || true
      exit 1
    fi
    sleep 0.25
  done
  if [ "${READY}" != true ]; then
    log "ERROR: timed out waiting for inner dockerd. Log tail:"
    tail -n 50 /var/log/dockerd.log >&2 || true
    exit 1
  fi
  log "inner docker ready ($(docker --version 2>/dev/null || true))"

  # Auto-heal persisted conflicting inner networks and assert outbound routing
  # to host.docker.internal / host gateway before handing control to the session.
  if ! /usr/local/bin/sandbox-netguard cleanup --policy "${NETGUARD_POLICY}"; then
    log "ERROR: sandbox-netguard boot cleanup/route check failed — aborting startup"
    kill -TERM "${DOCKERD_PID}" 2>/dev/null || true
    wait "${DOCKERD_PID}" 2>/dev/null || true
    touch "${NETGUARD_STOP_FILE}"
    kill -TERM "${NETGUARD_SUP_PID}" 2>/dev/null || true
    wait "${NETGUARD_SUP_PID}" 2>/dev/null || true
    exit 1
  fi
else
  log "SANDBOX_NO_DOCKERD set — inner dockerd skipped; docker talks to the OUTER daemon"
fi

if [ "${SANDBOX_DEBUG:-}" = "1" ]; then
  docker version || true
fi

# --- 5. Run the session (shell / agent CLI / script) and supervise ----------------
# The session needs the REAL stdin, but a non-interactive shell points
# background jobs at /dev/null (instant EOF — the container used to die
# right after "inner docker ready"). Save fd0 and hand it over explicitly.
# No `set -m`: job control would put the session in its OWN process
# group, and on the container's tty a non-foreground group that reads
# gets SIGTTIN (exit 128+21 = 149).
exec 3<&0
shutdown() {
  # Called on SIGTERM/SIGINT (docker stop, Ctrl-C) and on session exit.
  trap - TERM INT
  # Session first, with SIGHUP: an interactive bash on the compose PTY
  # (tty: true → `just up`) IGNORES SIGTERM — a TERM here hangs the stop
  # until docker's grace-period SIGKILL. HUP is honored and propagates to
  # the session's jobs; escalate to KILL if it lingers.
  kill -HUP "${CMD_PID:-0}" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "${CMD_PID:-0}" 2>/dev/null || break
    sleep 0.25
  done
  kill -KILL "${CMD_PID:-0}" 2>/dev/null || true
  wait "${CMD_PID:-0}" 2>/dev/null || true
  # Inner dockerd: graceful TERM (a daemon honors it), bounded flush,
  # then KILL. Under SANDBOX_NO_DOCKERD there is nothing to flush.
  if [ -n "${DOCKERD_PID:-}" ]; then
    kill -TERM "${DOCKERD_PID}" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "${DOCKERD_PID}" 2>/dev/null || break
      sleep 0.25
    done
    kill -KILL "${DOCKERD_PID}" 2>/dev/null || true
    wait "${DOCKERD_PID}" 2>/dev/null || true
  fi
  # Stop sandbox-netguard ONLY AFTER inner dockerd has exited so dockerd
  # never hits a dead AuthZ socket during graceful teardown.
  if [ -n "${NETGUARD_SUP_PID:-}" ]; then
    touch "${NETGUARD_STOP_FILE}"
    if [ -f "${NETGUARD_PID_FILE}" ]; then
      NG_PID="$(cat "${NETGUARD_PID_FILE}" 2>/dev/null || true)"
      if [ -n "${NG_PID}" ]; then
        kill -TERM "${NG_PID}" 2>/dev/null || true
      fi
    fi
    kill -TERM "${NETGUARD_SUP_PID}" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "${NETGUARD_SUP_PID}" 2>/dev/null || break
      sleep 0.1
    done
    if [ -f "${NETGUARD_PID_FILE}" ]; then
      NG_PID="$(cat "${NETGUARD_PID_FILE}" 2>/dev/null || true)"
      if [ -n "${NG_PID}" ]; then
        kill -KILL "${NG_PID}" 2>/dev/null || true
      fi
    fi
    kill -KILL "${NETGUARD_SUP_PID}" 2>/dev/null || true
    wait "${NETGUARD_SUP_PID}" 2>/dev/null || true
    rm -f "${NETGUARD_SOCK}"
  fi
  if [ "${SANDBOX_DEBUG:-}" = "1" ]; then
    log "dockerd log tail:"; tail -n 20 /var/log/dockerd.log >&2 || true
    if [ -f /var/log/sandbox-netguard.log ]; then
      log "sandbox-netguard log tail:"; tail -n 20 /var/log/sandbox-netguard.log >&2 || true
    fi
  fi
}
trap shutdown TERM INT

"$@" <&3 &
CMD_PID=$!
EXIT=0
wait "${CMD_PID}" || EXIT=$?
shutdown
exit "${EXIT}"
