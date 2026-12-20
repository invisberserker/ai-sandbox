# Runbook — troubleshooting

Symptoms → causes → fixes. When in doubt: `box verify` first; it narrows
the layer faster than reading logs.

## Two network layers

Read this before debugging any port.

```
[inner container]──inner netns──[sandbox netns]──bridge──[VM]──lima forward──[macOS]
                                └─ dev servers bind HERE
```

- Lima auto-forwards only what binds **in the VM** (including ports the
  OUTER daemon publishes).
- A dev server or INNER-daemon `-p` publish binds in the **sandbox's**
  netns — invisible to lima. Two ways to bridge it:
  - **persistent window** (known, contiguous dev ports): set
    `SANDBOX_PORTS=1` + `PORT_BASE`/`PORT_BASE_END` in the project's
    `.sandbox.env` — the Justfile merges `sandbox/compose.ports.yaml` on
    `box up`, publishing your window AS-IS (sandbox port N → Mac
    localhost:N). The DSH and OpenChamber UIs are routed separately by
    Caddy on VM port `4080` (`WEBUI_PORT`); with `SANDBOX_PORTS=1` on,
    the `-dsh`/`-ch` flavors replace the base window with their own
    (`DSH_PORT_BASE`/`CHAMBER_PORT_BASE`), so all flavors of one dir
    coexist (the `-pi` flavor, like the bare one, keeps the base window).
  - **ad-hoc relay** (any port, any time, live `shell` sessions too):
    `box expose <name> [HOST:CONTAINER]` — a throwaway socat relay on
    the project's own network, targeting the compose service name (a
    sandbox recreate is absorbed via DNS). `box expose <name>` (no
    spec) lists what the sandbox is listening on; `box unexpose`
    releases relays (`--all` = every relay on the VM). The VM's own
    listeners (gateway `:4000`, Web UI proxy `:4080`, mirror `:5000`) are
    reserved — claiming them fails loudly.
- Rule of thumb when a port doesn't appear on the Mac: figure out which of
  the two boxes it bound in. `limactl shell ai-box` + `ss -ltn` inside the
  VM shows layer 2; relays show up as containers named
  `<project>-expose-<port>` (label `ai-sandbox.relay`); from there it's
  the window, a binding address, or an un-exposed port. Dev servers must
  bind `0.0.0.0` inside the sandbox (`vite --host`) — loopback-only
  listeners are invisible to any publish or relay.
- The web-UI flavors are fronted by the VM-side Caddy reverse proxy
  (`ai-webui.service` on `127.0.0.1:4080`), which lima forwards to macOS
  `127.0.0.1:4080`. `box up <p>-dsh` routes `http://<p>-dsh.localhost:4080`
  to the container's `:3080` over the compose network, and `box up <p>-ch`
  routes `http://<p>-ch.localhost:4080` to `:3000` — no raw UI ports are
  published on VM loopback, and `box open <p>-dsh|-ch` handles auth/passwords
  and opens your browser (or inspect `box logs <p>-ch`).

**Worked example — fullstack web app, TUI and web flavors up.** Project
`webapp`, vite on sandbox :5173, API on :5174. In
`~/.config/ai-sandbox-projects/webapp/.sandbox.env`:

```bash
SANDBOX_PORTS=1
PORT_BASE=5173
PORT_BASE_END=5199
```

`box up webapp` → Mac `http://localhost:5173` (vite) and `:5174` (API).
`box up webapp-dsh` → the DSH flavor's dev servers appear inside
`DSH_PORT_BASE..` instead (default 3200-3399) while the DSH UI stays at
`http://webapp-dsh.localhost:4080`. A port outside any window — say the agent starts a
demo on :8080 — is one command: `box expose webapp 8080`. Two sandboxes
claiming the same Mac port collide like host docker: loud
"port already allocated" — re-window one or `expose` on another number
(`box expose webapp-dsh 8081:8080`).

## Sandbox won't start: runc / "namespace" / "mount" errors

Almost always **sysbox vs kernel**. Check:

```bash
box vm-shell
uname -r                          # expect 6.8.0-xx-generic (noble GA)
apt-mark showhold                 # expect the linux-* packages held
systemctl status sysbox-mgr sysbox-fs
dmesg | tail -30                  # look for sysbox-fs / shiftfs complaints
```

Causes: an apt upgrade slipped a new kernel past the holds (re-hold +
reboot into 6.8: `sudo apt install "linux-image-$(ls /boot | grep -o '6\.8\.0-[0-9-]*generic' | head -1)" && sudo update-grub && sudo reboot` — if /boot no longer has a 6.8 kernel, install one explicitly, e.g. `sudo apt install linux-image-6.8.0-101-generic`), or the sysbox
runtime isn't registered (`docker info | grep -A5 Runtimes`; re-apply
vm/ai-box.yaml step 4's drop-in + `systemctl restart docker`).

Stopgap while fixing: the fallback profile at the bottom of
sandbox/compose.sandbox.yaml — `runtime: runc`, the outer socket mount,
and `SANDBOX_NO_DOCKERD=1` (without that env the entrypoint still tries
to rm the mounted socket and start its own dockerd — the container dies
instantly). Lose: per-flavor docker isolation + port collision-freedom.

## Inner dockerd fails inside a sandbox

The entrypoint prints `[sandbox-init] ERROR ... Log tail:` — read it.

- `iptables` / `DOCKER-ISOLATION` chain errors → the image's
  `iptables-legacy` switch got lost in a custom build (Dockerfile, stage
  base). Legacy is required under user namespaces.
- Stale `docker.pid` after a hard kill → entrypoint already cleans it;
  if it recurs, the volume may hold older state: `box clean <p>-<flavor>` then
  retry; escalate to `box purge <p>-<flavor>` (drops inner images).
- **Corrupted inner image store** (`failed to read ... metadata.json`):
  two causes. A SIGKILLed dockerd on the persistent volume (exactly what
  the entrypoint's graceful shutdown prevents), or a second daemon on
  the same store. The `shell` recipe refuses to start while that flavor
  is `up` (or a forgotten `shell` session still holds the store) — the
  guard exists to prevent exactly this. If you hit it via raw docker
  anyway: `box purge <p>[-dsh|-ch|-pi|-clean]`. Painful once, then never again.

## Inner Docker network shadows `host.docker.internal` (`ECONNREFUSED <ip>:4000`)

**Symptoms.** Inside a sandbox, requests to the credential gateway
(`host.docker.internal:4000`) or registry mirror (`:5000`) fail with
`connect ECONNREFUSED 172.20.0.1:4000` (or whichever IP VM `docker0` holds).
Agent/subagent model calls fail with `TRANSPORT`, and the problem persists
across VM restarts or `box up` because inner Docker's network database lives
on the persistent `inner-docker-data` volume.

**Cause.** Nested inner Docker allocated (or restored) a bridge network whose
subnet contains `host.docker.internal` (the outer VM's `docker0` address). Once
a local bridge owns that IP in the sandbox netns, `ip route get <ip>` resolves
as `local`, blackholing traffic meant for the VM gateway and mirror.

**Built-in prevention and auto-heal (`sandbox-netguard`).** Images include
`/usr/local/bin/sandbox-netguard`, wired into `images/docker-entrypoint.sh`:

- **Guard 1 (safe address plan):** pins inner `docker0` (`--bip`) and user
  networks (`--default-address-pool`, `size=24`) top-down from `172.30/16`
  downward, skipping every `/16` overlapping `host.docker.internal`, `eth0`,
  `INNER_DNS`, default gateway, and special-use ranges.
- **Guard 2 (AuthZ admission control):** a narrow Docker authorization plugin
  (`--authorization-plugin=sandbox-netguard`) rejects explicit
  `POST /networks/create` IPAM claims (`Subnet`, `IPRange`, `Gateway`,
  `AuxAddress`/`AuxiliaryAddresses`) that overlap exact protected targets,
  without banning `macvlan`/`ipvlan`, custom IPAM drivers, or non-overlapping
  subnets inside the same `/16`.
- **Guard 3a (boot auto-heal):** on startup, before launching the session,
  disconnects running and stopped containers from any persisted conflicting
  inner network, removes it with a loud warning, and verifies
  `ip -4 route get "$HOST_DI_IP"` is not `local`.

**Diagnose & recover manually** (for sandboxes built before `sandbox-netguard`):

```bash
# From macOS: warns if any running sandbox has a local route for host.docker.internal
box status

# From VM shell (without wiping inner-docker-data / cached images):
docker exec <proj>-agent-1 sh -c 'ip -4 route get "$(getent ahostsv4 host.docker.internal | awk "{print \$1; exit}")"'
docker exec <proj>-agent-1 docker network ls
docker exec <proj>-agent-1 docker network rm <conflicting-network>
```

Or rebuild images (`box build`) and cycle the sandbox (`box clean <p> && box up <p>`)
so boot cleanup heals it automatically while preserving inner images and build
caches. `box purge <p>` is only a last resort (it drops inner images and caches).

## DNS: nested containers can't resolve

The entrypoint passes `--dns=<upstream>` to the inner daemon because
Docker refuses to hand a `127.0.0.11` resolv.conf to nested containers.
The upstream is chosen by a live probe at sandbox boot: `SANDBOX_DNS` if
set, else the sandbox gateway IF it answers a DNS query (dig, 1 s
bound), else 1.1.1.1 with a WARN in the entrypoint log. The probe exists
because the gateway is an assumption nothing provisions: the VM's plain
bridges carry no :53 listener, and dogfooded/nested deployments of this
stack (where the outer gateway equally has none) used to leave every
inner container with dead DNS. If a specific project still breaks:
inside the sandbox check `docker run --rm busybox nslookup google.com`;
override with `SANDBOX_DNS=<ip>` in the project's `.ai.env` — entrypoint
knobs are container env, and nothing interpolates `SANDBOX_*` into
`environment:`, so `.sandbox.env` cannot deliver them.
The host-proxy variant of DNS pain — `ping` going silent for seconds
behind a fakeip TUN — is the next section.

## Reverse DNS stalls behind the host's fakeip TUN (ping "silent for seconds")

**Symptom.** With a fake-ip proxy TUN on the Mac (sing-box, 198.18.0.0/15),
`ping <domain>` in the VM or a sandbox prints its header, then sits silent
for ~4–8 s before the first reply line bursts out — with sub-ms RTTs.
`curl` works everywhere; `ping -n`, pinging by IP, and busybox ping are
instant; macOS `ping` never stalls. Misdirection bonus: `ping 203.0.113.1`
"works" too — the TUN fabricates ICMP replies, so behind fake-ip ping
success proves nothing about reachability. Only TCP/UDP tests are real.

**Cause.** Linux iputils-ping blocks printing its first reply line on a
synchronous reverse (PTR) lookup of the reply address — busybox ping and
macOS BSD ping never do that lookup. A fakeip has no useful PTR, so the
behavior is decided by which path the lookup takes:

| where | PTR path | latency |
| --- | --- | --- |
| leaf containers | entrypoint `--dns` → raw UDP → host TUN hijack | sing-box answers in ~2 ms |
| VM + sandbox, before steps 3/7 | lima NAT DNS proxy → macOS resolver | ~4 s → SERVFAIL, regardless of sing-box's answer |
| macOS host | — | BSD ping does no reverse lookup |

On the sing-box side the PTR rule must answer `NXDOMAIN`, not `REFUSED`:
musl (alpine) ignores REFUSED and waits out its retry budget (~4 s), while
NXDOMAIN is a terminal negative answer for glibc and musl alike:

```json
{ "query_type": ["PTR", "HTTPS"], "action": "predefined", "rcode": "NXDOMAIN" }
```

**Stack side (vm/ai-box.yaml, provisioned).** Step 3 pins the outer
daemon's embedded resolver (`"dns": ["1.1.1.1"]`) — the upstream a sandbox's
`127.0.0.11` forwards to. Step 7 pins the VM's own `/etc/resolv.conf` to a
public IP, replacing the systemd-resolved symlink — pinning resolved.conf
globals instead would be silently ignored, because the DHCP link's per-link
DNS wins default-route lookups. Neither touches images or volumes — no
rebuild needed — and both re-apply on every VM boot. To apply live now,
from a VM shell (`box vm-shell`):

```bash
# step 3 live — restarting docker restarts every running sandbox:
sudo jq '. + {dns: ["1.1.1.1"]}' /etc/docker/daemon.json \
  | sudo tee /etc/docker/daemon.json.new
sudo mv /etc/docker/daemon.json.new /etc/docker/daemon.json
sudo systemctl restart docker

# step 7 live — rm first, or tee would write through the symlink into
# /run/systemd/resolve/stub-resolv.conf; systemd-resolved keeps running:
sudo rm -f /etc/resolv.conf
printf 'nameserver 1.1.1.1\n' | sudo tee /etc/resolv.conf
```

**Verify.** In a sandbox, `dig -x "$(dig +short google.com)"` must answer
NXDOMAIN in single-digit ms (before: SERVFAIL after ~4 s), and
`time ping -c 2 google.com` must take ~2 s (before: ~8 s). Plain
`ping google.com` in the VM prints continuously. On the Mac,
`time dscacheutil -q host -a ip_address 198.18.0.25` shows the ~4 s stall
in the macOS resolver itself — the thing the VM no longer rides.

No fakeip TUN on the Mac? PTRs resolve normally end-to-end, nothing
stalls, and both pins are inert (1.1.1.1 is then just plain DNS).

## git: "detected dubious ownership"

Should never happen (`safe.directory '*'` is baked). If a custom image
hits it: `git config --system --add safe.directory '*'`. Root cause:
virtiofs files present as 65534:65534 inside the user namespace.

## Agent can't reach its provider (401/403/404/connection refused)

1. `box verify` → gateway default-deny, `caddy validate`, L7 checks, audit log, and route checks.
2. From inside the sandbox, test the exact base URL your harness uses
   (using the container's `$OPENCODE_API_KEY` / `$DEEPSEEK_API_KEY` phantom tokens):

   ```bash
   # OpenCode Go route (GET /v1/models is harmless)
   curl -s -w '\n%{http_code}\n' \
     -H "Authorization: Bearer $OPENCODE_API_KEY" \
     http://host.docker.internal:4000/opencode-go/inference/go/v1/models

   # DeepSeek route
   curl -s -w '\n%{http_code}\n' \
     -H "Authorization: Bearer $DEEPSEEK_API_KEY" \
     http://host.docker.internal:4000/deepseek/v1/models
   ```

   200 = real key seeded and route works; 401 with `ai-gateway: ...` =
   project phantom token missing/not synced/revoked (`ALLOW_*=0`) → check
   `.sandbox.env` and run `box gateway-reload` (or `box up`); 401 from
   upstream = real key missing or rejected → `box seed-secrets`; 403 =
   path not allowed by L7 fence or route prefix wrong (default deny);
   404/502 = path/base-URL drift or upstream unreachable.
3. Inspect the structured gateway audit log from the Mac:

   ```bash
   limactl shell ai-box -- sudo tail -f /var/log/ai-gateway/access.log \
     | jq '{ts,project:.project,provider:.provider,method:.request.method,uri:.request.uri,status}'
   ```

4. Connection refused = gateway down on the VM:
   `systemctl status ai-gateway` inside `box vm-shell`.
5. Edited a route in `gateway/Caddyfile`? The VM uses its own copy.
   Run `box gateway-reload` (copy + validate + graceful reload); `seed-secrets`
   only updates keys.
6. A CLI that ignores base URLs (rare, usually proprietary builds): use
   the mitmproxy ladder (SECURITY.md), direct BYOK, or pin a version that
   honors a custom endpoint. Do not add per-model logic to Caddy.
7. The provider's OWN auth error quoting the phantom token — DeepSeek's
   `Authentication Fails` error quoting your sandbox's key — means the
   request reached `api.deepseek.com` DIRECTLY, not through the gateway
   (the gateway swaps the phantom token in transit; a routed request can
   never leak it into an upstream error). In the opencode flavor, the
   sandbox's `opencode.json` has lost (or pre-dates) the catalog
   `deepseek` endpoint-override: check
   `/root/.config/opencode/opencode.json` — volumes seeded before the
   override was baked keep the old copy, so hand-edit it or
   `box purge <project>`. Do NOT "fix" it with `/connect` and the real
   key — that is direct BYOK, the real key lands inside the sandbox.

## The echo-logging test (what OpenCode really sends per API family)

**What this test decides.** The `/opencode-go` route swaps the
`Authorization` header and drops the dummy key headers the CLI mirrors
into family requests — observed so far: `x-goog-api-key` on Gemini
models (@ai-sdk/google behavior). If upstream ever reads such a header
first, that family 401s while everything else works — and the fix is a
`header_up -<header>` drop line (not a value swap: a swap is
unconditional in Caddy and would inject the header into requests that
never sent it). The test answers two questions with evidence instead of
guesses:

1. What does OpenCode actually put on the wire per family — Bearer
   only, or a native key header? (Decides whether the commented
   `header_up` lines in `gateway/Caddyfile` stay off or get enabled.)
2. Does every family round-trip through the gateway with a real reply?

Nothing sensitive is logged: only dummy keys ever reach the gateway; the
real key is injected after the log point. Prereqs: `box verify` green
and real keys seeded (`box seed-secrets`) — bringing the stack up from
a bare Mac: `box vm-up && box build && box seed-secrets && box
verify`.

1. **Temporary echo route on the gateway.** Production JSON audit logging
   is already configured in `gateway/Caddyfile` (writing scrubbed logs to
   `/var/log/ai-gateway/access.log`). For this probe, add ONLY a temporary
   `handle /echo/*` block inside the site block of `gateway/Caddyfile`
   (and if you also want raw un-scrubbed headers in journald during the
   probe, temporarily remove the `fields { ... }` filter — restore it
   when done!), then apply with `box gateway-reload`:

   ```caddyfile
   	handle /echo/* {
   		respond "echo: method={http.request.method} uri={http.request.uri} auth=[{http.request.header.Authorization}] x-api-key=[{http.request.header.X-Api-Key}] x-goog-api-key=[{http.request.header.X-Goog-Api-Key}] anthropic-beta=[{http.request.header.Anthropic-Beta}] session=[{http.request.header.X-Opencode-Session}]"
   	}
   ```

   From the Mac, follow the audit log (works from a second terminal):

   ```bash
   limactl shell ai-box -- sudo tail -f /var/log/ai-gateway/access.log | jq
   ```

   Every request through the gateway now logs method, path, project,
   provider, and response status.

2. **Plumbing check** from any sandbox — use a throwaway project so
   the config edits below never touch a real one. NOTE: `:4000` binds only
   `docker0` (not `127.0.0.1`), so test from inside a sandbox or against
   `$(ip -4 addr show dev docker0 | awk '/inet /{sub(/\/.*/,"",$2);print $2}')`
   on the VM:

   ```bash
   box new probe && box shell probe
   ```

   ```bash
   curl -s -H "Authorization: Bearer $OPENCODE_API_KEY" \
        -H 'x-api-key: canary-123' \
        http://host.docker.internal:4000/echo/ping
   ```

   Expected response — both values mirrored back:

   ```
   echo: method=GET uri=/echo/ping auth=[Bearer oc_sk_...] x-api-key=[canary-123] x-goog-api-key=[] anthropic-beta=[] session=[]
   ```

   That confirms sandbox → gateway reachability and that the echo
   reports exactly what Caddy received.

3. **Capture per-family headers.** In the probe sandbox, repoint the
   volume copy of the OpenCode config at the echo route, then set each
   family's default model by turn (config is re-read at TUI start; the
   /models picker can't fetch against the echo — expected):

   ```bash
   sed -i 's|/opencode-go/inference/go/v1|/echo/inference/go/v1|' /root/.config/opencode/opencode.json
   sed -i 's|"model":.*|"model": "opencode-go/<id>"|' /root/.config/opencode/opencode.json
   ```

   | Family | `<id>` | Endpoint path to expect in the log |
   | --- | --- | --- |
   | OpenAI Responses | `gpt-6-luna` | `/inference/go/v1/responses` |
   | OpenAI Chat Completions | `glm-5.3-flash` | `/inference/go/v1/chat/completions` |
   | Anthropic Messages | `claude-haiku-5-5` | `/inference/go/v1/messages` |
   | Gemini (streaming) | `gemini-4-argon` | `/inference/go/v1/models/gemini-4-argon:streamGenerateContent` |

   The CLI appends these to the baked base URL's `/v1` — paths verified
   against live traffic except Anthropic (upstream serves
   `/inference/go/v1/messages`; the Console docs also list direct
   per-family aliases like `/inference/go/openai/v1/...`).

   Launch `opencode`, send "hi", quit. The TUI errors on each send —
   the echo's plain-text reply is not valid model output. **That is the
   design**; the journal lines are the payload. The verdict:

   - `Authorization: Bearer oc_sk_...` on every family (the
     gateway swaps it in transit) — expected.
   - `x-goog-api-key=[oc_sk_...]` on Gemini — observed,
     already handled: the shipped route drops it (`header_up
     -x-goog-api-key`). Expect the drop, not a swap: upstream
     authenticates by Authorization for every family.
   - Any OTHER non-empty family key header (e.g. a future `x-api-key`)
     → add a matching `header_up -<header>` line to the route and
     `box gateway-reload` before step 4.

4. **Real round-trip.** Restore the route and repeat the same four
   models:

   ```bash
   sed -i 's|/echo/inference/go/v1|/opencode-go/inference/go/v1|' /root/.config/opencode/opencode.json
   ```

   Each "hi" should now stream a real reply in the TUI, with the journal
   showing the same paths under `/opencode-go/…` and status **200**. If
   a family fails:

   | Symptom | Meaning | Fix |
   | --- | --- | --- |
   | 401 (`ai-gateway: ...`) | phantom token missing or revoked | `box gateway-reload` or check `ALLOW_OPENCODE_GO` |
   | 401 (upstream) | route works; the real key is missing or rejected | `box seed-secrets` from the Mac |
   | 403 | path disallowed by L7 fence or matched no route | base URL lost its `/opencode-go/inference/go/` prefix |
   | 404 / 502 | path / base-URL drift, or upstream unreachable | compare the logged path against the family table in step 3 |
   | one family 401s while the others 200, and step 3 showed its native key header | upstream reads the family-native header first | add a `header_up -<header>` drop line to the route (a value swap would inject it into every request), then `box gateway-reload` |

5. **Scripted cross-check** (optional; from inside the sandbox — each
   call spends a sliver of the Go allowance):

   ```bash
   B=http://host.docker.internal:4000/opencode-go/inference/go/v1
   K="Authorization: Bearer $OPENCODE_API_KEY"
   # OpenCode Go 400s with MissingSessionID unless x-opencode-session
   # (its prompt-cache routing key, passed through by the gateway) is set:
   S="x-opencode-session: $(cat /proc/sys/kernel/random/uuid)"
   curl -s -o /dev/null -w 'responses  %{http_code}\n' -H "$K" -H "$S" -H 'content-type: application/json' \
        -d '{"model":"gpt-6-luna","input":"hi"}' $B/responses
   curl -s -o /dev/null -w 'chat       %{http_code}\n' -H "$K" -H "$S" -H 'content-type: application/json' \
        -d '{"model":"glm-5.3-flash","messages":[{"role":"user","content":"hi"}],"max_tokens":16}' $B/chat/completions
   curl -s -o /dev/null -w 'anthropic  %{http_code}\n' -H "$K" -H "$S" -H 'content-type: application/json' \
        -d '{"model":"claude-haiku-5-5","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}' $B/messages
   curl -s -o /dev/null -w 'gemini     %{http_code}\n' -H "$K" -H "$S" -H 'content-type: application/json' \
        -d '{"contents":[{"parts":[{"text":"hi"}]}]}' "$B/models/gemini-4-argon:generateContent"
   ```

   Four `200`s = every family works through the gateway with Bearer-only
   rewriting. A `400 MissingSessionID` means the `S` header was dropped.
   Drop `-o /dev/null` to read the actual (error) bodies.

6. **Cleanup.** Remove ONLY the temporary `handle /echo/*` block from
   `gateway/Caddyfile` (keep the production `log { ... }` block!) and run
   `box gateway-reload`. Then `box purge <throwaway-project>` to wipe the
   probe project's volume; its config was already repaired by step 4's sed.

Notes:

- Model ids rotate. If any of the four has moved by the time you run
  this, the Console Go docs list every model with its id, path and
  family (opencode.ai/docs/console/go — the same table these came
  from).
- Gemini was the family that carried a second key header: observed
  live as `x-goog-api-key=<dummy>`; the shipped route drops it
  (`header_up -x-goog-api-key`) because upstream authenticates by
  Authorization for every family. The echo test exists to catch the
  NEXT such header — when it shows one, add a matching drop line.

## DSH web UI: page loads, API calls fail

- `box open <project>-dsh` (or `box logs <project>-dsh`): confirm the printed URL/token and that DSH
  started on the sandbox eth0 address.
- In the DSH Models page, the custom provider must be
  `http://host.docker.internal:4000/deepseek/v1` with protocol
  **OpenAI Chat Completions** and `DEEPSEEK_API_KEY` as the dummy.
- `box verify` should show `/deepseek` reaches the upstream. A 403 means
  the route is wrong; 401 means the real key is missing on the VM.
- If you open the UI via a different hostname/port, DSH's Host/Origin
  fence rejects it. Use `http://<project>-dsh.localhost:4080`, or put the
  extra authority in `DSH_TRUSTED_HOSTS` in
  `~/.config/ai-sandbox-projects/<project>/.sandbox.env`
  (space-separated; `box clean <project>-dsh` + `box up <project>-dsh`
  after changing it).
- If the page is unreachable on the Mac, check that `box up <project>-dsh`
  is used, that `systemctl status ai-webui` is active on the VM, and
  that `127.0.0.1:4080` is listening (`ss -ltn` on the VM).

## "disk full" on the VM

Start from the Mac with `box ls --stats` (shows VM disk + per-flavor
volume sizes) and `box status` (VM disk). To inspect deeper:

```bash
box vm-shell
docker system df                                    # outer: dangling images
docker volume ls                                    # stale project volumes
du -sh /var/lib/docker/volumes/*/  | sort -h | tail # biggest inner-docker caches
du -sh /mnt/projects/*                              # source (should be small —
                                                    #  check for target/ or
                                                    #  node_modules in the tree)
```

Fixes: `box clean <stale-project>-<oc|dsh|ch|pi|clean>` (or `purge` if the
project-flavor is dead), `docker image prune` on the VM. The build-cache
redirect exists so
`target/` and `node_modules` DON'T land in the Mac tree — if they do,
some tool is bypassing the env (check `.cargo/config.toml` overrides or a
project-local npm config).

## VM won't boot / probes fail

```bash
limactl list
limactl start --debug ai-box         # re-run the boot with verbose errors
tail -50 ~/.lima/ai-box/ha.stderr.log  # hostagent log from the last boot
limactl shell ai-box                 # if it's up enough to try
```

Provisioning is idempotent — the standard unstick is `box vm-rebuild`
(~3-5 min). Persistent failures: check free disk on the Mac (VM disk is
sparse but grows), and that no other hypervisor pegged the machine.

Reading a stuck boot (things the probe clock won't tell you):

- The 🕐 clock spins ~13 minutes per probe (200 × 3 s retries) before
  lima moves on — "pending for ten minutes" means *failing*, not slow.
- Probe failures are silent on the console; the hostagent log names the
  failing one: `grep 'executing script' ~/.lima/<vm>/ha.stderr.log | tail`.
- The VM user's docker group is applied — and verified — by `box vm-up`
  after the boot; `box verify` re-checks it (it runs docker as the VM
  user). `docker info` failing inside vm-shell → run `box vm-up`.
- Provisioning re-runs when the hostagent starts: `box vm-stop && box
  vm-up`, or `box vm-rebuild`. A reboot from inside the VM skips it
  (same cloud-init instance-id). Scripts run under `set -x`; the trace
  is in /var/log/cloud-init-output.log.
- `failed to bind host port …: cannot assign requested address` = the
  bind address isn't on any interface. The stack discovers docker0's
  real address (mirror, gateway, probes, verify), so check
  `ip -4 addr show dev docker0`. A failed `docker run` leaves a
  **Created-state corpse**: gate on `.State.Running`, not existence.

## Performance notes

- Slow builds: confirm `CARGO_TARGET_DIR`/`npm_config_cache` are actually
  set in the session (`env | grep -E 'CARGO|npm_config'`). Compiling into
  `/workspace` (virtiofs) is 10-50x slower — the envs exist to prevent it.
- Slow image pulls *inside* sandboxes: mirror health (`curl
  http://host.docker.internal:5000/v2/` inside a sandbox). After a VM rebuild the
  mirror cache is empty; first pulls are full-size.
- `limactl shell` feels slow to connect: normal ssh multiplexing latency,
  not a VM problem.

## Escalation ladder (when something is deeply wedged)

1. `box clean <p>-<oc|dsh|ch|pi|clean>` → retry `shell`
2. `box purge <p>-<oc|dsh|ch|pi|clean>` → retry (drops inner images/caches/agent
   state; the -dsh form also drops dsh-home, the -pi form pi-home)
3. fallback runtime profile (see above) for *that project*
4. `box vm-rebuild`
5. `limactl delete -f ai-box && box vm-up && box build` (same as 4;
   listed for when `box` itself is the wedged part)
