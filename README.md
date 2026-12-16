# Claude Code — Dockerized

A Docker container with [Claude Code](https://claude.ai/code), the [GitHub CLI](https://cli.github.com/), and two subordinate agent CLIs — [OpenAI Codex](https://github.com/openai/codex) and [Google Gemini CLI](https://github.com/google-gemini/gemini-cli) — pre-installed and pre-authorized, so Claude can delegate work and get second-opinion code reviews from other models out of the box.

## Sign-in and API Keys

**Claude Code uses your Claude subscription** (Pro or Max) — no API key. Sign
in once inside the container (`claude`, then `/login`); the login is stored on
the `claude-config` volume, survives rebuilds, and never touches `.env` or the
repo. `ANTHROPIC_API_KEY` is deliberately **not supported**: if set, it would
silently take precedence over the subscription and bill the API, so the
entrypoint ignores it.

Everything else is optional:

| Key | Required? | What For | Where to Get It |
|-----|-----------|----------|-----------------|
| `GEMINI_API_KEY` | Optional | Gemini CLI (second-opinion reviews) | [aistudio.google.com](https://aistudio.google.com/apikey) |
| `GH_TOKEN_<OWNER>` | Optional | GitHub auth, one token per account (see below) | [Fine-grained PATs](https://github.com/settings/personal-access-tokens) |
| `CLOUDFLARE_API_TOKEN_<ACCOUNT>` | Optional | Cloudflare API (DNS/zones/Workers), one token per account | [API tokens](https://dash.cloudflare.com/profile/api-tokens) |

Codex needs no API key: it signs in once with your ChatGPT account (`codex login`), persisted in the `codex-auth` volume.

`.env` reaches the container as a **Docker secret** (`/run/secrets/dotenv`), not
as environment variables, so no value shows up in `docker inspect`. The
entrypoint turns the keys it recognizes into private files at boot; nothing
from `.env` is left in any shell's environment.

### GitHub: multiple accounts

Declare one token per GitHub account using the convention `GH_TOKEN_<OWNER>`
(the owner/org name, uppercased, non-alphanumerics → `_`) — e.g.
`GH_TOKEN_EFFINA`, `GH_TOKEN_ERIKCAINEOLSON`. `git` auto-routes by repository
owner; for the `gh` CLI use `gh-for <owner> <args...>` (e.g. `gh-for effina pr
create`). A bare `GH_TOKEN` still works as a single default account. Each token
is kept isolated and scrubbed from the environment at boot — see
[SECURITY.md](SECURITY.md).

## Security

Agents in this container execute model-generated commands without an in-container
prompt — **the container is the trust boundary**. The most important consequence:
the agent can read any secret it can use, so limit what each token/key can do
**at the service that issued it** (fine-grained GitHub PATs with least privilege
and short expiry; dedicated API keys with spend caps). Full threat model,
isolation controls, the user-namespace tradeoff, mount posture, and verification
steps are in **[SECURITY.md](SECURITY.md)**.

## Quick Start

```bash
# 1. Clone and enter the directory
cd claude-code-dockerized

# 2. Create your .env file from the template
cp .env.example .env

# 3. Edit .env and add the tokens you use (all optional — the file must exist,
#    even if empty, because it's mounted as a secret)
nano .env    # or your editor of choice

# 4. Create the Codex auth volume (once per machine — it is declared `external`
#    so `docker compose down -v` can never wipe the Codex login)
docker volume create codex-auth

# 5. Build and run
docker compose up -d --build
docker compose exec claude claude   # first run: /login with your Claude subscription

# Or run interactively in one shot
docker compose run --rm claude claude
```

## Usage

### Interactive Session

```bash
# Start the container
docker compose up -d

# Launch Claude Code interactively
docker compose exec claude claude
```

### One-Shot Commands

```bash
# Run a single prompt
docker compose run --rm claude claude -p "explain this codebase"

# Run with full autonomy (use with caution)
docker compose run --rm claude claude -p --dangerously-skip-permissions "fix the bug in main.py"
```

### Working with Your Code

The `workspace/` directory is mounted into the container at `/workspace`. Put your project files there, or change the volume mount in `docker-compose.yml` to point at an existing project:

```yaml
volumes:
  - /path/to/your/project:/workspace
```

#### Extra directories (machine-specific)

To mount additional host directories without touching the committed
`docker-compose.yml`, copy `docker-compose.override.yml.example` to
`docker-compose.override.yml` (gitignored) and list them there:

```yaml
services:
  claude:
    volumes:
      - ${HOME}/Documents/Notes:/projects/notes
```

Compose loads the override file automatically — no `-f` flags — and appends
these mounts to the base file's. Relative paths resolve against the repo
directory, `~` is not expanded (use `${HOME}`), and each target path must be
unique. Apply with `docker compose up -d claude`.

### Using the GitHub CLI

GitHub tokens are declared per account as `GH_TOKEN_<OWNER>` in `.env` (see
[GitHub: multiple accounts](#github-multiple-accounts) above). `git` over HTTPS
auto-routes to the right account by repository owner; for the `gh` CLI, pick the
account with `gh-for <owner>`:

```bash
docker compose exec claude gh-for effina repo list
docker compose exec claude gh-for effina pr create --title "My PR" --body "Description"
```

A bare `GH_TOKEN` (no suffix), if set, authenticates plain `gh` as a single
default account:

```bash
docker compose exec claude gh repo list
```

### Using Cloudflare

Cloudflare tokens follow the same per-account pattern as GitHub: declare
`CLOUDFLARE_API_TOKEN_<ACCOUNT>` (any label, uppercased, non-alphanumerics → `_`)
and optionally `CLOUDFLARE_ACCOUNT_ID_<ACCOUNT>` in `.env`. At boot each token
is written to a private `0600` file and scrubbed from the environment; run a
command as one account with `cf-for`, which exports `CLOUDFLARE_API_TOKEN` /
`CF_API_TOKEN` (and the account ID, if set) for that command only:

```dotenv
# .env
CLOUDFLARE_API_TOKEN_EFFINA=...
CLOUDFLARE_ACCOUNT_ID_EFFINA=...
```

```bash
cf-for --list                                  # accounts with a token
cf-for effina npx wrangler whoami
cf-for effina sh -c 'curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  https://api.cloudflare.com/client/v4/user/tokens/verify'
```

Use **custom API tokens** limited to specific zones with the least permission
(e.g. `Zone:DNS:Edit`), never the Global API Key — the agent can read any token
it can use. `.cloudflare.com` is in the [egress allowlist](egress/README.md).

### OpenAI Codex (subordinate coding agent)

The image ships the [Codex CLI](https://github.com/openai/codex), and everything
Codex needs to work **out of the box** is codified in the build — the only
manual step, ever, is the one-time ChatGPT sign-in:

```bash
docker compose exec claude codex login
```

The login lands in the external `codex-auth` volume (`CODEX_HOME` points there),
so it survives restarts, rebuilds, and even `docker compose down -v`. Everything
else is automatic:

- **Claude Code permissions** — on every boot the entrypoint merges
  `Bash(codex exec:*)` (plus version/login-status checks) into the allowlist in
  `~/.claude/settings.json`, so Claude can drive Codex without permission
  prompts even on a brand-new `claude-config` volume. The merge is a set-union:
  rules and settings you add yourself are preserved.
- **Codex defaults** — `~/.claude/codex/config.toml` is written on first boot
  with `approval_policy = "never"` and `sandbox_mode = "danger-full-access"`
  (the container itself is the sandbox; see the comment in `entrypoint.sh`).
  Claude drives Codex in-process with `codex exec "<task>"` — no host Docker
  daemon involved.

If boot logs show `config.toml: Permission denied` or
`external volume "codex-auth" not found`, see [Troubleshooting](#troubleshooting).

### Google Gemini (second-opinion code reviews)

The image also ships the [Gemini CLI](https://github.com/google-gemini/gemini-cli),
which Claude drives over Bash the same way it drives Codex. Setup is one line:
put a `GEMINI_API_KEY` in `.env` (free tier at
[aistudio.google.com/apikey](https://aistudio.google.com/apikey)) — no login
flow, nothing stored in a volume. The entrypoint pre-authorizes
`Bash(gemini -p:*)` in the Claude Code allowlist, and the image sets
`GEMINI_CLI_TRUST_WORKSPACE=true` (headless `gemini -p` refuses untrusted
directories; the container is the trust boundary, same posture as Codex).

```bash
# Non-interactive, from any project directory — @path pulls files into context
gemini -p "@src/ Review this module for bugs and race conditions"
```

### Outbound SSH (reach your own servers)

So Claude can SSH out to servers in a walled garden, the container generates a
**fresh, dedicated SSH keypair inside itself** on first boot — your personal SSH
key is never mounted in. Nothing listens for inbound connections; the container
only acts as an SSH *client*.

On first boot the public key is printed to the container logs:

```bash
docker compose logs claude | grep -A1 "public key"
```

You can also read it any time:

```bash
docker compose exec claude cat ~/.claude/ssh/id_ed25519.pub
```

Add that public key to each target server's `~/.ssh/authorized_keys`. Then SSH
out from inside the container — the key, `known_hosts`, and config are wired up
automatically:

```bash
docker compose exec claude ssh user@your-server
```

The keypair, config, and `known_hosts` live in the persisted `claude-config`
volume, so the public key you authorize stays stable across restarts. To rotate
it, delete the key and restart:

```bash
docker compose exec claude rm -f ~/.claude/ssh/id_ed25519 ~/.claude/ssh/id_ed25519.pub
docker compose restart claude
```

#### Importing your own keys and config (`./ssh`)

Files dropped into the repo's `ssh/` directory (gitignored and excluded from the
build context — only its README is committed) are **automatically copied into
`~/.ssh` inside the container on every start**: private keys land with mode
`600` and are wired up as `IdentityFile` fallbacks, `*.pub` files get `644`, a
file named `config` is `Include`d ahead of the container defaults so its
per-host settings win, and a `known_hosts` file is merged into the persisted
one. See `ssh/README.md` for details. Changes take effect on the next
`docker compose restart claude` — note a plain restart of an *old* container
re-runs that container's baked-in entrypoint, so after pulling entrypoint
changes, recreate it (`docker compose up -d --build`).

#### Key permissions

On every boot the entrypoint locks the keypair to `0400` (read-only, owner only).
The keys are generated once and should never be edited in place, so removing the
write bit guards against accidental or unwanted changes — and `ssh` refuses to
use a private key that's group/world-readable anyway. If you ever genuinely need
to modify them (e.g. manual rotation), `chmod 600` first, make the change, and
the next boot will re-lock them to `0400`.

### PHP / Laravel toolchain + dev services

When built with `INSTALL_PHP=true` (see [Language toolchains](#language-toolchains)),
the image ships **PHP 8.5 CLI** (Sury repo, pinned via the `PHP_VERSION` build
arg) with the extension set Laravel apps need — `pdo_mysql`, `gd`
(freetype/jpeg/webp), `zip`, `intl`, `bcmath`, `exif`, `redis`, `mbstring`,
`xml`, `curl`, `sqlite3` — plus **Composer 2**. `php artisan`, `pest`,
`phpstan`, and `pint` all run natively inside the container.

For apps that need a real database, the compose file defines sibling
containers on the same network (not published to the host):

| Service | Image | Reach it at |
|---------|-------|-------------|
| `dev-mariadb` | `mariadb:10.11.20` | `DB_HOST=dev-mariadb`, port `3306` |
| `dev-redis` | `redis:8.12-alpine` | `REDIS_HOST=dev-redis`, port `6379` |

`docker compose up -d` starts them alongside the claude container. A one-shot
`dev-mariadb-init` sidecar creates the empty `testing` database (for test
suites that set `DB_DATABASE=testing`) and grants the app user on it — it's
idempotent and exits after running. Data persists in the `mariadb-data`
volume. Dev credentials default to `app` / `secret` (root: `root`)
and can be overridden in `.env`.

### Spinning up test containers (rootless Docker-in-Docker)

The host Docker socket is **not** mounted — mounting `/var/run/docker.sock`
would give any agent in the container control of the host daemon, a trivial
escape to host root. Instead, an isolated rootless Docker-in-Docker daemon runs
as a profile-gated sidecar for testcontainers and image builds:

```bash
docker compose --profile dind up -d          # start the isolated daemon
docker compose exec claude docker run --rm hello-world   # runs inside dind
```

The `claude` container's `DOCKER_HOST` points at `tcp://dind:2375`, so `docker`,
`docker compose`, and testcontainers "just work" from inside — but every
container they create lives inside the sidecar's **own** nested daemon. It
cannot see the host filesystem, the host's other containers, or your secrets. A
nested `-v /:/host` mounts the sidecar, not the host.

The sidecar is `privileged` (needed for the user-namespace/overlay setup), but
dockerd and everything it launches run rootless (unprivileged, uid-remapped),
and the agent only reaches it over the TCP API — never as a shell — so it can't
leverage that privilege to reach real host root. Port `2375` is non-TLS but
never published to the host; only sibling containers on the compose network can
reach it. With the `dind` profile stopped, `docker` commands inside the
container simply fail to connect — there is no host daemon access by default.

### Docker access: host daemon via socket proxy (opt-in)

When the agent needs to see or manage containers on your **host** (inspect your
dev stack, read logs, restart a service), use the profile-gated `docker-proxy`
sidecar instead of mounting the socket. Only the proxy
([linuxserver/socket-proxy](https://github.com/linuxserver/docker-socket-proxy),
a hardened fork of tecnativa's with a read-only root filesystem) mounts
`/var/run/docker.sock`; the `claude` container reaches it over TCP through an
allowlist of Docker API sections.

```bash
docker compose --profile docker-proxy up -d
docker compose exec claude docker-host ps        # host daemon, via the proxy
docker compose exec claude docker ps             # still dind
```

`docker-host <args...>` runs one docker command against the proxy, so plain
`docker` (and testcontainers) keep using the isolated dind daemon. To point
everything at the proxy instead, set `CLAUDE_DOCKER_HOST=tcp://docker-proxy:2375`
in `.env` — but then anything that creates containers will fail on the
read-only defaults.

Permissions are toggled per API section with `DOCKER_PROXY_*` flags in `.env`
(see `.env.example`), then `docker compose --profile docker-proxy up -d` to apply:

| Level | Flags | What the agent can do |
|-------|-------|-----------------------|
| **Read-only** (default) | `CONTAINERS`, `IMAGES`, `NETWORKS`, `VOLUMES`, `INFO`, `ALLOW_LOGS` = 1 | `ps`, `inspect`, `logs`, `images`, … |
| **Lifecycle** | + `ALLOW_START` / `ALLOW_STOP` / `ALLOW_RESTARTS` = 1 | start/stop/restart **existing** containers |
| **Full write** ⚠️ | + `POST` = 1 (and `EXEC`, `BUILD`) | create containers — **equivalent to host root** |

Two things to know before using it:

- **Read-only still exposes other containers' secrets.** `docker inspect`
  returns every container's environment. This container's `.env` is a secret
  file and doesn't appear there — but env vars of your *other* host containers
  (app databases, other projects) do.
- **`POST=1` defeats the sandbox.** The proxy filters by URL, not request body,
  so it cannot stop `docker run --privileged -v /:/host`. For anything that
  *creates* containers (testcontainers, builds), use the dind sidecar above.

The proxy is never published to the host, and works alongside the egress
lockdown overlay. Set `DOCKER_SOCKET_PATH` if your host socket isn't at
`/var/run/docker.sock` (e.g. rootless Docker).

### Rebuilding

```bash
docker compose up -d --build
```

Persisted across rebuilds: the Claude Code subscription login, settings,
history, and MCP servers (`claude-config` volume), the Codex login (`codex-auth`), the container
SSH keypair, and database data. Token files and the permission allowlist are
regenerated from `.env` on every boot. Add the same `-f`/`--profile` flags you
normally run with (egress overlay, `dind`, `docker-proxy`, `db`).

## Configuration

### Environment Variables

See `.env.example` for all available options. Key settings:

| Variable | Default | Description |
|----------|---------|-------------|
| `GEMINI_API_KEY` | — | Enables the Gemini CLI for second-opinion reviews |
| `BASE_IMAGE`, `MARIADB_IMAGE`, `REDIS_IMAGE`, … | pinned upstream | Image overrides — see [Container images](#container-images-hardened-options) |
| `GIT_USER_NAME` | — | Git commit author name |
| `GIT_USER_EMAIL` | — | Git commit author email |
| `CLAUDE_DOCKER_HOST` | `tcp://dind:2375` | Daemon the `docker` CLI uses: dind, or `tcp://docker-proxy:2375` for the host via the socket proxy |

Only keys the entrypoint knows about are used from `.env`, and none are
exported. If you need a plain, non-secret variable in every shell, add it under
`environment:` in your `docker-compose.override.yml`.

### Container images (hardened options)

Every image is pinned to a specific upstream version by default, so the stack
works without a Docker account. To swap in
[Docker Hardened Images](https://www.docker.com/products/hardened-images/) —
free, minimal, continuously patched, signed — log in on the **host** once with
your Docker Hub account and set the overrides in `.env`:

```bash
docker login dhi.io
```

| Variable | Default | Hardened option | Notes |
|----------|---------|-----------------|-------|
| `BASE_IMAGE` | `node:24-slim` | `dhi.io/node:24-dev` | Needs the `-dev` variant (the Dockerfile uses apt + a shell). Debian 13 with Docker's own package repo — test the build before you depend on it. |
| `MARIADB_IMAGE` | `mariadb:10.11.20` | `dhi.io/mariadb:10.11` | Runs as uid 65532 (upstream: 999). Existing data needs a one-time `docker run --rm -v claude-code-dockerized_mariadb-data:/d alpine chown -R 65532:65532 /d`. |
| `REDIS_IMAGE` | `redis:8.12-alpine` | `dhi.io/redis:8` | Drop-in; nothing persisted. |
| `DIND_IMAGE` | `docker:29.10-dind-rootless` | — | DHI's dind runs dockerd as **root**; stay on upstream rootless. |
| `DOCKER_PROXY_IMAGE` | `lscr.io/linuxserver/socket-proxy:3.4.9` | — | No DHI equivalent; runs with a read-only root filesystem. |
| `SQUID_IMAGE` | `ubuntu/squid:7.2-26.04` | — | Egress overlay only. |

Apply with `docker compose up -d --build` (base image) or `docker compose up -d`
(services).

### Language toolchains

Node and the agent CLIs are always present. Every **language toolchain** —
Python, Go, PHP, Ruby, Rust — is **opt-in** and **off by default**, so the base
image stays lean and nobody inherits a stack they don't use. Pick yours by
setting the matching `INSTALL_*` flag to `true` in `.env`, then rebuild:

```dotenv
# .env
INSTALL_PYTHON=true
INSTALL_GO=true
INSTALL_PHP=true
```

```bash
docker compose up -d --build
```

| Flag | Installs | Notes |
|------|----------|-------|
| `INSTALL_PYTHON` | python3 + pip + venv + uv | Many MCP servers / tools assume python3 — the one most setups want on |
| `INSTALL_GO` | Go toolchain + sqlc | latest stable, arch-aware |
| `INSTALL_PHP` | PHP 8.5 CLI + extensions + Composer 2 | Laravel; version via `PHP_VERSION` |
| `INSTALL_RUBY` | Ruby + Bundler + Rails | includes build-essential for native gems |
| `INSTALL_RUST` | Rust (rustup, minimal profile) + Cargo | installed for the non-root user |
| `INSTALL_DOTNET` | .NET SDK (C#/F#) | current LTS channel; telemetry opted out |

Adding another language (e.g. Java, Elixir) is the same pattern: a new
`ARG INSTALL_*` and a gated `RUN` block in the `Dockerfile`, a passthrough in
`docker-compose.yml`, and a registry entry in `egress/squid.conf`.

**Safety.** These toolchains' package managers (`pip`, `cargo`, `gem`, `go get`,
`composer`) download and execute third-party code at install time — the same
supply-chain exposure for every language. The container boundary (non-root,
dropped caps, disposable) and the [egress allowlist](egress/README.md) are what
contain it; the latter already allowlists crates.io, RubyGems, PyPI, and the Go
proxy. See [SECURITY.md](SECURITY.md).

### Custom MCP Configuration

To add MCP servers, register them user-scope from inside the container, or add
them per-project with a committed `.mcp.json` in the project root:

```bash
docker compose exec claude claude mcp add-json my-server '{"type":"stdio","command":"...","args":[]}' --scope user
```

User-scope servers are stored in `.claude.json` (an `mcpServers` key in
`settings.json` is silently ignored). The image sets
`CLAUDE_CONFIG_DIR=/home/node/.claude`, so that file lives at
`~/.claude/.claude.json` on the **`claude-config` volume** — your MCP servers,
per-project settings, and onboarding state survive rebuilds and recreates, and
never touch the repo.

Upgrading from an image without this: on first boot the entrypoint seeds the
volume copy from the newest `~/.claude/backups/.claude.json.backup.*` (Claude
Code keeps these on the volume), so servers you registered before the rebuild
carry over. An existing volume copy is never overwritten.

The file can hold secrets (MCP server `env`/headers), so treat the volume
accordingly. Project-scope `.mcp.json` files live with each project.

### Build Arguments

| Arg | Default | Description |
|-----|---------|-------------|
| `BASE_IMAGE` | `node:24-slim` | Base image (e.g. `dhi.io/node:24-dev`) — set via `.env` |
| `CLAUDE_CODE_VERSION` | `latest` | Claude Code version (or pin a specific version) |
| `CODEX_VERSION` | `latest` | OpenAI Codex CLI version |
| `GEMINI_CLI_VERSION` | `latest` | Google Gemini CLI version |
| `GIT_DELTA_VERSION` | `0.18.2` | Pin git-delta version |
| `PHP_VERSION` | `8.5` | PHP CLI version installed from the Sury repo (when `INSTALL_PHP=true`) |
| `INSTALL_PYTHON` | `false` | Install Python 3 + pip + venv + uv |
| `INSTALL_GO` | `false` | Install the Go toolchain + sqlc |
| `INSTALL_PHP` | `false` | Install PHP + extensions + Composer |
| `INSTALL_RUBY` | `false` | Install Ruby + Bundler + Rails |
| `INSTALL_RUST` | `false` | Install Rust (rustup, minimal) + Cargo |
| `INSTALL_DOTNET` | `false` | Install the .NET SDK (C#/F#), current LTS |

The `INSTALL_*` flags are usually set in `.env` (see [Language toolchains](#language-toolchains)), but can also be passed directly: `docker compose build --build-arg INSTALL_RUST=true`.

## What's Included

**Always present:**

- **Node.js 24** (slim) — base image
- **Claude Code** — Anthropic's CLI agent
- **OpenAI Codex CLI** — subordinate coding agent, pre-authorized for Claude and driven in-process via `codex exec`
- **Google Gemini CLI** — second-opinion code reviews via `gemini -p`, keyed by `GEMINI_API_KEY`
- **GitHub CLI (gh)** — GitHub operations from the terminal
- **Docker CLI** — drives the rootless Docker-in-Docker sidecar, or the host daemon through the opt-in socket proxy (see above)
- **ripgrep** — fast code search
- **git-delta** — improved diff output
- **OpenSSH client** — outbound SSH to your own servers (auto-keyed)
- **git, curl, wget, jq, nano, vim-tiny** — standard dev tools

**Optional language toolchains** — off by default, opt in per build (see [Language toolchains](#language-toolchains)):

- **Python 3** + pip + venv + **uv** — `INSTALL_PYTHON`
- **Go** toolchain + sqlc — `INSTALL_GO`
- **PHP 8.5 CLI + Composer 2** (Laravel) — `INSTALL_PHP`
- **Ruby** + Bundler + Rails — `INSTALL_RUBY`
- **Rust** (rustup, minimal) + Cargo — `INSTALL_RUST`
- **.NET SDK** (C#/F#, current LTS) — `INSTALL_DOTNET`

**Sibling services** (profile-gated):

- **dev-mariadb / dev-redis** — database + cache containers for local app runs and test suites
- **dind** — isolated rootless Docker daemon for test containers and builds
- **docker-proxy** — filtered, read-only-by-default access to the host Docker daemon

## Troubleshooting

### `.env` not found / tokens missing at boot

`.env` is mounted as a Docker secret, so it must exist (`cp .env.example .env`,
even if you leave it empty). If boot logs say `/run/secrets/dotenv exists but is
not readable`, you're on a Linux host where `.env` isn't readable by uid 1000 —
`chmod 640 .env && sudo chgrp 1000 .env`, then `docker compose restart claude`.

### Claude Code asks for an API key / bills the API

It shouldn't — sign in with your subscription (`claude`, then `/login`). If
`ANTHROPIC_API_KEY` is set in your host shell or an override file, remove it;
the entrypoint already ignores it in `.env`.

### Gemini CLI errors out

`API key not valid` means the `GEMINI_API_KEY` in `.env` is wrong, expired, or
revoked — mint a new one at [aistudio.google.com/apikey](https://aistudio.google.com/apikey)
and restart the container so the key file is rewritten (`docker compose restart claude`).
A "not running in a trusted directory" error means `GEMINI_CLI_TRUST_WORKSPACE`
isn't set — it's baked into the image, so this only happens if you've overridden
the environment; rebuild or export `GEMINI_CLI_TRUST_WORKSPACE=true`.

### "external volume \"codex-auth\" not found"

The `codex-auth` volume is declared `external` so `docker compose down -v` can't wipe the Codex login, which means Compose won't create it for you. Create it once before the first bring-up:

```bash
docker volume create codex-auth
```

### "config.toml: Permission denied" from entrypoint.sh

The `codex-auth` volume was created root-owned, so the `node` user can't write Codex's config into it. This happens when the volume is first mounted by an image that predates the fix creating `/home/node/.claude/codex` in the image (Docker initializes an empty volume with the image directory's ownership — no directory in the image means the mountpoint defaults to root).

Fix the existing volume's ownership (safe — preserves any Codex login already stored there):

```bash
docker run --rm -v codex-auth:/codex alpine chown -R 1000:1000 /codex
```

Then rebuild so fresh volumes get the right ownership automatically:

```bash
docker compose build && docker compose up -d
```

### GitHub CLI not authenticated

Check that a token is set in `.env` using the `GH_TOKEN_<OWNER>` convention (or a
bare `GH_TOKEN` default), and that you're selecting the account with
`gh-for <owner> ...` — e.g. `gh-for effina pr list`. Prefer a fine-grained PAT
scoped to the specific repositories with least privilege (usually Contents +
Pull requests); see [SECURITY.md](SECURITY.md) for the rationale.
