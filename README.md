# orca-sandbox

Disposable, unprivileged **Ubuntu ARM64** Docker desktop sandbox for safely testing **Orca** (`stablyai/orca`)—including its embedded browser, Design Mode, and `orca computer`—alongside **`opencode`** (connected to your Mac Studio host's Metal-accelerated **Ollama**), **`agy`**, and a read-only-seeded copy of **`jl-agent-kit`**.

## Security Model

- **Zero host home mounts:** Never mounts `~`, `~/.ssh`, `~/.config`, or `~/.gemini`.
- **Read-only tooling seed:** `jl-agent-kit` is mounted `:ro` at `/seed/jl-agent-kit` and copied into the container's isolated home at startup; the host repo cannot be modified from inside the container.
- **Unprivileged container:** Runs as non-root `sandbox` user (no `sudo`), `cap_drop: [ALL]`, `no-new-privileges:true`.
- **Zero macOS permissions:** No macOS Accessibility or Screen Recording permissions are granted on your Mac Studio host.
- **Localhost-only by default:** Both the headless Orca runtime (`6769`) and noVNC (`6080`) bind to `127.0.0.1` by default. To access from your MacBook Air or phone over Tailscale, set `BIND_HOST=<mac-studio-tailscale-ip>` (and a strong `VNC_PASSWORD` if you use noVNC) in `.env`.
- **Host-enforced network boundary for `orca serve`:** Inside the container, `orca-ide serve` runs with `--allow-public` to avoid Docker Desktop for Mac NAT source-IP false positives; host reachability is still restricted strictly to `BIND_HOST` by Docker's port mapping, and all clients must pair cryptographically (`orca://pair?...`).

## Quick Start

1. Create your local `.env` from `.env.example`:
   ```bash
   cp .env.example .env
   ```
2. *(Recommended for OpenCode + Ollama)* Make sure Ollama on your Mac Studio is running with at least a 64k context window:
   ```bash
   OLLAMA_CONTEXT_LENGTH=64000 ollama serve
   ```
3. Build and start the sandbox:
   ```bash
   docker compose up -d --build
   ```
4. Connect with **native macOS `Orca.app`** (recommended — seamless UI, no VNC):
   - Grab the startup pairing link from the container:
     ```bash
     docker exec orca-sandbox cat /tmp/orca-serve.out.log
     ```
   - Open **Orca.app** on your Mac Studio or MacBook Air → **Settings → Remote Orca Servers → Add Server** (or **File → Connect to Remote**) and paste the `orca://pair?code=...` URL.
   - *(Or via CLI on macOS: `/Applications/Orca.app/Contents/Resources/bin/orca environment add --name orca-sandbox --pairing-code "<pairing-url>"`)*
   - *(Alternative: open the `Web client URL` printed in the same log directly in Chrome/Safari — no VNC required.)*
   - *(Note: `ORCA_SERVE_PORT` defaults to `6769` so it won't collide with a native `Orca.app` listening on `6768` on your Mac host.)*
5. *(Optional)* Virtual Linux desktop fallback via noVNC:
   ```text
   http://127.0.0.1:6080/vnc.html
   ```
   *(If you set `BIND_HOST` to your Mac Studio Tailscale IP in `.env`, open `http://<tailscale-ip>:6080/vnc.html` from your MacBook Air or phone. Because only one Orca process can hold the profile lock at a time, GUI autostart is disabled while `ORCA_SERVE=1`; set `ORCA_SERVE=0` and `AUTOSTART_ORCA=1` in `.env` if you want to run the Electron GUI inside noVNC instead.)*

## Inside the Sandbox

- **Orca (Headless Server Mode — Default):** Runs `orca-ide serve` under Supervisor on `ORCA_SERVE_PORT` (`6769`) advertising `ORCA_PAIRING_ADDRESS` (defaults to `BIND_HOST`), so you control sandboxed agents, bots, and automations from your native macOS/mobile Orca client while keeping execution isolated inside Docker.
- **Orca (GUI Fallback):** If you switch to `ORCA_SERVE=0` and `AUTOSTART_ORCA=1`, Orca auto-launches inside the Xfce/noVNC desktop (or double-click `Orca (Sandboxed)` on the Desktop / run `orca-sandbox-launch`).
- **OpenCode + Ollama:** Pre-configured in `~/.config/opencode/opencode.json` using all models auto-discovered from `http://host.docker.internal:11434/api/tags`. Launch with `opencode` in any terminal or Orca pane.
- **Antigravity CLI (`agy`):** Pre-installed at `~/.local/bin/agy`. Note that `agy` uses Google's hosted models rather than Ollama; authenticate only if you want cloud models inside the sandbox via `agy login --no-browser`.
- **`jl-agent-kit`:** Copied into `~/github/jl-agent-kit` and synced automatically via `uv run scripts/sync.py` (wires `AGENTS.md`, skills, dual plugins, and `pr-gate`).
- **Taskwarrior `3.6.0`:** Compiled from source in the image so it matches macOS Taskwarrior 3.x (TaskChampion SQLite) instead of Ubuntu 24.04's incompatible 2.6.2 package.

### Orca browser sidecar trampoline (ORCASBX-22)

The container hardening (`no-new-privileges:true` + `cap_drop: ALL`) disables Chromium's setuid sandbox helper (`/opt/Orca/chrome-sandbox`). When orcad spawns Orca's embedded-browser sidecar (`/opt/Orca/orca-ide --serve ...`) without `--no-sandbox`, Electron FATALs in the zygote before writing `orca-runtime.json`, and orcad marks the browser permanently unavailable for the life of that process — every browser command then returns `browser_unavailable` (upstream stablyai/orca#76276 and #77270 offer no env/flag to inject the flag).

Instead of patching orcad's bundle JS (brittle across `ORCA_VERSION` bumps), the Dockerfile moves the real Electron binary to `/opt/Orca/orca-ide.real` and installs a small statically compiled trampoline (`scripts/orca-ide-trampoline.c`) at `/opt/Orca/orca-ide`:

- **Injects `--no-sandbox`** when orcad spawns the sidecar, so the browser provider starts under container hardening.
- **Never duplicates** `--no-sandbox` when argv already contains it (the `orca-sandbox-launch` GUI wrapper already passes it).
- **Pure passthrough when `ELECTRON_RUN_AS_NODE` is set** — the `/opt/Orca/resources/bin/orca-ide` CLI resolver execs the binary in Node mode with this variable set, and Node would choke on `--no-sandbox`.
- **Stays a compiled ELF binary** (not a `#!` script) because orcad's sidecar resolver skips script candidates; the rename keeps the dirname of `/proc/self/exe` at `/opt/Orca`, so Electron still resolves `resources/` unchanged.

The design is version-agnostic: the Dockerfile reapplies the rename + trampoline on every build, so it survives `ORCA_VERSION` bumps. Hermetic test for the injection logic:

```bash
./tests/test_orca_sidecar_wrapper.sh
```

## Personal Assistant Profile (`orca-personal`, default user `jl-personal`)

Keep your throwaway playground (`orca-sandbox`, user `sandbox`, port `6769`) completely free of personal data, and opt in to `docker-compose.personal.yml` when running your trusted personal assistant (Compose service `orca-personal`, default Linux user/container/hostname `jl-personal` with home `/home/jl-personal`, port `6770`) with `~/jl-wiki` and local Taskwarrior sync.

Set `PERSONAL_USER` in `.env` (must match `^[a-z][a-z0-9_-]{0,31}$`) to customize the Linux username, `/home/<PERSONAL_USER>`, `container_name`, and `hostname`. The Compose service DNS name remains `orca-personal` so `egress-proxy` routes transparently for any user.

### Security Boundaries for `orca-personal`
- **Scoped mount only:** Mounts *only* `~/jl-wiki` (`:rw`), read-only `jl-agent-kit` seed, and the optional per-user read-only profile overlay (`profiles/${PERSONAL_USER:-jl-personal}` -> `/seed/personal-profile:ro`)—still zero host `~`, `~/.ssh`, `~/.gemini`, `~/.config`, or `~/.task` mounts.
- **Internal-only network (`personal_internal`):** Both `orca-personal` and `taskchampion-sync` attach exclusively to a Docker `internal: true` network with zero default route to the internet and zero external DNS resolution. Throwaway `orca-sandbox` containers on the default network cannot reach `orca-personal` or `taskchampion-sync`.
- **Host-enforced domain allowlist (`egress-proxy`):** An unprivileged Squid + TCP forwarding sidecar (`orca-egress-proxy`) bridges `personal_internal` and `personal_external`:
  - Enforces a 2-tier host-mounted (`:ro`) allowlist: version-controlled `config/base-domains.txt` (`api.telegram.org`, verified `agy`/Google OAuth, and Gmail/Calendar API hostnames) plus gitignored `config/allowed-domains.txt` (persistent) and `config/temp-domains.txt` (temporary, auto-expiring after 7 days via gitignored `config/temp-domains-expiry.txt` or earlier via `clear-temp`/`remove`; survives restarts).
  - Blocks raw IP literals, private/loopback/link-local destinations (SSRF / DNS-rebinding defense), non-443 `CONNECT`, and any non-allowlisted domain with HTTP `403`.
  - Forwards host-bound ports (`6770` Orca, `6081` noVNC, `8080` TaskChampion) into `personal_internal` and reverse-proxies Mac Studio host Ollama (`host.docker.internal:11434`) to `egress-proxy:11434` (`http://egress-proxy:11434/v1`), exposing **only** inference and read-only endpoints (`/api/{tags,show,chat,generate,embed,embeddings,ps,version}`, `/v1/{models,chat/completions,completions,embeddings}`). Model management (`/api/pull`, `/api/push`, `/api/create`, `/api/copy`, `/api/delete`, `/api/blobs`) returns `403` so the agent cannot use host Ollama's internet access to exfiltrate data via a custom registry.
  - Reverse-proxies the Mac Studio **itsaplan** REST API (`host.docker.internal:3000`) to `egress-proxy:3000`, exposing **only** the routes the `request-domain` CLI needs to file egress-domain approval tickets: `GET /projects/<KEY>` (project scaffold), `GET /projects/<KEY>/issues[/search|/<N>]` (list/search/read), `POST /projects/<KEY>/issues` (create), and `POST /issues/<N>/comments` (comment). The full `/mcp` tool surface, `/docs`, and every other REST route (issue update/delete, project/member/role/agent/webhook management, ...) return `403`, so a bot can never gain broad `itsaplan` access or write access to the Squid allowlist — only file deduplicated approval tickets.
  - Configures `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`, `AGENT_BROWSER_PROXY`, and Orca Electron/Chromium `--proxy-server` inside `orca-personal` without affecting the default throwaway `orca-sandbox` profile.
- **No SQLite over VirtioFS:** `orca-personal` and your Mac desktop keep separate local Taskwarrior SQLite databases and sync end-to-end encrypted via the local `taskchampion-sync` container (`127.0.0.1:8080`, or your Tailscale IP via `BIND_HOST`).
- **Dedicated agent Google account (recommended):** Do not sign into personal Gmail or personal accounts inside Orca's browser. Create a dedicated agent Google account, share your personal Google Calendar to it, and use Gmail filters on your personal inbox to forward only low-risk categories (appointments, travel, deliveries) to the agent account.

### Setup & Start

1. Generate a TaskChampion client UUID and encryption secret, then add them to `.env`:
   ```bash
   uuidgen | tr '[:upper:]' '[:lower:]'   # -> TASKCHAMPION_CLIENT_ID
   openssl rand -hex 32                   # -> TASKCHAMPION_ENCRYPTION_SECRET
   ```
2. Configure your Mac Studio `~/.taskrc` with the same credentials so desktop and sandbox stay in sync *(use `http://<BIND_HOST>:<TASKCHAMPION_PORT>` if you customized `BIND_HOST` or `TASKCHAMPION_PORT`)*:
   ```ini
   sync.server.url=http://127.0.0.1:8080
   sync.server.client_id=<your-TASKCHAMPION_CLIENT_ID>
   sync.encryption_secret=<your-TASKCHAMPION_ENCRYPTION_SECRET>
   ```
3. Build and start `orca-personal`, `egress-proxy`, and `taskchampion-sync`:
   ```bash
   docker compose -f docker-compose.yml -f docker-compose.personal.yml up -d --build orca-personal taskchampion-sync egress-proxy
   ```
4. Grab the pairing link (port `6770`, container defaults to `jl-personal` via `PERSONAL_USER`) and add it as a separate environment in `Orca.app`:
   ```bash
   docker exec jl-personal cat /tmp/orca-serve.out.log
   ```
5. Verify Taskwarrior sync and egress lockdown from both host and container:
   ```bash
   task sync
   docker exec jl-personal bash -lc 'git -C ~/jl-wiki status && task sync'
   ```

### Host-Controlled Personal Profile & Isolated Gmail/Calendar MCP (`workspace-mcp`)

Because `orca-personal` never mounts host `~/.gemini` or `~/.config/opencode`, you can control exactly what enters `orca-personal` from a gitignored host directory at `profiles/${PERSONAL_USER:-jl-personal}/` (overridable via `PERSONAL_PROFILE_DIR` in `.env`, mounted `:ro` at `/seed/personal-profile`). Throwaway `orca-sandbox` never mounts this directory and stays completely untouched.

The image pre-installs `workspace-mcp` outside `/home/${PERSONAL_USER}` (at `/opt/uv-tools` with `/usr/local/bin/workspace-mcp`) so it runs **100% offline over `stdio`** inside Squid lockdown, persists across home volume resets, and avoids the frequent OAuth re-authentication dropouts seen with OpenCode's remote-MCP OAuth client. `config/base-domains.txt` already allowlists `accounts.google.com`, `oauth2.googleapis.com`, `www.googleapis.com`, `gmail.googleapis.com`, and `calendar-json.googleapis.com`.

1. Copy the secret-free template into your per-user gitignored profile directory:
   ```bash
   cp -R profiles/example profiles/jl-personal
   ```
2. Edit `profiles/jl-personal/`:
   - **`manifest.json`**: Controls which `jl-agent-kit` content flows into `orca-personal` before `sync.py` runs (and prunes removed items on subsequent restarts):
     - `"skills"`: `"all"` or an explicit allowlist of skill names (e.g. `["jl-wiki"]`)
     - `"plugins"`: `"all"` or an explicit allowlist of plugin names (e.g. `[]` or `["session-status"]`)
     - `"rules"`: `"inherit"` (`jl-agent-kit/AGENTS.md`), `"override"` (profile `rules/AGENTS.md`), or `"append"` (`jl-agent-kit/AGENTS.md` + profile addendum)
   - **`agy/mcp_config.json`**: Written to `~/.gemini/config/mcp_config.json` (`0600`) on every start so the host stays the single source of truth.
   - **`opencode/mcp.json`**: Merged into `~/.config/opencode/opencode.json` on every start without clobbering auto-discovered Ollama `provider` entries or synced `plugins`; stale MCP entries removed from the host profile are dropped automatically.
   - **`rules/AGENTS.md`**: Personal-assistant rules file used when `"rules"` is `"override"` or `"append"`.
   - **`credentials/`** *(optional, gitignored)*: Initial OAuth client/token seed files copied into `~/.config/personal-mcp/` (`0700` dir, `0600` files) **only if missing** so runtime OAuth token refreshes persist in `orca_personal_home`. Set `RESEED_PERSONAL_CREDENTIALS=1` to force overwriting existing files.
   - **Read-only Gmail/Calendar access *(optional)*:** Add `"--read-only"` to the `workspace-mcp` args/command array in `agy/mcp_config.json` and `opencode/mcp.json` to restrict OAuth scopes and hide mutating mail/calendar tools.
3. Set up OAuth credentials for the **dedicated agent Google account** in Google Cloud Console:
   1. Create a GCP project signed in as the dedicated agent Google account and enable the **Gmail API** and **Google Calendar API**.
   2. Configure the **OAuth consent screen** (External), add Gmail/Calendar scopes, and add the dedicated agent account as a test user while verifying setup.
   3. **Switch the OAuth consent screen publishing status from *Testing* to free *In Production*:** Apps left in *Testing* expire refresh tokens every **7 days**, forcing weekly re-authentication; publishing as *In Production* is free and eliminates the 7-day expiry (for a personal single-account Desktop app you can proceed past Google's unverified-app warning during your one-time sign-in).
   4. Create an **OAuth Client ID** of type **Desktop app**, download the JSON, and save it to:
      ```text
      profiles/jl-personal/credentials/client_secret.json
      ```
   5. Recreate `orca-personal` so `/opt/sandbox/apply-personal-profile.py` applies the profile and seeds `client_secret.json` (`0600`) into `~/.config/personal-mcp/`:
      ```bash
      docker compose -f docker-compose.yml -f docker-compose.personal.yml up -d --force-recreate orca-personal
      ```
   6. Complete the initial interactive Google OAuth login once inside `orca-personal` (or seed an already-authorized token file into `profiles/jl-personal/credentials/`). Subsequent restarts preserve refreshed tokens inside `orca_personal_home`.

*(When `/seed/personal-profile` is absent or empty, `apply-personal-profile.py` is a clean no-op. Malformed JSON or invalid manifest fields fail fast before `sync.py` runs.)*

#### Optional: Read-Only Google Health / Fitbit MCP (`google-health-mcp`)

The image also pre-installs [`google-health-mcp`](https://pypi.org/project/google-health-mcp/) at `/opt/uv-tools` (`/usr/local/bin/google-health-mcp`), which reads Fitbit and Pixel Watch metrics from the Google Health API (`https://health.googleapis.com/`, already allowlisted in `config/base-domains.txt`) into a local SQLite cache. It is **read-only by default** (write tools/scopes are disabled unless `GOOGLE_HEALTH_MCP_WRITE` is set).

1. In Google Cloud Console, enable the **Google Health API** on an **External / In Production** GCP project (you can reuse your existing project and Desktop `client_secret.json` — an External In Production Desktop client can authorize your main personal account — or create a project on your main Google account where Fitbit data lives).
2. On **Google Auth Platform → Data Access**, add the `.readonly` Google Health scopes (`activity_and_fitness.readonly`, `health_metrics_and_measurements.readonly`, `sleep.readonly`, `nutrition.readonly`, `ecg.readonly`, `irn.readonly`, `settings.readonly`, `profile.readonly`, `location.readonly`). Keep the publishing status **In Production** so refresh tokens do not expire after 7 days.
3. Mint `google_tokens.json` on your Mac host (recommended, since `orca-personal` is headless and port `8081` is not forwarded): save your Desktop OAuth client JSON to `~/.config/google-health-mcp/google_client.json`, run `auth` + `doctor`, and authorize with the Google account holding your Fitbit/Health data:
   ```bash
   mkdir -p ~/.config/google-health-mcp && chmod 700 ~/.config/google-health-mcp
   cp /path/to/client_secret.json ~/.config/google-health-mcp/google_client.json
   uvx google-health-mcp auth
   uvx google-health-mcp doctor
   ```
4. Copy `google_client.json` and `google_tokens.json` (`0600`) into an isolated credentials directory inside `orca-personal` (`~/.config/personal-mcp-health`) so tokens never collide with `google-workspace` (`~/.config/personal-mcp`):
   ```bash
   docker exec jl-personal bash -lc 'mkdir -p ~/.config/personal-mcp-health && chmod 700 ~/.config/personal-mcp-health'
   docker cp ~/.config/google-health-mcp/google_client.json jl-personal:/home/jl-personal/.config/personal-mcp-health/google_client.json
   docker cp ~/.config/google-health-mcp/google_tokens.json jl-personal:/home/jl-personal/.config/personal-mcp-health/google_tokens.json
   docker exec jl-personal bash -lc 'chmod 600 ~/.config/personal-mcp-health/google_*.json && GOOGLE_HEALTH_MCP_CONFIG_DIR=~/.config/personal-mcp-health google-health-mcp doctor'
   ```
   *(Refresh tokens do not rotate, so the host-minted token works headlessly inside the container.)*
5. Enable the `google-health` entry in your live profile:
   - **`agy`:** Keep the `google-health` block in `profiles/<user>/agy/mcp_config.json` (removing the block disables it).
   - **OpenCode:** Set `"enabled": true` on `google-health` in `profiles/<user>/opencode/mcp.json` (the template in `profiles/example/` ships with `"enabled": false`).

### Migrating an Existing `/home/sandbox` Personal Volume

If you previously ran `orca-personal` with the hardcoded `sandbox` user (`/home/sandbox`), migrate the existing persistent volume before starting the `jl-personal` container:

1. Stop the old personal container (keeping its volume intact).
2. Preview planned changes read-only:
   ```bash
   ./scripts/migrate-personal-user.sh --dry-run
   ```
3. Run the migration (creates a verified `.tar.gz` backup under `~/.backups/orca-personal-migration` before making any edits):
   ```bash
   ./scripts/migrate-personal-user.sh
   ```
   - Updates `/home/sandbox` paths in `profile-state.db` (`projectGroups`, `folderWorkspaces`, `settings`, `worktreeMeta`, `worktreeIdentityAliases`, `workspaceSession`, and `automationRuns`), collapsing modified split-part domains into `profile_state_documents`, recomputing SHA-256 `content_hash` values, and aligning `profile_state_meta.revision`.
   - Preserves `.orca/orcad-secret-store-<hash>.json` with `0600` permissions (Orca derives `<hash>` from `/etc/machine-id` or `"no-machine-id"` -> `cde918bd54e15d74`, not `$HOME`, so Telegram `bots.enc` stays decryptable; defensive path-hash renaming is also handled if ever present).
   - Verifies `.orca/telegram/bots.enc`, `.config/orca/orca-devices.json`, and `.config/orca/orca-e2ee-keypair.json` remain byte-for-byte unchanged, retargets symlinks, and updates dotfiles/CLI wrappers.
4. Start the updated personal profile:
   ```bash
   docker compose -f docker-compose.yml -f docker-compose.personal.yml up -d --build orca-personal
   ```

*(Use `--volume <name> --from-user <old> --to-user <new>` to migrate any other personal volume.)*

### Running Additional Personal Users (Multi-Instance)

Run additional isolated personal profiles side-by-side by overriding the Compose project name, `PERSONAL_USER`, container names, host ports, and wiki path:

```bash
COMPOSE_PROJECT_NAME=alex-personal \
PERSONAL_USER=alex-personal \
EGRESS_PROXY_CONTAINER=alex-egress-proxy \
TASKCHAMPION_CONTAINER=alex-taskchampion-sync \
PERSONAL_NOVNC_PORT=6082 \
PERSONAL_ORCA_SERVE_PORT=6771 \
TASKCHAMPION_PORT=8081 \
JL_WIKI_PATH="$HOME/alex-wiki" \
EGRESS_CONFIG_DIR="$PWD/config" \
  docker compose -f docker-compose.yml -f docker-compose.personal.yml up -d --build orca-personal taskchampion-sync egress-proxy
```

Pass `EGRESS_PROXY_CONTAINER=alex-egress-proxy` when managing that instance's allowlist with `./scripts/allow-domain.sh`. Each instance automatically mounts only its own isolated `profiles/<PERSONAL_USER>/` directory (or override `PERSONAL_PROFILE_DIR`).

### Managing Egress Domains (`scripts/allow-domain.sh`)

All outbound HTTP/HTTPS requests from `orca-personal` must pass through `egress-proxy:3128`. The container cannot modify `config/` (it is mounted `:ro` only into `egress-proxy`, never into `orca-personal`), so only you on the Mac Studio host can approve new domains.

```bash
# Inspect recently blocked requests (HTTP 403 / TCP_DENIED)
./scripts/allow-domain.sh blocked

# Allow a domain persistently (config/allowed-domains.txt, gitignored) and live-reload Squid
./scripts/allow-domain.sh add example.com

# Allow a domain temporarily for 7 days (config/temp-domains.txt + config/temp-domains-expiry.txt, gitignored)
./scripts/allow-domain.sh temp docs.python.org

# Allow an exact host AND all subdomains using Squid's leading-dot syntax (>= 2 labels)
./scripts/allow-domain.sh temp .example.com

# Remove a domain from persistent and/or temporary allowlists and live-reload Squid
./scripts/allow-domain.sh remove example.com

# Clear all temporary domains and live-reload Squid
./scripts/allow-domain.sh clear-temp

# List all active domains across base, persistent, and temporary tiers
./scripts/allow-domain.sh list

# Resync $JL_WIKI_PATH/memories/orca-egress-allowlist.md from config/*.txt without reloading Squid
./scripts/allow-domain.sh sync-wiki
```

**Automatic `jl-wiki` allowlist sync:**
- `add`, `temp`, `remove`, and `clear-temp` (and therefore `scripts/approve-domain-ticket.sh`) automatically regenerate `$JL_WIKI_PATH/memories/orca-egress-allowlist.md` (OKF v0.3 `type: Memory`, listing **Persistent**, **Temporary**, and **Baseline** tiers from `config/*.txt`), ensure `memories/index.md` links to it, append a dated bullet to `log.md` only when the rendered allowlist changes, and commit locally via `git commit --only` (never pushing and never sweeping unrelated staged or dirty files).
- Run `./scripts/allow-domain.sh sync-wiki` at any time to resync from current `config/*.txt` files without reloading Squid. No-op syncs and `updated:`-date-only differences create no commit and no duplicate `log.md` entry.
- Overrides & safety guards:
  - `JL_WIKI_PATH`: local-only `jl-wiki` Git repository path (default: `$HOME/jl-wiki`).
  - `EGRESS_WIKI_SYNC=0`: explicitly disable automatic syncing.
  - When `EGRESS_CONFIG_DIR` is overridden without an explicit `JL_WIKI_PATH`, wiki sync is skipped by default so tests and disposable stacks never touch `$HOME/jl-wiki`.
  - If `JL_WIKI_PATH` does not exist or is not a Git repository, `allow-domain.sh` logs a warning and exits `0` so Squid allowlist mutations and reloads are never blocked.

**Request / approval workflow (bots, `request-domain` CLI):**

Bots inside `orca-personal` never touch the allowlists or `itsaplan` directly. When a task fails with HTTP `403` from Squid, the bot files a deduplicated approval ticket through the scoped `egress-proxy:3000` itsaplan reverse proxy:

```bash
# Inside orca-personal (ITSAPLAN_API_URL/ITSAPLAN_API_KEY/ITSAPLAN_EGRESS_PROJECT
# come from .env; egress-proxy:3000 is exempt from Squid via NO_PROXY):
request-domain www.example.com --reason "Fetch test page" --temp   # or --permanent
# -> prints the ticket key, e.g. ORCASBX-7 (an existing open ticket for the
#    same domain returns its key instead of creating a duplicate)

# On the Mac Studio host, approve it (validates the domain, runs
# allow-domain.sh, comments on the ticket, moves it to Done):
./scripts/approve-domain-ticket.sh ORCASBX-7 --temp        # or --permanent
```

`request-domain` validates the domain with the same syntax rules as `allow-domain.sh` (rejecting raw IPs, `localhost`, and malformed hostnames) *before* any API call, fails fast when `ITSAPLAN_API_KEY` is unset, and records the requesting bot, reason, recommended scope, and the exact `./scripts/allow-domain.sh` command on the ticket. `approve-domain-ticket.sh` reads `ITSAPLAN_API_KEY` from the environment or the host `.env`; `ITSAPLAN_API_URL` instead defaults to `http://localhost:3000` (the host-reachable itsaplan API — `request-domain`'s container-only `http://egress-proxy:3000` default is unreachable from the host; override via the environment) and approval defaults to the scope recorded on the ticket (or temporary 7-day `--temp` if none is recorded).

**Request / approval workflow (manual):**
1. When an agent or browser task inside `orca-personal` fails with HTTP `403` from Squid, run `./scripts/allow-domain.sh blocked` on the Mac Studio host to inspect the exact denied hostname.
2. Decide whether to grant temporary access (`temp`) or persistent access (`add`). Squid reloads live via `squid -k reconfigure` without restarting `orca-personal`.
3. When temporary access is no longer needed, run `./scripts/allow-domain.sh remove <domain>` or `./scripts/allow-domain.sh clear-temp`.

**Caveats & troubleshooting:**
- **No TLS MITM:** Squid filters on the `CONNECT` host (HTTPS) and the HTTP `Host` (plain HTTP) on ports `443`/`80`; it does not inspect TLS SNI or install a custom root CA. Any domain you add grants full HTTPS access to all paths on that host—avoid permanently allowlisting broad file-hosting, paste, or code-sharing sites.
- **Multi-tenant APIs remain exfiltration channels:** An allowlisted API that accepts arbitrary credentials (e.g. `api.telegram.org` with an attacker's bot token, or `generativelanguage.googleapis.com` / `www.googleapis.com` with an attacker's API key) can still carry data out. The allowlist limits *where* traffic goes, not *whose account* receives it.
- **Temporary domains auto-expire after 7 days:** `allow-domain.sh temp <domain>` stamps `<domain> YYYY-MM-DD` in gitignored `config/temp-domains-expiry.txt` (`EGRESS_TEMP_TTL_DAYS`, default `7`). Re-adding a temp domain refreshes its stamp. Expired entries are pruned host-side on write/`list` operations and omitted container-side by `egress-reload.sh` during a periodic background sweep (`EGRESS_TEMP_SWEEP_SECONDS`, default `3600`). Unstamped legacy entries stay allowed until stamped or removed. Run `./scripts/allow-domain.sh remove <domain>` or `./scripts/allow-domain.sh clear-temp` to revoke temporary access earlier.
- **Ollama cloud models:** Pull/push are blocked, but a `:cloud` model already present on the host would still forward prompts to ollama.com. Keep host Ollama signed out (`ollama signout`) or remove cloud models if you want inference strictly local.
- **Direct connections always fail:** Tools that ignore `HTTP_PROXY`/`HTTPS_PROXY` (or attempt raw UDP/TCP/DNS outside `personal_internal`) fail immediately because `orca-personal` has no external route or external DNS.
- **Ollama & Taskwarrior bypass Squid:** `NO_PROXY` excludes `egress-proxy`, `ollama`, and `taskchampion-sync`. OpenCode discovers Mac Studio Ollama models at `http://egress-proxy:11434/v1` (overridable via `PERSONAL_OLLAMA_BASE_URL`).
- **Debugging proxy issues:**
  ```bash
  docker logs orca-egress-proxy --tail 50
  ./scripts/allow-domain.sh blocked 50
  docker exec jl-personal curl -sv https://api.telegram.org -o /dev/null
  docker exec jl-personal curl -sf http://egress-proxy:11434/api/tags | head -c 200
  ```

**Testing the lockdown:**
```bash
# Hermetic unit tests for allow-domain.sh (no Docker needed)
./tests/test_allow_domain.sh

# Hermetic unit tests for the request-domain CLI + approve-domain-ticket.sh
# (no Docker, no live itsaplan: a stdlib fake API server exercises create,
#  dedupe, invalid-input rejection, and the approve flow)
./tests/test_request_domain.sh

# Hermetic unit tests for weekly encrypted backup script (mock docker/restic/rclone shims)
./tests/test_backup_personal.sh

# Live end-to-end acceptance checks in a disposable compose project (torn down automatically).
# Uses non-colliding container names, host ports, and a temp config dir so it can run safely
# alongside live running orca-sandbox / orca-personal / jl-personal stacks.
./scripts/verify-egress.sh
# Or verify a custom username:
PERSONAL_USER=test-personal VERIFY_PROJECT=orca-test-verify ./scripts/verify-egress.sh

# Live ORCASBX-5 checks in a disposable compose project: scoped itsaplan proxy
# allow/deny + a REAL create+dedupe run of request-domain inside orca-personal
# against your local itsaplan (creates a real ORCASBX ticket for www.example.com
# and leaves it in place for you to approve or cancel; skips the live section
# with a warning when no itsaplan key/host API is available).
./scripts/verify-request-domain.sh
```

### Backing Up `~/jl-wiki`

Because `~/jl-wiki` is mounted `:rw` into `orca-personal`, periodically snapshot it to a verifiable local Git bundle outside the mount (default: `~/.backups/jl-wiki`, keeping the 14 newest bundles):

```bash
./scripts/backup-jl-wiki.sh
```

*(Optional)* Schedule daily backups on macOS via `launchd` (`~/Library/LaunchAgents/local.jl-wiki.backup.plist`) calling `/path/to/orca-sandbox/scripts/backup-jl-wiki.sh`.

### Weekly Encrypted Offsite Backup (`scripts/backup-personal.sh`)

To survive a Mac Studio failure or accidental Docker volume wipe without exposing secrets in plaintext, `scripts/backup-personal.sh` pushes a client-side AES-256 encrypted, deduplicated `restic` snapshot over `rclone` to your **personal** Google Drive.

- **Included:**
  - Verified `git bundle` of `~/jl-wiki`
  - Host config/secrets: `.env`, `profiles/<PERSONAL_USER>/`, `config/{allowed,temp}-domains*.txt`
  - Optional host `~/.taskrc` and `~/.config/google-health-mcp/`
  - Docker volumes `orca_taskchampion_data` and `orca_personal_home` (preserving `.orca/`, Telegram `bots.enc`, pairing keys, `profile-state.db`, `google_health.db`, and SQLite `-wal`/`-shm` sidecars)
- **Excluded:**
  - Reproducible caches & bloat in `orca_personal_home` (`.cache`, `github/jl-agent-kit`, bind-mounted `jl-wiki`, `.npm`, `orcad-artifacts`, Electron/browser caches, `*.log`, `*.tmp`, `*.swp`)
  - `itsaplan` Postgres/MinIO volumes and throwaway `orca_sandbox_home` (hard-guarded)
- **Consistency & safety:**
  - All fail-fast checks (`restic`, `rclone`, `RESTIC_REPOSITORY`, passphrase, Docker daemon, volumes, `jl-wiki` git repo, and `restic cat config`) run **before** stopping any container.
  - Running `orca-personal` and `taskchampion-sync` containers are stopped only for snapshot capture and restarted immediately afterward; an `EXIT` trap guarantees container restart (in reverse order) and deletion of the `0700` temp staging directory even on failure or interrupt.
  - Volume archives are written as uncompressed `.tar` files so `restic`'s content-defined chunking deduplicates weekly snapshots efficiently.

#### One-Time Host Setup

1. **Install `restic` and `rclone`:**
   ```bash
   brew install restic rclone
   ```
2. **Configure `rclone` on your PERSONAL Google Drive account:**
   > **Security warning:** Create the `rclone` remote (e.g. `gdrive-personal`) using your **personal** Google account — **never** use the dedicated agent/bot Google account, and never place backup credentials or `rclone.conf` inside `orca-personal`.
   ```bash
   rclone config
   # Name: gdrive-personal, Type: drive, Scope: drive.file (recommended least-privilege)
   ```
3. **Store your restic passphrase in macOS Keychain** *(also save a copy in your password manager — losing it makes backups unrecoverable)*:
   ```bash
   security add-generic-password -a orca-personal -s orca-personal-restic -w
   ```
4. **Configure `.env`** (see `.env.example` for optional overrides):
   ```ini
   RESTIC_REPOSITORY=rclone:gdrive-personal:backups/orca-personal
   RESTIC_PASSWORD_COMMAND=security find-generic-password -a orca-personal -s orca-personal-restic -w
   BACKUP_KEEP_WEEKLY=8
   BACKUP_KEEP_MONTHLY=6
   ```
5. **Initialize the encrypted repository once:**
   ```bash
   set -a && source .env && set +a
   restic init
   ```
6. **Verify with `--dry-run`, then run your first backup:**
   ```bash
   ./scripts/backup-personal.sh --dry-run
   ./scripts/backup-personal.sh
   ```

#### Install Weekly Sunday `launchd` Schedule

Render `config/launchd/local.orca-personal.backup.plist.example` with your local paths (keeps the repo free of machine-specific home-directory paths):

```bash
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
sed -e "s|__REPO_DIR__|$PWD|g" -e "s|__HOME_DIR__|$HOME|g" \
  config/launchd/local.orca-personal.backup.plist.example \
  > "$HOME/Library/LaunchAgents/local.orca-personal.backup.plist"
chmod 600 "$HOME/Library/LaunchAgents/local.orca-personal.backup.plist"
plutil -lint "$HOME/Library/LaunchAgents/local.orca-personal.backup.plist"

launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.orca-personal.backup.plist"
# Optional immediate test run:
launchctl kickstart -k "gui/$(id -u)/local.orca-personal.backup"
```

*Keychain note:* On the first `launchd` run, macOS may prompt once for `security` access to the Keychain item — click **Always Allow**. If the Mac runs headless with a locked login keychain, switch `RESTIC_PASSWORD_COMMAND` to `RESTIC_PASSWORD_FILE` pointing at a `chmod 600` passphrase file outside the repo.

#### Restore Verification Walkthrough

Test restores periodically so you know your backups actually decrypt and unpack cleanly:

```bash
# 1. Load RESTIC_REPOSITORY / RESTIC_PASSWORD_COMMAND (or export them directly)
set -a && source .env && set +a

# 2. List snapshots and restore latest into an isolated 0700 temp directory
restic snapshots
RESTORE_DIR="$(mktemp -d)" && chmod 700 "$RESTORE_DIR"
restic restore latest --target "$RESTORE_DIR"

# 3. Test-clone the jl-wiki git bundle and verify its integrity
git clone "$RESTORE_DIR/jl-wiki/jl-wiki.bundle" "$RESTORE_DIR/jl-wiki-test-clone"
git -C "$RESTORE_DIR/jl-wiki-test-clone" bundle verify "$RESTORE_DIR/jl-wiki/jl-wiki.bundle"

# 4. Inspect host configs and Docker volume archives
ls -la "$RESTORE_DIR/host" "$RESTORE_DIR/host/config" "$RESTORE_DIR/host/profiles"
tar -tf "$RESTORE_DIR/volumes/orca_taskchampion_data.tar" | head -n 20
tar -tf "$RESTORE_DIR/volumes/orca_personal_home.tar" | head -n 20

# 5. (Full volume restore only — stop containers first!)
# docker compose -f docker-compose.yml -f docker-compose.personal.yml stop orca-personal taskchampion-sync
# docker run --rm -i --user 0:0 --network none -v orca-sandbox_orca_taskchampion_data:/vol orca-sandbox-orca-personal \
#   tar --numeric-owner -xpf - -C /vol < "$RESTORE_DIR/volumes/orca_taskchampion_data.tar"
# docker run --rm -i --user 0:0 --network none -v orca-sandbox_orca_personal_home:/vol orca-sandbox-orca-personal \
#   tar --numeric-owner -xpf - -C /vol < "$RESTORE_DIR/volumes/orca_personal_home.tar"

# 6. Always remove plaintext restored secrets when done verifying
rm -rf -- "$RESTORE_DIR"
```

## Useful Commands

```bash
# Print the current headless Orca pairing URL and web client URL
docker exec orca-sandbox cat /tmp/orca-serve.out.log

# Generate a fresh pairing link (desktop/web or mobile companion app)
docker exec orca-sandbox /opt/Orca/resources/bin/orca-ide pair
docker exec orca-sandbox /opt/Orca/resources/bin/orca-ide pair --mobile

# Refresh jl-agent-kit inside the container after editing it on your Mac Studio
RESEED_AGENT_KIT=1 docker compose up -d --force-recreate

# Re-discover newly pulled Ollama models on the Mac Studio
docker exec orca-sandbox python3 /opt/sandbox/configure-opencode-ollama.py

# Open a shell inside the sandbox
docker exec -it orca-sandbox bash

# Nuke everything and reset to a 100% clean slate
docker compose down -v
```
