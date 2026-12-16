# Cloudflare

Cloudflare API access from inside the container is optional. This page covers
how to declare tokens, how to use them, and — most importantly — **what a token
should be allowed to do**. The recommendations target the "average" user: an
agent that manages DNS for a handful of sites. Advanced users can grant more,
deliberately.

> As with every credential here, **the agent can read any token it can use**
> (see [SECURITY.md](SECURITY.md)). The container cannot limit what a token can
> do — only Cloudflare can. The permission policy below is the real control.

---

## 1. Declaring tokens

Declare one token per Cloudflare account in `.env`, with any label you like
(uppercased, non-alphanumerics → `_`):

```dotenv
# .env
CLOUDFLARE_API_TOKEN_EFFINA=cfat_...
CLOUDFLARE_ACCOUNT_ID_EFFINA=...
```

At boot each token is written to a private `0600` file and scrubbed from the
environment. Run a command as one account with `cf-for`, which exports
`CLOUDFLARE_API_TOKEN` / `CF_API_TOKEN` (and `CLOUDFLARE_ACCOUNT_ID` /
`CF_ACCOUNT_ID`, if set) for that command only:

```bash
cf-for --list                                  # accounts with a token
cf-for effina npx wrangler whoami
```

Tokens are read at boot — after editing `.env`, run
`docker compose up -d --force-recreate claude`.

### Verifying a token

The verify endpoint depends on the token type, which you can tell from its
prefix:

| Prefix | Type | Verify at |
|---|---|---|
| `cfat_` | Account API token | `/accounts/{account_id}/tokens/verify` |
| `cfut_` | User API token | `/user/tokens/verify` |

```bash
# Account token (cfat_) — requires CLOUDFLARE_ACCOUNT_ID_<ACCOUNT>
cf-for effina sh -c 'curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/tokens/verify"'

# User token (cfut_)
cf-for effina sh -c 'curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  https://api.cloudflare.com/client/v4/user/tokens/verify'
```

A `cfat_` token checked against `/user/tokens/verify` returns
`Invalid API Token` even when it is valid.

---

## 2. Which kind of token

**Prefer Account API tokens (`cfat_`).** They are owned by the account rather
than by your user, so they keep working if your membership changes and are
listed in one place per account. Create them at
**Manage Account → Account API Tokens** in the dashboard. Set
`CLOUDFLARE_ACCOUNT_ID_<ACCOUNT>` alongside them (needed for verification and
most account-scoped calls).

Fall back to a **User API token** (`cfut_`, created at
<https://dash.cloudflare.com/profile/api-tokens>) only for a service that
doesn't yet support account tokens.

**Never use the Global API Key.** It has full access to everything you can
touch and cannot be scoped.

---

## 3. Recommended policy — the average user

Create a **custom token** (not a template) with exactly this:

| Section | Setting | Why |
|---|---|---|
| **Permissions** | `Zone` → `DNS` → **Edit** | The actual work: create, update and delete records |
| | `Zone` → `Zone` → **Read** | Lets tools look up a zone ID by name and list zones; most tools (wrangler, certbot, external-dns) expect it alongside DNS Edit |
| **Zone Resources** | Include → **Specific zone** → *each domain the agent should touch* | The main blast-radius control: a leaked token can only affect the zones listed |
| **Client IP Address Filtering** | Off | Home/laptop IPs change, which silently breaks the token. Turn it on if you have a static egress IP |
| **TTL** | End date **30–90 days** out | Caps how long a leaked token is useful, like a PAT expiry |

No Account or User permissions are needed for DNS work.

**Trade-off:** a token scoped to specific zones does not cover domains you add
later — edit the token to add them. *Include → All zones from an account*
avoids that, at the cost of exposing every zone in the account if the token
leaks. Prefer specific zones.

**Residual risk:** even this baseline can delete or repoint **any** record in
the zones it covers. Cloudflare can't restrict a token to particular record
names or types, so zone scoping is the only limit.

---

## 4. Optional add-ons

Add these only when a task needs them, ideally to a separate token.

| Need | Permissions |
|---|---|
| Purge cache after deploys | `Zone` → `Cache Purge` → **Purge** |
| Read-only troubleshooting | `Zone` → `Analytics` → **Read**, `Zone` → `Zone Settings` → **Read** |
| Workers / Pages via wrangler | `Account` → `Workers Scripts` → **Edit**, `Account` → `Cloudflare Pages` → **Edit**, `Account` → `Account Settings` → **Read**, `Zone` → `Workers Routes` → **Edit**; Account Resources → Include → **the one account** |

Workers/Pages storage (KV, R2, D1) each have their own permission — grant only
the ones the project uses.

---

## 5. Never grant to this container

| Permission | Why |
|---|---|
| Global API Key | Full, unscoped access |
| `API Tokens` → Edit (Account or User) | Can mint new tokens with more access — defeats every other limit |
| `Zone` → `Zone` → **Edit** | Can create and delete zones; Read is enough |
| Registrar / domain transfer | Can lose you the domain |
| Billing, Account Members / Memberships edit | Costs money; grants other people access |
| SSL and Certificates, WAF / Firewall, Zone Settings, Page / Redirect / Configuration Rules → **Edit** | Can quietly disable TLS, expose your origin, or redirect traffic elsewhere |
| Zone Resources → *All zones from all accounts* | Spans every account you belong to |

Advanced users can grant any of these deliberately, ideally on a short-TTL,
single-purpose token that is revoked when the task is done.

---

## 6. On suspicion

Revoke the token in the dashboard (Account API Tokens or My Profile → API
Tokens) — every copy dies instantly — then issue a fresh one and update `.env`.
Check the zone's **Audit Log** for record changes made with it. See
[SECURITY.md](SECURITY.md) for the full incident checklist.

`.cloudflare.com` is in the [egress allowlist](egress/README.md); sites merely
proxied through Cloudflare are not.
