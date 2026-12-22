# Agent CLI configuration

How the four agent flavors reach their providers through the credential
gateway. The gateway is **protocol-blind**: it strips a route prefix,
forwards the rest of the path to one fixed upstream, and replaces the dummy
`Authorization` value with the real key. It does not parse model ids or
translate OpenAI/Anthropic/Gemini payloads.

For gateway-routed providers, all keys inside sandboxes are per-project
phantom tokens. Real keys live on disk only on the Mac
(`~/.ai-secrets/ai-gateway.env`, never mounted into the VM) and are
streamed over SSH into VM RAM (`/run/ai-gateway/secrets.env`) by
`box vm-up` / `box seed-secrets`. Direct BYOK (see below) is the
explicit exception: those real keys live in the sandbox.

## Gateway routes

| Sandbox base URL | Upstream origin + native path | Auth swapped in |
| --- | --- | --- |
| `http://host.docker.internal:4000/opencode-go/inference/go/v1` | `https://opencode.ai/inference/go/v1` | `Authorization: Bearer REAL_OPENCODE_API_KEY` |
| `http://host.docker.internal:4000/deepseek/v1` | `https://api.deepseek.com/v1` | `Authorization: Bearer REAL_DEEPSEEK_API_KEY` |

The path after the route prefix is forwarded unchanged. That is why one
`/opencode-go` route covers every OpenCode Go model and every API family
(OpenAI Chat, OpenAI Responses, Anthropic Messages, Gemini): each harness
owns the protocol choice; Console owns the translation. For the same
reason — one route per **upstream**, not per harness — each route serves
all its consumers: `/opencode-go` carries the OpenCode TUI, the dsh web
profile's catalog `opencode-go` route (whose pi-ai base URLs the image
build repoints onto this route), the chamber flavor's bundled engine
(through the same baked opencode.json override as the TUI), and the pi
flavor (whose bundled pi-ai catalog the image build rewrites onto this
route — see "Flavor: pi"); the single `/deepseek` route serves the dsh
web profile, the OpenCode flavor's catalog `deepseek` override, the
chamber flavor through that same baked config, and the pi flavor's
baked `models.json` provider override.

A nested container started by the sandbox's inner Docker cannot rely on
`host.docker.internal`: the name only resolves if the inner daemon adds it
(compose `extra_hosts: host-gateway`), and there `host-gateway` points at
the inner bridge, not the VM. Use the VM's docker0 address in nested
containers instead — `ip -4 addr show dev docker0` on the VM (it is not
always 172.17.0.1; the daemon allocates the default bridge wherever it
fits).

## Flavor: opencode (`ai-opencode`, bare project name)

Baked default model: **DeepSeek Flash** (DeepSeek official via the
gateway). **OpenCode Go** is wired through the same pattern; pick either
provider in `/models`. The image installs OpenCode **v2**
(`@opencode/cli` on npm) and the baked config uses the **v2 schema** —
`providers`, plural, with `settings.baseURL`. The v1 format (singular
`provider` + `options.*`) is silently ignored by v2, so don't paste old
configs:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "providers": {
    "opencode-go": {
      "settings": {
        "baseURL": "http://host.docker.internal:4000/opencode-go/inference/go/v1"
      }
    },
    "deepseek": {
      "settings": {
        "baseURL": "http://host.docker.internal:4000/deepseek/v1"
      }
    }
  },
  "model": "deepseek/deepseek-flash",
  "update": "disable"
}
```

That is the "endpoint override" pattern from the v2 providers docs: each
catalog provider keeps its package, models and connection; only its base
URL is pointed at the gateway. The credential comes from the provider's
standard environment variable — compose sets `OPENCODE_API_KEY` plus
`DEEPSEEK_API_KEY` to dummies, so the env connections are active with no
key material in the config file. `OPENCODE_API_KEY` is the one canonical
name for both harnesses and both Console plans (pay-as-you-go and Go share
the workspace key); the old `OPENCODE_GO_API_KEY` alias was removed.

`"update": "disable"` turns off the CLI's update checks: the image pins
the CLI, so an in-sandbox update notice would be noise (and phone-home
traffic) — refreshing is `box bump-agents && box build`, never an
in-container upgrade. The chamber flavor bakes this same file, so its
bundled engine gets the same treatment.

Use `/models` in the TUI to pick any Go model — or any catalog DeepSeek
model, which rides the `/deepseek` route (below).

The config lives under `/root/.config/opencode/` on the `home-config`
volume. Docker seeds a fresh project volume with the image copy on first
mount; later edits persist. If you change the baked file, existing
projects keep their old copy — edit it in the project or purge the
volume. That migration note is doubly true across the v1→v2 schema
change: a pre-v2 volume config (singular `provider`) is silently ignored
by v2, so re-seed or hand-edit it.

### DeepSeek official via the gateway

The `deepseek` entry in the baked config above is the same endpoint
override aimed at a second upstream: the catalog `deepseek` provider —
the one `/models` lists as **DeepSeek** — points at the same `/deepseek`
route the dsh flavor uses. Routes are per-upstream, not per-harness, so
this needs **no new Caddy block, no new secret, no gateway reload**: the
route and `REAL_DEEPSEEK_API_KEY` already exist for dsh.

The catalog provider keeps its package, its model list (current ids
`deepseek-flash`, `deepseek-v4-pro`, ...) and its `DEEPSEEK_API_KEY`
connection — compose sets that variable to the dummy in every flavor.
Picking a DeepSeek model in `/models` then works: the TUI sends
`Bearer <project-phantom-token>` to `/deepseek/v1/chat/completions`,
and the gateway swaps in `REAL_DEEPSEEK_API_KEY` in transit.

Without the override, the catalog provider sends the phantom token straight to
`https://api.deepseek.com` — the failure mode is DeepSeek's
`Authentication Fails` error quoting the sandbox's phantom token. The tempting
in-TUI fix, `/connect` with your real DeepSeek key, is the anti-pattern:
it stores the real key inside the sandbox (`/root/.local` auth store),
where a prompt-injected agent can exfiltrate it. The endpoint override
is the fix that keeps the key on the VM. (Direct BYOK remains the right
escape hatch only for providers that cannot use a custom base URL.)

Sandboxes created before this override was baked keep their old
`opencode.json` on the `home-config` volume — hand-edit
`/root/.config/opencode/opencode.json` inside them to add the
`deepseek` block, or `box purge <project>` to re-seed from the image.

### Phantom catalog providers (OpenAI, OpenCode Zen) — disabled by default

The compose environment seeds dummy credentials for ad-hoc tools
(`OPENAI_API_KEY`, `OPENCODE_API_KEY` — see
`sandbox/compose.sandbox.yaml`). The OpenCode engine auto-activates the
catalog providers whose env vars are set, so without a guard the same
engine — for the opencode TUI **and** for the chamber flavor — also
lights up two providers nobody configured:

| Provider id | Shown as | Triggered by | Why it is a phantom |
| --- | --- | --- | --- |
| `openai` | OpenAI | `OPENAI_API_KEY` | a phantom: its real credential would be a gateway route, not the dummy |
| `opencode` | **OpenCode Zen** | `OPENCODE_API_KEY` (the same dummy the `/opencode-go` route uses) | never usable here |

Both are **disabled in the baked config** with the v1 field OpenChamber's
own Providers toggle writes:

```json
"disabled_providers": ["openai", "opencode"]
```

Verified behavior: the engine drops every OpenAI and OpenCode Zen
catalog model from its listing while `deepseek` and `opencode-go` remain, and
OpenChamber's `/api/provider/disabled` reports both — its Providers page
shows them disabled and its model picker does not offer them. The dummy
env vars themselves stay set: ad-hoc OpenAI-SDK tools inside the sandbox
are unaffected (the disable list is engine/provider config, not env).

Sandboxes created before this list was baked keep their old
`opencode.json` on the `home-config` volume. Fix one live sandbox either
in the OpenChamber UI (Settings → Providers → enable toggle OFF for
OpenAI and OpenCode Zen — the toggle writes this exact field to that
project's volume config) or by hand-editing
`/root/.config/opencode/opencode.json`; or `box purge <project>-ch`
to re-seed.

**Re-enabling OpenAI later (when you have a real key).** This is the
supported path; OpenCode Zen is intentionally left disabled for good —
don't enable it (it would need its own Console plan/route and there is
none in this stack).

1. Host: add the real key and the gateway route.

   ```bash
   # ~/.ai-secrets/ai-gateway.env
   REAL_OPENAI_API_KEY=sk-...
   ```

   ```caddyfile
   # gateway/Caddyfile — uncomment the commented /openai block
   handle /openai/* {
       route {
           log_append provider "openai"
           @oai_denied not {
               method GET POST
               path /openai/v1/*
           }
           handle @oai_denied {
               log_append project "denied"
               respond "ai-gateway: path not allowed\n" 403
           }
           vars ai_project ""
           @oai_auth expression `{ai_ds_auth} != ""`
           vars @oai_auth ai_project {ai_ds_auth}
           log_append project {vars.ai_project}
           @oai_unauth expression `{vars.ai_project} == ""`
           respond @oai_unauth "ai-gateway: missing or invalid project token\n" 401
           uri strip_prefix /openai
           reverse_proxy https://api.openai.com {
               header_up Host api.openai.com
               header_up Authorization "Bearer {env.REAL_OPENAI_API_KEY}"
           }
       }
   }
   ```

   Then `box seed-secrets && box gateway-reload` (the route validates
   before it is installed).

2. Sandbox env: the compose phantom tokens already provide `OPENAI_API_KEY`,
   but `OPENAI_BASE_URL` points at the DeepSeek route. Point it at the
   new route in `~/.config/ai-sandbox-projects/<project>/.ai.env` (loaded
   into the container at start):

   ```bash
   OPENAI_BASE_URL=http://host.docker.internal:4000/openai/v1
   ```

3. Provider endpoint + enable: the baked config's `providers.openai`
   block (v2 `settings.baseURL`) is not present today. Add it and remove
   `"openai"` from `disabled_providers` — in the baked image for every
   project (`images/rootfs/root/.config/opencode/opencode.json`, then
   `box build`), or per project by hand-editing the seeded
   `/root/.config/opencode/opencode.json` on that project's volume:

   ```json
   "providers": {
     "openai": { "settings": { "baseURL": "http://host.docker.internal:4000/openai/v1" } }
   },
   "disabled_providers": ["opencode"]
   ```

   The credential comes from the standard `OPENAI_API_KEY` env var
   (dummy in the sandbox — the gateway swaps it in transit), exactly like
   the other two routes. If the provider still does not appear, check
   OpenChamber Settings → Providers and the OpenCode server log; a
   malformed entry is dropped with a warning rather than failing loudly.

### Gateway-isolated third-party provider (template)

Use this when you care about a third-party provider's key and it offers a
custom OpenAI/Anthropic-compatible base URL. This is opt-in; see the direct
BYOK note below for one-off providers.

1. Add the real key on the Mac:

   ```bash
   # ~/.ai-secrets/ai-gateway.env
   REAL_FOO_API_KEY=...
   ```

2. Uncomment and edit the template block in `gateway/Caddyfile`:

   ```caddyfile
   handle /foo/* {
       route {
           log_append provider "foo"
           @foo_denied not {
               method GET POST
               path /foo/v1/*
           }
           handle @foo_denied {
               log_append project "denied"
               respond "ai-gateway: path not allowed\n" 403
           }
           vars ai_project ""
           @foo_auth expression `{ai_ds_auth} != ""`
           vars @foo_auth ai_project {ai_ds_auth}
           log_append project {vars.ai_project}
           @foo_unauth expression `{vars.ai_project} == ""`
           respond @foo_unauth "ai-gateway: missing or invalid project token\n" 401
           uri strip_prefix /foo
           reverse_proxy https://api.foo.com {
               header_up Host api.foo.com
               header_up Authorization "Bearer {env.REAL_FOO_API_KEY}"
               # header_up x-api-key "{env.REAL_FOO_API_KEY}"  # only if needed
           }
       }
   }
   ```

   The route name (`foo`) is arbitrary; the upstream is the provider's
   origin. Put the provider's native base path after the route in the
   harness config — the gateway forwards it unchanged.

3. In OpenCode (v2), add a custom provider — `providers`, plural, with
   `package` + `settings`. A copy-paste file lives at
   `docs/examples/opencode-gateway-provider.jsonc`:

   ```jsonc
   {
     "providers": {
       "foo": {
         "name": "Foo (via gateway)",
         "env": ["FOO_API_KEY"],
         "package": "@opencode/ai/providers/openai-compatible",
         "settings": {
           "baseURL": "http://host.docker.internal:4000/foo/v1"
         },
         "models": {
           "foo-model": { "name": "Foo Model" }
         }
       }
     }
   }
   ```

   The base URL replaces the provider origin (`https://api.foo.com`) with
   the gateway route (`http://host.docker.internal:4000/foo`) and keeps the
   native path (`/v1`). The dummy key goes in the `FOO_API_KEY` env var in
   `~/.config/ai-sandbox-projects/<project>/.ai.env` (template:
   `sandbox/ai.env.example`, including a fully worked Kimi example) — v2
   reads credentials from `env`, never from the config file. No per-model
   or per-protocol rules are added to Caddy.

4. Seed the new key and apply the route:

   ```bash
   box seed-secrets
   box gateway-reload      # copies Caddyfile to the VM, validates, gracefully reloads
   ```

### Direct BYOK (the escape hatch)

For a one-off provider, an OAuth-only provider, or a provider that hardcodes
its endpoint, skip the gateway and use OpenCode's native `/connect` or
provider config with the real key. The key then lives in the sandbox's
`/root/.local` auth store (or the project config). That is the explicit
trade-off: maximum harness compatibility, no key isolation. Use it only for
keys you are willing to expose to a prompt-injected agent.

## Flavor: deepseek (`ai-deepseek`, `-dsh` suffix)

This is the DeepSeek Harness (`dsh`) **web UI**, running inside a sysbox
sandbox. The VM stays agent-less; the browser on macOS reaches the sandbox
through a published port.

### Start it

```bash
box new dsh-proj
box up dsh-proj-dsh
# prints http://dsh-proj-dsh.localhost:4080
box open dsh-proj-dsh   # opens browser & copies /?token=… URL to clipboard
```

Or check `box logs dsh-proj-dsh` for the first-auth `/?token=…` link.

The container command is `/usr/local/bin/dsh-web`, which binds the DSH web
server to the sandbox's eth0 address on port 3080, trusts
`<project>-dsh.localhost:4080`, and advertises
`http://<project>-dsh.localhost:4080/`. The VM-side Caddy Web UI proxy
(`ai-webui.service` on `127.0.0.1:4080`) routes that hostname to the
container over its compose network with no raw UI port published.

Multiple concurrent DSH projects share port `4080` cleanly via distinct
hostnames (`http://<project>-dsh.localhost:4080`). The dev-server window
(`DSH_PORT_BASE`) is opt-in with `SANDBOX_PORTS=1` and needs its own
range per concurrent DSH project. Other flavors ignore both.

Useful commands:

```bash
box ls                        # every project's flavors + web UI URLs
box open dsh-proj-dsh         # open browser & copy first-auth token URL
box logs dsh-proj-dsh         # startup log (URL/token; add -f to follow)
box attach dsh-proj-dsh       # shell inside the running sandbox
box clean dsh-proj-dsh        # stop/remove container; dsh-home volume kept
box purge dsh-proj-dsh        # also wipe dsh-home + inner images/caches
```

### Provider wiring

The baked web profile is
`/root/.dsh/profiles/web/cordis.patch.yml` (on the `dsh-home` volume after
first mount). “Cordis” is the plugin framework DSH is built on; a profile
is a stack of Cordis patch layers, and `cordis.patch.yml` is the fixed
user-layer filename chosen by DSH, not by this repo. It defines two
providers — a hand-declared OpenAI-compatible route and the installed
catalog's OpenCode Go route:

```yaml
- id: llm-pi-ai
  config:
    providers:
      deepseek-gateway:
        displayName: DeepSeek (sandbox gateway)
        api: openai-completions
        baseURL: http://host.docker.internal:4000/deepseek/v1
        apiKeyEnv: DEEPSEEK_API_KEY
        compat:
          supportsDeveloperRole: false
          maxTokensField: max_tokens
          thinkingFormat: deepseek
        models:
          - id: deepseek-flash
            name: DeepSeek Flash
          - id: deepseek-v4-pro
            name: DeepSeek V4 Pro
      opencode-go:
        displayName: OpenCode Go (sandbox gateway)
        apiKeyEnv: OPENCODE_API_KEY
- id: agent-default-model
  config:
    provider: deepseek-gateway
    model: deepseek-flash
```

`DEEPSEEK_API_KEY` and `OPENCODE_API_KEY` are dummies set by compose;
the gateway swaps them for `REAL_DEEPSEEK_API_KEY` / `REAL_OPENCODE_API_KEY`
in transit. The DeepSeek route is a hand-declared custom provider, so its
model list is written here: the current official API ids are
`deepseek-flash` and `deepseek-v4-pro` — the legacy
`deepseek-chat`/`deepseek-reasoner` names were retired upstream on
2026-07-24. **Fetch available models** interrogates its live
`/deepseek/v1/models` listing, and the `compat` switches are DeepSeek API
compatibility settings, not gateway logic.

`opencode-go` is different on purpose: it is the **installed catalog's**
provider, listed by id only. Its model list, per-model wire protocols,
capacities and reasoning levels all come from the pi-ai package shipped in
the image, and the Dockerfile rewrites that catalog's absolute
`https://opencode.ai/...` base URLs onto the `/opencode-go` gateway route
at build time — DSH has no per-model `baseURL` override, and a route-level
one would force a single protocol on every model. That is what keeps all
four native API families working while the sandbox still holds no real
key. Never paste a real key for this route in Settings: it would be stored
on the dsh-home volume instead of the VM gateway.

Consequently **Fetch available models is not live for `opencode-go`**: DSH
answers a catalog provider from the installed catalog with no network call
(its own provider guide documents this). The list refreshes on **image
rebuild**, because the Dockerfile installs dsh without a lockfile and
`@earendil-works/pi-ai` resolves through a caret range. Do not adopt a
fetched list into `cordis.patch.yml` — an explicit `models:` list freezes
the catalog, and later pi-ai id churn makes it fail resolution. A project
whose dsh-home volume was seeded before this route existed keeps the old
profile patch: purge it (`box purge <project>-dsh`) or hand-edit the patch
to pick the route up — and a profile from before the key-name cleanup names
`OPENCODE_GO_API_KEY`, so change that to `OPENCODE_API_KEY` too.

A fresh DSH Web UI starts with `/workspace` listed and active under the title
`workspace`. DSH has no config field for an exact default path or title: its
first-use `workspace-controller` derives
`<documentsDirectory>/deepseek-harness/default-workspace` (which also displays
as “Default workspace”). Instead, `dsh-web` runs `dsh-seed-workspace` on a
fresh `dsh-home` volume to create `/root/.dsh/storages/workspace.json` with
`/workspace` registered and titled `workspace` as the default Workspace,
using a freshly generated UUID and current boot timestamps. On first browser
start DSH reuses that record, so no folder-picker step is needed.

A project whose `dsh-home` volume was seeded before this change keeps its old
workspace storage: purge it (`box purge <project>-dsh`) to re-seed.

### Telemetry

DSH has two distinct upload paths; both are off in this stack, by two
different mechanisms:

- **OpenTelemetry session telemetry** — the base profile mounts the
  session-telemetry OTLP exporter (default `FEEDBACK_ONLY`: nothing is
  sent without an explicit `/feedback` command). The compose
  environment sets `DSH_TELEMETRY_MODE=DISABLED`, its documented off
  switch, so even feedback uploads nothing. Product analytics is a
  Desktop-only composition and is never mounted by the web profile.
- **Session-log upload on official API requests** — upstream defaults
  `dsh-session-log-deepseek` to `enabled`, embedding up to 8 MiB of
  canonical session events in a `dsh_session_log` request field on
  every request through the official DeepSeek adapter. That is the
  Settings → General → **"Upload Session Log when using the official
  model API"** switch, and it is NOT the same flag as the OTLP exporter.
  It has no environment switch, so the baked web profile pins it
  (`session-log-deepseek: enabled: false` in
  `images/rootfs/root/.dsh/profiles/web/cordis.patch.yml`). A home
  patch outranks the shipped default and the settings switch — a
  conflicting UI write is rejected, and opting back in means editing
  that file on the project's dsh-home volume (then restart the flavor).
  In practice the field only fires through the official
  `deepseek-official` route, which the baked profile hides unless you
  BYOK `DEEPSEEK_DIRECT_API_KEY` — the pin closes that path too,
  because the credential gateway forwards request bodies verbatim.

DSH is meant to run in the sandbox. Running it on macOS directly would
bypass the sysbox boundary; the gateway would still protect the DeepSeek
key, but the agent would have macOS filesystem access. Use the flavor.

## Flavor: chamber (`ai-chamber`, `-ch` suffix)

This is the **OpenChamber web workspace** (openchamber.dev — an
independent MIT project, not an opencode fork) running inside a sysbox
sandbox, with the **OpenCode engine bundled by `@openchamber/web`**. One
pin governs the whole stack: `OPENCHAMBER_VERSION` in
`images/docker-bake.hcl` covers both the workspace and its bundled
OpenCode server (the `OPENCODE_VERSION` pin belongs to the TUI flavor
alone). The VM stays agent-less; the browser on macOS reaches the
sandbox through the VM-side Caddy Web UI proxy (`ai-webui.service`).

### Start it

```bash
box new chamber-proj
box up chamber-proj-ch
# prints http://chamber-proj-ch.localhost:4080 and the password hint
box open chamber-proj-ch   # copies UI password to clipboard & opens browser
```

The launcher (`/usr/local/bin/chamber-web`) prints the UI password on every
boot (`box open` copies it automatically; `box logs chamber-proj-ch` prints it).
`~/.config/ai-sandbox-projects/<project>/.sandbox.env` for a stable
password across container recreates. Multiple concurrent `-ch` projects
share port `4080` cleanly via distinct hostnames
(`http://<project>-ch.localhost:4080`); the dev-server window
(`CHAMBER_PORT_BASE`) is opt-in with `SANDBOX_PORTS=1` and needs its own
range. Other flavors ignore both.

The browser can install the workspace as a **PWA** (address-bar
"Install" — localhost is a secure context). OpenChamber's mobile apps
pair through its **outbound, end-to-end-encrypted relay**: Settings →
Remote Instances → Connect to this server → Add a device → "Anywhere"
scope. The sandbox holds only an outbound connection; the relay cannot
read session content, and per-device tokens are revocable in the same
settings. Direct LAN pairing doesn't exist behind the Lima VM's NAT —
"Anywhere" (relay) is the intended scope. A self-hosted relay is
possible via `OPENCHAMBER_RELAY_URL` in
`~/.config/ai-sandbox-projects/<project>/.ai.env` if you want zero
vendor-relay metadata; the default relay sees only encrypted frames and
connection times.

### Provider wiring

Identical file, identical trick as the opencode flavor: the image bakes
the same `opencode.json` (endpoint overrides onto the two gateway
routes), `/root/.config/opencode/opencode.json`, and the seeded
home-config volume carries it into fresh projects. OpenChamber models
config exactly like OpenCode — its bundled server reads the user config
(`~/.config/opencode/opencode.json`) layered under its own per-instance
plugin config, plus project-level `opencode.json(c)` if a repo ships
one. In the UI the two routes appear as the usual providers:

- **DeepSeek (gateway)** — the baked `deepseek` override, default model
  `deepseek/deepseek-flash`, dummy `DEEPSEEK_API_KEY` swapped for
  `REAL_DEEPSEEK_API_KEY` in transit.
- **OpenCode Go (gateway)** — the baked `opencode-go` override, models
  from OpenCode's catalog, dummy `OPENCODE_API_KEY` swapped in transit.

Ad-hoc OpenAI-compatible providers work through Settings → Providers →
"Other / Custom" — point the base URL at a gateway route (see the
template in `gateway/Caddyfile`) and reference the dummy env var; never
paste a real key into the sandbox.

A rebuild refreshes the catalog and engine together: bump
`OPENCHAMBER_VERSION` (`box bump-agents`) and `box build`. Do not
adopt model lists into hand-written config — the same freeze-again
rule as the other catalog routes.

### Notes

- The bundled engine's version is whatever `@openchamber/web` ships
  (currently the 2.4.x line) — do not expect it to match `OPENCODE_VERSION`.
- State layout: workspace config under `~/.config/openchamber`, engine
  config under `~/.config/opencode`, sessions under
  `~/.local/share/opencode` — all on the standard home-config/home-local
  volumes, no flavor-specific volume. Re-seed the baked config by
  removing the flavor's `home-config` volume (`box purge` wipes it).
- Default project: a fresh `home-config` volume is seeded with
  `~/.config/openchamber/settings.json` registering and activating
  `/workspace`, so the project is available without adding it by hand.
  OpenChamber has no CLI/env default-path flag; it persists projects in that
  file (`projects`, `activeProjectId`, `lastDirectory`). Its new-session draft
  target is browser-local and defaults to the projectless “Chat” mode, so
  select the `workspace` project once in the UI. An existing `home-config`
  volume from before this change keeps its old settings — purge it
  (`box purge <project>-ch`) to re-seed, or add `/workspace` once in the UI.
- Telemetry: like every flavor, `DO_NOT_TRACK=1` is baked into the
  compose environment — OpenChamber's documented opt-out for its
  anonymous usage reports and update checks.
- Providers page: the workspace reads the same baked `opencode.json`, so
  the phantom **OpenAI** and **OpenCode Zen** providers the dummy env
  keys would otherwise activate are already disabled there (see
  "Phantom catalog providers" above — that section also documents the
  supported way to re-enable OpenAI once a real key exists).
- Running OpenChamber on macOS directly would bypass the sysbox
  boundary. Use the flavor.

## Flavor: pi (`ai-pi`, `-pi` suffix)

This is the **Pi coding agent** (earendil-works/pi) **TUI** running
inside a sysbox sandbox — same shape as the opencode flavor: no web UI,
no published port, no password. The image keeps the base `bash` session
process; run `pi` inside it (via `box shell <p>-pi`, or `box up
<p>-pi` + `box attach <p>-pi` + tmux for long sessions). The VM stays
agent-less. Pi's agent home is `/root/.pi/agent` on the per-flavor
`pi-home` volume (compose.pi.yaml), seeded on first mount from the
image's baked config — the same first-mount seeding contract as the
opencode/dsh configs above. Sessions, the auth store and Pi's
models-store cache ride that volume; `box purge <p>-pi` wipes and
re-seeds it.

### DeepSeek official via the gateway (config override)

Pi's built-in `deepseek` provider has one uniform base URL, so the
baked `/root/.pi/agent/models.json` routes it with a provider-level
override — Pi's composer replaces every model's baseUrl with the
provider one, catalog compat (DeepSeek's `thinkingFormat`,
`maxTokensField`, …) merges through, and compat auto-detection keys on
the provider id, so the gateway hostname doesn't disturb it:

```json
{
  "providers": {
    "deepseek": { "baseUrl": "http://host.docker.internal:4000/deepseek/v1" }
  }
}
```

The credential is the compose dummy `DEEPSEEK_API_KEY`; the gateway
swaps in `REAL_DEEPSEEK_API_KEY`. Do **not** also add an `opencode-go`
entry here — see below.

### OpenCode Go via the gateway (build-time catalog rewrite)

Pi's `opencode-go` catalog carries **per-family** absolute base URLs —
`https://opencode.ai/inference/go/anthropic` (Anthropic Messages),
`…/go/openai/v1` (Chat Completions + Responses), `…/go/google/v1beta`
(Gemini), `…/go/systemone/v1` (classifiers) — and each API
implementation appends its own suffix (`/v1/messages`,
`/chat/completions`, `/responses`, `/models/<id>:streamGenerateContent`).
A single provider-level `baseUrl` in `models.json` would flatten all
families onto one prefix (an Anthropic model would then request
`…/go/v1/v1/messages` — a path that doesn't exist upstream), and
`modelOverrides` cannot set `baseUrl` for built-in models. So, exactly
like the dsh flavor, the image build repoints the catalog at the
gateway — but Pi-the-CLI **bundles** its catalog into
`dist/bundle/chunks/*.js`, so the Dockerfile rewrite patches the
grep-discovered bundle files *and* pi-ai's
`dist/providers/data/opencode-go.json`, replacing only the prefix
`https://opencode.ai/inference/go/` →
`http://host.docker.internal:4000/opencode-go/inference/go/` and
preserving each family's suffix. Build asserts (≥1 bundle file patched,
zero upstream-prefix hits left, CLI smoke) make an upstream layout
change fail the build loudly. The dummy is `OPENCODE_API_KEY`; family
mirror headers (`x-api-key`, `x-goog-api-key`) are dropped and the
`Authorization` injected by the existing `/opencode-go` route — no
gateway change. As with DSH, the model list comes from the installed
catalog and refreshes on image rebuild; never copy it into
`models.json` (a frozen list would need hand-maintenance and loses
catalog fields Pi's `models.json` loader doesn't carry).

### `PI_OFFLINE=1` is pinned — do not unset it

`compose.pi.yaml` sets `PI_OFFLINE=1` in the compose `environment:`
(which beats `~/.config/ai-sandbox-projects/<project>/.ai.env`, deliberately). Beyond telemetry
posture (version check, self-update, package-manager network all off;
the baked settings also set `enableAnalytics: false`), it is
**routing-load-bearing**: online, Pi periodically overlays a newer
catalog fetched from pi.dev over the bundled one — absolute
`opencode.ai` URLs included — which would silently undo the rewrite
above, and the overlay is cached in the agent dir's
`models-store.json`, where it is restored on later runs even after
offline mode is re-enabled. A volume poisoned that way is healed only
by `box purge <p>-pi` (wipes `pi-home`); hand-deleting
`models-store.json` inside the sandbox also works.

### Phantoms, defaults, and the picker

Compose's dummy env vars auto-activate Pi's `openai` and `opencode`
(Zen) catalog providers next to the two gateway routes. Pi has no
provider-disable switch; the baked `/root/.pi/agent/settings.json`
scopes the picker, cycling and startup selection instead:

```json
{
  "defaultProvider": "deepseek",
  "defaultModel": "deepseek-flash",
  "enabledModels": ["deepseek/deepseek-flash", "deepseek/*", "opencode-go/*"],
  "defaultProjectTrust": "ask",
  "enableAnalytics": false
}
```

The exact-default pattern leads the list because Pi picks
`scopedModels[0]` at startup *ahead of* `defaultModel` (and
`deepseek/*` alone would scope `deepseek-v4-pro` first) — verified:
fresh boots land on `deepseek/deepseek-flash` with only the 2 DeepSeek +
31 OpenCode Go chat models in scope. Caveats: `pi --list-models`
ignores the scope and lists every authenticated provider (including the
phantoms), and an explicit `--model openai/…` still resolves — it then
fails loudly upstream with the dummy (401), never leaking anything.
Project trust stays at Pi's default `ask`: a project shipping `.pi/`
resources prompts once per volume before they load.

## Flavor: whiteboard (`ai-whiteboard`, `-clean` suffix)

No agent baked in — a clean slate. It has the full toolchains, the inner
Docker daemon, and the dummy gateway env vars:

```bash
box new tools-proj
box up tools-proj-clean
```

For an ad-hoc OpenAI-compatible tool:

```bash
export OPENAI_BASE_URL=http://host.docker.internal:4000/deepseek/v1
export OPENAI_API_KEY="$DEEPSEEK_API_KEY"
```

For OpenCode Go from an ad-hoc install, point the provider at
`http://host.docker.internal:4000/opencode-go/inference/go/v1` and use the
dummy `OPENCODE_API_KEY`.

## Troubleshooting wiring

- **403 from the gateway** — the path is blocked by the L7 inference
  allowlist (e.g. account/billing paths) or the route prefix is wrong.
  The gateway default-denies anything outside the allowed inference
  paths.
- **401 from the gateway (`ai-gateway: ...`)** — the project's phantom
  token is missing/unsynced or disabled (`ALLOW_OPENCODE_GO=0` /
  `ALLOW_DEEPSEEK=0`). Check
  `~/.config/ai-sandbox-projects/<project>/.sandbox.env` and run
  `box gateway-reload` (or `box up`).
- **401 from the upstream** — the route and phantom token passed, but the
  real key is missing or rejected. Check `box seed-secrets` and
  `~/.ai-secrets/ai-gateway.env`.
- **The upstream's own auth error quoting the sandbox's phantom token** —
  the request bypassed the gateway and hit the provider origin directly;
  a routed request can never leak the phantom token upstream. In the
  opencode flavor the sandbox's `opencode.json` has lost (or pre-dates)
  the catalog `deepseek` endpoint-override — hand-edit it in the sandbox
  or purge the project. Do not "fix" it with `/connect` and the real key
  (direct BYOK: the real key lands inside the sandbox).
- **404/502** — path/base-URL drift or upstream unreachable. Check the
  sandbox base URL against the route table: the native path after the route
  prefix must be exactly what the harness normally sends.
- **DSH page loads but API calls fail** — check `box logs <p>-dsh`;
  confirm the provider base URL is `/deepseek/v1` and `DEEPSEEK_API_KEY`
  is the phantom token.
- **DSH rejects the Host header** — the launcher trusts
  `<project>-dsh.localhost:4080`; if you open a different hostname/port, add a
  `DSH_TRUSTED_HOSTS` env or adjust `compose.dsh.yaml`.
- **Pi OpenCode Go model 404s / phantom token reaches the real upstream** — the
  catalog rewrite was undone or never applied. The usual cause is a
  pi.dev catalog overlay cached on the `pi-home` volume from a run
  without `PI_OFFLINE=1` (see "Flavor: pi" above): `just purge <p>-pi`
  re-seeds the volume; inside a live sandbox, deleting
  `/root/.pi/agent/models-store.json` also clears the cached overlay.
  An image whose build skipped the rewrite fails `just verify`
  ("bundle+catalog rewritten") before it can ship.
- **Pi DeepSeek model quotes the phantom token upstream** — the baked `models.json`
  override is missing from that project's volume (pre-pi-flavor volume
  or hand-edited away): re-seed with `just purge <p>-pi`, or restore the
  `deepseek` provider `baseUrl` shown in "Flavor: pi" above. Never
  "fix" it with `/login` and the real key (direct BYOK into the
  sandbox).
