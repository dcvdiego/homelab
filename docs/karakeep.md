# Karakeep

The "later pile" of the productivity system ([productivity.md](productivity.md)): open tabs, saved
Reddit posts, YouTube Watch Later and links sent to the Zulip bot all land here instead of piling up
where they were found. Komodo stack **karakeep** on docker-prod, compose `docker-compose/karakeep/`,
created by `ops/requests/2026-12-05-karakeep.sh`. Version 0.35.0, set up from the official docs:
[Docker install](https://docs.karakeep.app/installation/docker),
[environment variables](https://docs.karakeep.app/configuration/environment-variables),
[security considerations](https://docs.karakeep.app/administration/security-considerations).

## Access

- `https://karakeep.$DOMAIN`. LAN and tailnet: split DNS → Traefik (records on both Technitium
  instances; docker-prod's were added by hand on 2026-12-05, since the ops requests' token for it
  is rejected until `TECHNITIUM_PROD_TOKEN` is renewed). Outside: the `*.$DOMAIN` tunnel
  wildcard behind **Cloudflare Access** (router `karakeep-access`, so CrowdSec's Access whitelist
  covers it).
- The phone app and browser extension use the API, which Access blocks: use them on LAN or with
  Tailscale on. A bypass policy would expose the crawler (below) to the internet: don't add one.
- **Accounts:** Karakeep's own auth. The first account to sign up becomes the admin, and Karakeep has
  no "first user only" mode, so signups are **closed by default** (`KARAKEEP_DISABLE_SIGNUPS`, true
  unless the stack env says otherwise). The ops request deployed with them closed, then opened them
  only to create the owner account, with Karakeep taken out of Traefik meanwhile (`KARAKEEP_TRAEFIK=false`,
  so unreachable from the LAN/tailnet; the signup ran inside the container) (email = the Zulip admin
  email, password in CT 101 `/root/karakeep-initial-password`), and closed them again; if anything
  fails while they're open, it closes them on the way out. Once closed, it signs in as the owner and
  lists the accounts: any other one (registered during the window) is reported, to delete in
  Admin → Users. If it failed before the account existed,
  re-running it picks up there (CT 101 `/docker/karakeep/.owner-pending` marks the unfinished step).
  Sign in, change the name and password, then delete that file. If the request reports another
  account signed up first, that account is an admin and yours isn't, so start over (Karakeep is
  brand new and holds nothing yet): Komodo → karakeep → Stop, then in CT 101
  `rm -rf /docker/karakeep/data/* /docker/karakeep/meilisearch/*`, then re-run the request. It sees a
  Karakeep with no database and creates your account again. More accounts: Admin → Users → create user (works with signups closed).

## Layout

| Service | What | Notes |
|---|---|---|
| `web` (`karakeep-web`) | app, API and background workers, :3000 | `/docker/karakeep/data` (SQLite `db.db`, assets). On `network_default` for Traefik and Ollama |
| `chrome` (`karakeep-chrome`) | headless Chrome the crawler drives | Karakeep's own image (`:release`, digest-pinned). Stack network only |
| `meilisearch` (`karakeep-meilisearch`) | full-text search index | `/docker/karakeep/meilisearch`. Rebuildable from the DB (Admin → Background jobs → reindex). Stack network only |

**Tagging is local:** Ollama (open-webui stack) with `gemma3:4b` on CPU, one job at a time and a
10-minute timeout. Bookmarks never reach a cloud model, so the data rules in productivity.md hold
without a ZDR check. Expect a minute or so per bookmark; a big import is tagged over hours. Summaries
and embeddings (semantic search) are off.

**Crawler:** it fetches whatever URL a user saves, from this network. Karakeep blocks private
addresses for its own requests, but Chrome's DNS, the full-page archiver (`monolith`) and `yt-dlp` are
not fully covered (security docs). So: trusted accounts only, automatic full-page archives and video
downloads off. Screenshots and the readable text are kept.

## Getting things in

| Source | How |
|---|---|
| Phone | Karakeep app (share sheet), on LAN/tailnet |
| Browser | Karakeep extension (one tab); for many tabs, export them (OneTab, Tab Session Manager, or bookmark all tabs and export HTML) and import |
| Zulip | DM the capture bot a link on its own (Windmill `f/productivity/zulip_capture`) |
| Reddit, from now on | **Share → Karakeep instead of Save.** There's no automatic sync: Reddit ended RSS (private "saved" feeds included) on 2026-11-17 and is closing public API access, so tools like karakeep-sync have nothing to read |
| Reddit, backlog | reddit.com/settings/data-request (the GDPR export, takes days) → `saved_posts.csv` → `scripts/karakeep-import.py --list "Reddit saved"` |
| YouTube Watch Later | No API (YouTube removed it). Google Takeout → YouTube → playlists → `Watch later-videos.csv` → `scripts/karakeep-import.py --list "Watch Later"`. From then on, share videos to Karakeep instead of Watch Later |
| Anything else | `scripts/karakeep-import.py` reads bookmark HTML, CSV and plain text (dry run by default; Karakeep de-duplicates, so re-runs are safe) |

API key for the importer and the Zulip bot: Karakeep → Settings → API Keys. On your machine put it in
`~/.config/karakeep/env` (`KARAKEEP_URL=…`, `KARAKEEP_API_KEY=…`, mode 600); for Windmill, in the
secret variable `f/productivity/karakeep_api_key`.

## Backups and upgrades

- `/docker/karakeep` is on the shared `/docker` disk: vzdump/PBS and off-site with the rest.
- Pre-deploy backup (`scripts/pre-deploy-backup.sh karakeep`): stops `karakeep-web` and tars
  `/docker/karakeep/data`. Migrations run at startup with no downgrade, so that copy is the way back.
- Renovate: Karakeep gets its own PR (label `review`); Chrome and Meilisearch follow the release's
  `docker/docker-compose.yml` (`scripts/upstream-compose.py`). A Meilisearch version change needs the
  one-time [index upgrade](https://docs.karakeep.app/administration/meilisearch-upgrade).
