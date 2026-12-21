# Floppy

Self-hosted media and game tracker / diary (movies, TV, anime, books, comics, games, board games,
music, podcasts), a fork of Yamtrack that keeps its data model. A self-hosted Trakt replacement here.
Komodo stack **floppy** on docker-prod, compose `docker-compose/floppy/`, created by
`ops/requests/2026-12-20-floppy.sh`. Version 26.12.10, set up from the project's docs:
[deployment](https://github.com/dannyvfilms/Floppy/blob/latest/docs/deployment.md),
[integrations](https://github.com/dannyvfilms/Floppy/wiki/4.-Integrations).

## Access

- `https://floppy.$DOMAIN`. LAN and tailnet: split DNS → Traefik (records on both Technitium
  instances). Outside: the `*.$DOMAIN` tunnel wildcard behind **Cloudflare Access** (router
  `floppy-access`, so CrowdSec's Access whitelist covers it).
- Webhooks (Jellyfin, Plex, Emby) and the REST API / MCP server use Floppy's own tokens, and
  Access blocks them from outside: point them at the LAN name, never add forward auth.
- **Accounts:** Floppy's own auth. `REGISTRATION` is `False` in the compose, so the sign-up page says
  "Sign Up Closed". The ops request makes the owner account with `manage.py shell`
  (`create_superuser`, username `owner`, a random password saved in CT 101
  `/root/floppy-initial-password`, mode 600). Signups are never opened, so no other account can
  appear first. Sign in, change the password, delete that file. More accounts: same `manage.py`
  route, or turn on `/admin/` (`ADMIN_ENABLED=True`) for a while.

## Layout

| Service | What | Notes |
|---|---|---|
| `floppy` | Django app (gunicorn behind its own nginx, :8000), two Celery workers + beat, all under supervisord | `/docker/floppy/db` (SQLite `db.sqlite3`), `/docker/floppy/backups` (its own daily snapshots, 02:37). Runs as `abc` (uid/gid 1000); the entrypoint fixes ownership. On `network_default` for Traefik. ~490 MiB idle, `mem_limit: 1g` |
| `floppy-redis` | Redis 8 (Celery broker/cache) | `/docker/floppy/redis` (AOF). Stack `floppy` network only |

## Imports and integrations

Settings → **Providers** → the provider → its import section (there is no separate Import page;
`/settings/providers?capability=import` lists every provider that can import). Progress and warnings:
Settings → **Activity**. Env keys go in the Komodo stack env (`example.env`), only where noted: Save,
then **Deploy**. Restart keeps the old environment. A deploy means 2-3 minutes of downtime (Floppy can
use its whole 150 s stop grace period).

- **Trakt**: upload a Trakt data export (`.zip`, not unpacked). It covers history, ratings, watchlist,
  collection and lists. Set `TMDB_API` first (a free themoviedb.org key).
  1. Request the export in the Trakt account settings and download the `.zip`.
  2. In Floppy: Providers → Trakt → import. Set **Import Mode** to **History** and **Override mode** to
     **New Items Only** (or Overwrite Existing), and wait for "Saved". Despite its name, History imports
     everything in the zip. Watchlist and Collection are refused for the zip: "supports only the 'new'
     and 'overwrite' modes".
  3. **Select Export File**: the upload starts as soon as the file is picked. Importing lists replaces
     lists imported from Trakt before.
  - Importing by username (public profile) or by connecting the account (private profile) both need
    `TRAKT_API` / `TRAKT_API_SECRET` from a Trakt API app, and Floppy's import page says Trakt now
    requires VIP to register new ones.
- **Jellyfin**: webhook plugin → Floppy (`Play`/`Stop`), and a one-time Playback Reporting TSV upload
  for history.
- **Steam**: `STEAM_API_KEY` plus the SteamID64 in the UI; the Steam profile's game details must be
  public.
- **Games metadata**: `IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET` (a Twitch developer app).
- **HowLongToBeat, Playnite**: CSV uploads (Playnite: a library CSV, not its backup zip). Not tried here.
- **Music**: Floppy takes ListenBrainz-style scrobbles at `/apis/listenbrainz/` with a token from
  Settings → Access & Tokens, so any ListenBrainz client with a custom URL can scrobble to it.
- Others the project supports: Plex, Emby, Simkl, Last.fm, AniList, MyAnimeList, Letterboxd,
  IMDb, Goodreads, Audiobookshelf, Pocket Casts (wiki page above).

## Backups and upgrades

- `/docker/floppy` is on the shared `/docker` disk: vzdump/PBS and off-site backups cover it.
- Pre-deploy backup (`scripts/pre-deploy-backup.sh floppy`): stops Floppy and tars
  `/docker/floppy/db` before every deploy.
- `FLOPPY_SECRET` also encrypts saved integration credentials: rotating it breaks every connected
  integration. It lives only in the Komodo stack env (and so in Komodo's backups).
- Renovate: Floppy gets its own PR (label `review`). Single maintainer, migrations may not be
  reversible: read every release's notes in between. Redis is in the weekly batch.
- Restore: stop the stack, `tar xzf <backup>/floppy-db.tar.gz -C /docker/floppy/db`, start it; then
  `docker exec floppy python manage.py invalidate_sync_contexts --all-users` (the docs' step after a
  database restore).
