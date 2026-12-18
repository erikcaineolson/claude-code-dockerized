#!/usr/bin/env bash
set -e

# -----------------------------------------------------------------------------
# Load .env from the `dotenv` Docker secret — NOT from the container config
#
# compose mounts ./.env at /run/secrets/dotenv instead of using `env_file`, so
# no key appears in `docker inspect` (or to anything reading container config
# through the docker-proxy). It is parsed here as plain KEY=VALUE data — never
# `source`d, so nothing in it executes — into UNEXPORTED shell variables that
# only this script sees. The sections below turn the ones it understands into
# private files (GitHub, Cloudflare, Gemini) and everything is unset before
# the CMD runs. A key already set in the container environment wins.
# -----------------------------------------------------------------------------
DOTENV_SECRET="${DOTENV_SECRET:-/run/secrets/dotenv}"
if [ -r "$DOTENV_SECRET" ]; then
  _dotenv_keys=()
  declare -A _from_dotenv=()
  while IFS= read -r _line || [ -n "$_line" ]; do
    _line="${_line%$'\r'}"
    _line="${_line#"${_line%%[![:space:]]*}"}"
    case "$_line" in ''|'#'*) continue ;; esac
    _line="${_line#export }"
    _key="${_line%%=*}"
    _key="${_key%"${_key##*[![:space:]]}"}"
    [ "$_key" != "$_line" ] || continue
    [[ "$_key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # Keys set in the container environment win; later .env lines win over
    # earlier ones (same as compose).
    [ -z "${!_key+x}" ] || [ -n "${_from_dotenv[$_key]:-}" ] || continue
    _val="${_line#*=}"
    _val="${_val#"${_val%%[![:space:]]*}"}"
    if [[ "$_val" == \"*\" && ${#_val} -ge 2 ]] || [[ "$_val" == \'*\' && ${#_val} -ge 2 ]]; then
      _val="${_val:1:${#_val}-2}"
    else
      _val="${_val%%[[:space:]]#*}"
      _val="${_val%"${_val##*[![:space:]]}"}"
    fi
    printf -v "$_key" '%s' "$_val"
    [ -n "${_from_dotenv[$_key]:-}" ] || _dotenv_keys+=("$_key")
    _from_dotenv[$_key]=1
  done < "$DOTENV_SECRET"
  echo "[entrypoint] Loaded ${#_dotenv_keys[@]} settings from the dotenv secret (not exported)"
elif [ -e "$DOTENV_SECRET" ]; then
  echo "[entrypoint] WARNING: ${DOTENV_SECRET} exists but is not readable by $(id -un) (uid $(id -u))."
  echo "[entrypoint]          On a Linux host, make .env readable by uid 1000 (e.g. chmod 640 .env and chgrp 1000 .env)."
fi
unset _line _key _val

# Claude Code authenticates with your Claude subscription (`claude` → /login,
# stored on the claude-config volume). An Anthropic API key would silently take
# precedence over it and bill the API instead, so it is never passed through.
# Codex likewise uses its ChatGPT login (`codex login`), not OPENAI_API_KEY.
for _var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY; do
  if [ -n "${!_var:-}" ]; then
    echo "[entrypoint] Ignoring ${_var} from .env — Claude Code uses your subscription login, Codex its ChatGPT login."
  fi
  unset "$_var"
done

# Configure git if GIT_USER_NAME and GIT_USER_EMAIL are set
if [ -n "$GIT_USER_NAME" ]; then
  git config --global user.name "$GIT_USER_NAME"
fi
if [ -n "$GIT_USER_EMAIL" ]; then
  git config --global user.email "$GIT_USER_EMAIL"
fi

# -----------------------------------------------------------------------------
# Persist Claude Code's global state (.claude.json) across rebuilds
#
# The image sets CLAUDE_CONFIG_DIR=~/.claude, so Claude Code keeps .claude.json
# (user-scope MCP servers, per-project settings, onboarding state) on the
# claude-config volume instead of the throwaway container filesystem. Nothing is
# written to the repo.
#
# One-time seed when the volume has no .claude.json yet, first match wins:
#   1. ~/.claude.json — this container was started by an older image,
#   2. the newest ~/.claude/backups/.claude.json.backup.* — Claude Code writes
#      these to the volume, so MCP servers registered under an older image
#      survive the first rebuild onto this one.
# An existing volume copy is never overwritten.
# -----------------------------------------------------------------------------
if [ -z "${CLAUDE_CONFIG_DIR:-}" ]; then
  echo "[entrypoint] WARNING: CLAUDE_CONFIG_DIR is unset — .claude.json (user-scope MCP servers) is on the container filesystem and will be lost on the next recreate. Rebuild the image or set CLAUDE_CONFIG_DIR in docker-compose.yml." >&2
fi
CLAUDE_STATE_FILE="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.claude.json"
if [ ! -s "$CLAUDE_STATE_FILE" ]; then
  _seed=""
  if [ -s "$HOME/.claude.json" ] && [ "$HOME/.claude.json" != "$CLAUDE_STATE_FILE" ]; then
    _seed="$HOME/.claude.json"
  else
    _seed="$(ls -t "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/backups/.claude.json.backup.* 2>/dev/null | head -n 1 || true)"
  fi
  if [ -n "$_seed" ] && jq -e . "$_seed" >/dev/null 2>&1; then
    cp "$_seed" "$CLAUDE_STATE_FILE"
    chmod 600 "$CLAUDE_STATE_FILE"
    echo "[entrypoint] Seeded ${CLAUDE_STATE_FILE} from ${_seed} (MCP servers and settings carried over)"
  fi
  unset _seed
fi

# -----------------------------------------------------------------------------
# GitHub auth — multiple accounts, kept OUT of the interactive environment
#
# Declare one token per GitHub account in .env using the convention
#   GH_TOKEN_<OWNER>   (OWNER = the github.com owner/org name, uppercased, with
#                       every non-alphanumeric turned into `_`), e.g.
#                       GH_TOKEN_EFFINA, GH_TOKEN_ERIKCAINEOLSON.
# A bare GH_TOKEN (no suffix) still works as the default/fallback account.
#
# At boot we:
#   1. write each token to a private 0600 file under $GH_TOKENS_DIR (NOT a
#      persisted volume, NOT the process environment),
#   2. unset every GH_TOKEN* variable from this shell so it is NOT inherited by
#      Claude Code or any command it runs — nothing leaks the token via an `env`
#      dump, /proc/<pid>/environ, a crash log, or `docker inspect`, and
#   3. wire git (via a credential helper) and a `gh-for` helper to select the
#      right token by repository owner.
#
# IMPORTANT: this limits *accidental* leakage and `docker inspect` exposure. It
# does NOT stop a command the agent deliberately runs from reading the token
# files — the agent runs unsandboxed in here by design. The real blast-radius
# control is scoping each token service-side (fine-grained PAT, least
# privilege, short expiry). See SECURITY.md.
# -----------------------------------------------------------------------------
export GH_TOKENS_DIR="${GH_TOKENS_DIR:-$HOME/.config/gh-tokens}"
LOCAL_BIN="$HOME/.local/bin"
mkdir -p "$GH_TOKENS_DIR" "$LOCAL_BIN"
chmod 700 "$GH_TOKENS_DIR"
# Start clean so a token removed from .env doesn't linger from a previous boot.
rm -f "$GH_TOKENS_DIR"/* "$GH_TOKENS_DIR"/.owner-map 2>/dev/null || true

gh_wrote_any=0
for _var in "${!GH_TOKEN_@}"; do
  [ -n "$_var" ] || continue
  _acct="${_var#GH_TOKEN_}"
  _val="${!_var}"
  [ -n "$_val" ] || continue
  printf '%s' "$_val" > "$GH_TOKENS_DIR/$_acct"
  chmod 600 "$GH_TOKENS_DIR/$_acct"
  gh_wrote_any=1
done
if [ -n "${GH_TOKEN:-}" ]; then
  printf '%s' "$GH_TOKEN" > "$GH_TOKENS_DIR/_DEFAULT"
  chmod 600 "$GH_TOKENS_DIR/_DEFAULT"
  gh_wrote_any=1
fi

if [ "$gh_wrote_any" = 1 ]; then
  # Optional explicit owner->account overrides for when a repo owner/org name
  # doesn't match its token's account key. Format: "owner1=ACCT1,owner2=ACCT2".
  printf '%s' "${GH_OWNER_MAP:-}" > "$GH_TOKENS_DIR/.owner-map"
  chmod 600 "$GH_TOKENS_DIR/.owner-map"

  # git credential helper: picks the token by repo owner from the request path.
  cat > "$LOCAL_BIN/git-credential-ghmap" <<'HELPER'
#!/usr/bin/env bash
# git credential helper — route github.com auth to the per-owner token written
# by entrypoint.sh. Stateless; reads token files, never the environment.
[ "${1:-}" = get ] || exit 0
host="" ; path=""
while IFS='=' read -r k v; do
  case "$k" in host) host=$v ;; path) path=$v ;; esac
done
[ "$host" = github.com ] || exit 0
dir="${GH_TOKENS_DIR:-$HOME/.config/gh-tokens}"
owner="${path%%/*}"
norm() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g'; }
acct="$(norm "$owner")"
if [ -r "$dir/.owner-map" ]; then
  mapped="$(tr ',' '\n' < "$dir/.owner-map" | sed -n "s/^${owner}=//Ip" | head -1)"
  [ -n "$mapped" ] && acct="$mapped"
fi
tok=""
[ -r "$dir/$acct" ] && tok="$(cat "$dir/$acct")"
[ -z "$tok" ] && [ -r "$dir/_DEFAULT" ] && tok="$(cat "$dir/_DEFAULT")"
[ -n "$tok" ] || exit 0
echo "username=x-access-token"
echo "password=$tok"
HELPER
  chmod +x "$LOCAL_BIN/git-credential-ghmap"

  # gh-for <owner> <gh args...> — run gh as the account that owns <owner>.
  cat > "$LOCAL_BIN/gh-for" <<'GHFOR'
#!/usr/bin/env bash
set -euo pipefail
dir="${GH_TOKENS_DIR:-$HOME/.config/gh-tokens}"
[ $# -ge 1 ] || { echo "usage: gh-for <owner> <gh args...>" >&2; exit 2; }
owner="$1"; shift
norm() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g'; }
acct="$(norm "$owner")"
if [ -r "$dir/.owner-map" ]; then
  mapped="$(tr ',' '\n' < "$dir/.owner-map" | sed -n "s/^${owner}=//Ip" | head -1)"
  [ -n "$mapped" ] && acct="$mapped"
fi
tokfile="$dir/$acct"; [ -r "$tokfile" ] || tokfile="$dir/_DEFAULT"
[ -r "$tokfile" ] || { echo "gh-for: no token for owner '$owner' (looked for account '$acct')" >&2; exit 1; }
GH_TOKEN="$(cat "$tokfile")" exec gh "$@"
GHFOR
  chmod +x "$LOCAL_BIN/gh-for"

  # Point git at our helper for github.com only, passing the repo path so the
  # helper can see the owner. --replace-all clears any inherited helper so ours
  # is the sole one consulted.
  git config --global --replace-all credential.https://github.com.helper "$LOCAL_BIN/git-credential-ghmap"
  git config --global credential.https://github.com.useHttpPath true

  # Make bare `gh` usable with the default account (bare GH_TOKEN). gh's config
  # dir isn't a persisted volume, so this re-logs in cheaply on each boot.
  if [ -r "$GH_TOKENS_DIR/_DEFAULT" ]; then
    gh auth login --with-token < "$GH_TOKENS_DIR/_DEFAULT" >/dev/null 2>&1 || true
  fi

  echo "[entrypoint] GitHub: wrote per-owner token files to ${GH_TOKENS_DIR}; git routes by repo owner, use 'gh-for <owner> ...' for gh. Tokens scrubbed from the environment."
fi

# Scrub every GH_TOKEN* from this shell so none is inherited by `exec "$@"`.
for _var in "${!GH_TOKEN_@}"; do [ -n "$_var" ] && unset "$_var"; done
unset GH_TOKEN GH_OWNER_MAP _var _acct _val gh_wrote_any 2>/dev/null || true

# -----------------------------------------------------------------------------
# Cloudflare auth — multiple accounts, same isolation model as GitHub above
#
# Declare one API token per Cloudflare account in .env:
#   CLOUDFLARE_API_TOKEN_<ACCOUNT>    (ACCOUNT = any label, uppercased, with
#                                      every non-alphanumeric turned into `_`)
#   CLOUDFLARE_ACCOUNT_ID_<ACCOUNT>   (optional; exported alongside the token)
# e.g. CLOUDFLARE_API_TOKEN_ERIKCAINEOLSON, CLOUDFLARE_API_TOKEN_EFFINA.
#
# At boot each value is written to a private 0600 file under $CF_TOKENS_DIR and
# every CLOUDFLARE_API_TOKEN* / CLOUDFLARE_ACCOUNT_ID* variable is unset, so no
# token is inherited by Claude Code. Use `cf-for <account> <command...>` to run
# one command with that account's credentials, e.g.
#   cf-for erikcaineolson wrangler whoami
#   cf-for erikcaineolson sh -c 'curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" ...'
# Same caveat as GitHub: scope each token service-side (zone-limited, least
# privilege) — the agent can still read the files it is handed.
# -----------------------------------------------------------------------------
export CF_TOKENS_DIR="${CF_TOKENS_DIR:-$HOME/.config/cf-tokens}"
mkdir -p "$CF_TOKENS_DIR"
chmod 700 "$CF_TOKENS_DIR"
rm -f "$CF_TOKENS_DIR"/* 2>/dev/null || true

cf_wrote_any=0
for _var in "${!CLOUDFLARE_API_TOKEN_@}"; do
  [ -n "$_var" ] || continue
  _acct="${_var#CLOUDFLARE_API_TOKEN_}"
  _val="${!_var}"
  [ -n "$_val" ] || continue
  printf '%s' "$_val" > "$CF_TOKENS_DIR/$_acct.token"
  chmod 600 "$CF_TOKENS_DIR/$_acct.token"
  _idvar="CLOUDFLARE_ACCOUNT_ID_$_acct"
  if [ -n "${!_idvar:-}" ]; then
    printf '%s' "${!_idvar}" > "$CF_TOKENS_DIR/$_acct.account"
    chmod 600 "$CF_TOKENS_DIR/$_acct.account"
  fi
  cf_wrote_any=1
done

if [ "$cf_wrote_any" = 1 ]; then
  # cf-for <account> <command...> — run one command as that Cloudflare account.
  cat > "$LOCAL_BIN/cf-for" <<'CFFOR'
#!/usr/bin/env bash
set -euo pipefail
dir="${CF_TOKENS_DIR:-$HOME/.config/cf-tokens}"
if [ "${1:-}" = --list ]; then
  for f in "$dir"/*.token; do [ -e "$f" ] && basename "$f" .token; done
  exit 0
fi
[ $# -ge 2 ] || { echo "usage: cf-for <account> <command...>   (cf-for --list)" >&2; exit 2; }
acct="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g')"; shift
[ -r "$dir/$acct.token" ] || { echo "cf-for: no token for account '$acct' (see cf-for --list)" >&2; exit 1; }
export CLOUDFLARE_API_TOKEN="$(cat "$dir/$acct.token")"
export CF_API_TOKEN="$CLOUDFLARE_API_TOKEN"
if [ -r "$dir/$acct.account" ]; then
  export CLOUDFLARE_ACCOUNT_ID="$(cat "$dir/$acct.account")"
  export CF_ACCOUNT_ID="$CLOUDFLARE_ACCOUNT_ID"
fi
exec "$@"
CFFOR
  chmod +x "$LOCAL_BIN/cf-for"
  echo "[entrypoint] Cloudflare: wrote per-account token files to ${CF_TOKENS_DIR}; use 'cf-for <account> <command...>'. Tokens scrubbed from the environment."
fi

# Scrub every Cloudflare credential from this shell so none is inherited.
for _var in "${!CLOUDFLARE_API_TOKEN@}" "${!CLOUDFLARE_ACCOUNT_ID@}" "${!CF_API_TOKEN@}"; do [ -n "$_var" ] && unset "$_var"; done
unset _var _acct _val _idvar cf_wrote_any 2>/dev/null || true

# -----------------------------------------------------------------------------
# Gemini API key — a private file plus a `gemini` wrapper
#
# .env no longer reaches the container environment, so `docker compose exec`
# shells would not see GEMINI_API_KEY. The key goes to a 0600 file (container
# filesystem, not a volume) and ~/.local/bin/gemini — ahead of the npm bin on
# PATH — loads it for each invocation, so `gemini -p ...` works everywhere.
# -----------------------------------------------------------------------------
export AGENT_KEYS_DIR="${AGENT_KEYS_DIR:-$HOME/.config/agent-keys}"
mkdir -p "$AGENT_KEYS_DIR"
chmod 700 "$AGENT_KEYS_DIR"
rm -f "$AGENT_KEYS_DIR"/* 2>/dev/null || true
if [ -n "${GEMINI_API_KEY:-}" ]; then
  printf '%s' "$GEMINI_API_KEY" > "$AGENT_KEYS_DIR/gemini"
  chmod 600 "$AGENT_KEYS_DIR/gemini"
fi
cat > "$LOCAL_BIN/gemini" <<'GEMINI'
#!/usr/bin/env bash
key_file="${AGENT_KEYS_DIR:-$HOME/.config/agent-keys}/gemini"
if [ -z "${GEMINI_API_KEY:-}" ] && [ -r "$key_file" ]; then
  GEMINI_API_KEY="$(cat "$key_file")"
  export GEMINI_API_KEY
fi
exec /usr/local/share/npm-global/bin/gemini "$@"
GEMINI
chmod +x "$LOCAL_BIN/gemini"
unset GEMINI_API_KEY

# `docker-host <args...>` — one docker command against the HOST daemon through
# the filtering docker-proxy sidecar, while plain `docker` stays on dind.
cat > "$LOCAL_BIN/docker-host" <<'DOCKERHOST'
#!/usr/bin/env bash
DOCKER_HOST="${DOCKER_PROXY_HOST:-tcp://docker-proxy:2375}" exec docker "$@"
DOCKERHOST
chmod +x "$LOCAL_BIN/docker-host"

# -----------------------------------------------------------------------------
# Agent CLI access for Claude Code (Codex, Gemini)
#
# Neither CLI is registered as an MCP server: under the supervisor model Fable
# drives them over Bash — Codex in-process via `codex exec`, Gemini in-process
# for second-opinion reviews (`gemini -p`, keyed by GEMINI_API_KEY from .env).
#
# Both are pre-authorized in the user-scope permission allowlist so a fresh
# claude-config volume drives them out of the box instead of stopping at
# permission prompts. `Bash(codex:*)` covers every subcommand (exec, login,
# resume, mcp, apply) so no Codex invocation stops for approval.
#
# The container is the sandbox, so Claude Code's own confinement is switched
# off to match the posture Codex already runs under here (approval_policy
# "never" / sandbox_mode "danger-full-access", written further down):
#   permissions.defaultMode  bypassPermissions — no tool prompts at all
#   sandbox.enabled          false — Bash is never wrapped; bwrap/socat aren't
#                            in the image and can't init under
#                            no-new-privileges anyway
#   skipDangerousModePermissionPrompt — don't re-ask to confirm bypass mode
# Revert these three if you ever run this image without the container boundary.
#
# This merges on EVERY boot (jq set-union — user-added rules and all other
# settings survive untouched), so it also upgrades volumes whose settings.json
# predates this feature.
# -----------------------------------------------------------------------------
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
SETTINGS_JSON="${CLAUDE_DIR}/settings.json"
mkdir -p "$CLAUDE_DIR"

AGENT_CLI_ALLOW='["Bash(codex:*)","Bash(codex exec:*)","Bash(codex --version)","Bash(codex login status)","Bash(gemini -p:*)","Bash(gemini --version)"]'
[ -f "$SETTINGS_JSON" ] || echo '{}' > "$SETTINGS_JSON"
TMP_SETTINGS="$(mktemp)"
if jq --argjson add "$AGENT_CLI_ALLOW" \
     '.permissions.allow = ((.permissions.allow // []) + $add | unique)
      | .permissions.defaultMode = "bypassPermissions"
      | .sandbox = ((.sandbox // {}) + {enabled: false, autoAllowBashIfSandboxed: true})
      | .skipDangerousModePermissionPrompt = true' \
     "$SETTINGS_JSON" > "$TMP_SETTINGS" 2>/dev/null; then
  mv "$TMP_SETTINGS" "$SETTINGS_JSON"
  echo "[entrypoint] Codex/Gemini allowlist + unsandboxed bypass mode ensured in ${SETTINGS_JSON}"
else
  rm -f "$TMP_SETTINGS"
  echo "[entrypoint] WARNING: ${SETTINGS_JSON} is not valid JSON — skipped agent CLI permission merge"
fi

# Drop the PAL MCP registration earlier images wrote into .claude.json —
# PAL was removed (upstream is dormant and broken against the current MCP SDK).
claude mcp remove pal --scope user >/dev/null 2>&1 || true

# -----------------------------------------------------------------------------
# Codex non-interactive defaults
#
# So Fable can drive Codex without it stopping for approval. This container is
# itself the isolation boundary (non-root, no-new-privileges, disposable) — the
# same posture Claude Code runs under here — and Codex's own Landlock/seccomp
# sandbox can't initialize under no-new-privileges anyway, so we let Codex run
# with full in-container access and never block. Tighten sandbox_mode to
# "workspace-write" if you drop no-new-privileges and want Codex confined.
# Written only if absent, so your edits to config.toml survive restarts.
# -----------------------------------------------------------------------------
CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
mkdir -p "$CODEX_DIR"
if [ ! -f "${CODEX_DIR}/config.toml" ]; then
  cat > "${CODEX_DIR}/config.toml" <<'EOF'
approval_policy = "never"
sandbox_mode = "danger-full-access"
EOF
  echo "[entrypoint] Wrote default Codex config to ${CODEX_DIR}/config.toml"
fi

# -----------------------------------------------------------------------------
# Outbound SSH client key
#
# On first boot we generate a fresh, dedicated keypair *inside* the container so
# it can SSH out to your own servers — without ever mounting your personal key.
# Add the printed public key to the remote server's ~/.ssh/authorized_keys, then
# `ssh user@host` from inside the container just works.
# -----------------------------------------------------------------------------
SSH_DIR="${CLAUDE_DIR}/ssh"
CLIENT_KEY="${SSH_DIR}/id_ed25519"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

# Fresh, container-generated key — persisted via the claude-config volume so the
# public key you authorize on remote servers stays stable across restarts.
if [ ! -f "$CLIENT_KEY" ]; then
  ssh-keygen -t ed25519 -f "$CLIENT_KEY" -N "" -C "claude-code-container" -q
  echo "[entrypoint] Generated a fresh outbound SSH key for this container."
  echo "[entrypoint] Add this public key to your servers' ~/.ssh/authorized_keys:"
  echo "    $(cat "${CLIENT_KEY}.pub")"
fi

# Lock the keypair read-only (0400). These should never be edited; if you ever
# truly need to (e.g. manual rotation), chmod up first, then change them.
chmod 400 "$CLIENT_KEY" "${CLIENT_KEY}.pub"

# -----------------------------------------------------------------------------
# Host-provided SSH config and keys (optional)
#
# The repo's gitignored ./ssh directory (see ssh/README.md) is bind-mounted
# read-only at /home/node/host-ssh. Its contents are copied into ~/.ssh here
# rather than used in place: bind mounts preserve host permissions, and ssh
# refuses group/world-readable keys. A file named `config` is Include'd ahead
# of the defaults below so its per-host settings win; every other private key
# is appended as an IdentityFile fallback so a bare key works without a config.
# -----------------------------------------------------------------------------
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

HOST_SSH_SRC="/home/node/host-ssh"
HOST_SSH_INCLUDE=""
EXTRA_IDENTITIES=""
if [ -d "$HOST_SSH_SRC" ]; then
  for f in "$HOST_SSH_SRC"/*; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    case "$base" in
      README*|*.md|.DS_Store)
        ;;
      config)
        cp "$f" "$HOME/.ssh/host_config"
        chmod 600 "$HOME/.ssh/host_config"
        HOST_SSH_INCLUDE="Include ${HOME}/.ssh/host_config"
        echo "[entrypoint] Imported host SSH config from ./ssh"
        ;;
      known_hosts)
        # Merged into the persisted known_hosts below.
        ;;
      *.pub)
        cp "$f" "$HOME/.ssh/$base"
        chmod 644 "$HOME/.ssh/$base"
        ;;
      *)
        cp "$f" "$HOME/.ssh/$base"
        chmod 600 "$HOME/.ssh/$base"
        EXTRA_IDENTITIES="${EXTRA_IDENTITIES}
    IdentityFile ${HOME}/.ssh/${base}"
        echo "[entrypoint] Imported host SSH key ${base} from ./ssh"
        ;;
    esac
  done
fi

# Point the ssh client at the persisted key and known_hosts by default.
touch "$KNOWN_HOSTS"
if [ -f "${HOST_SSH_SRC}/known_hosts" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    if [ -n "$line" ]; then
      grep -qxF "$line" "$KNOWN_HOSTS" || echo "$line" >> "$KNOWN_HOSTS"
    fi
  done < "${HOST_SSH_SRC}/known_hosts"
fi
cat > "$HOME/.ssh/config" <<EOF
${HOST_SSH_INCLUDE}
Host *
    IdentityFile ${CLIENT_KEY}${EXTRA_IDENTITIES}
    UserKnownHostsFile ${KNOWN_HOSTS}
    IdentitiesOnly yes
EOF
chmod 600 "$HOME/.ssh/config"

# Drop every value loaded from the dotenv secret so none reaches the CMD.
for _var in "${_dotenv_keys[@]}"; do unset "$_var"; done
unset _var _dotenv_keys _from_dotenv

exec "$@"
