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
- Webhooks (Jellyfin, Plex, Emby, Seerr) and the REST API / MCP server use Floppy's own tokens, and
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

Settings → Providers / Import in the UI. Env keys (Komodo stack env, `example.env`) only where noted.

- **Trakt** (movies, TV with seasons and episodes, ratings and statuses; watchlist → *Planning*).
  Matching uses TMDB IDs, so set `TMDB_API` first (a free themoviedb.org key).
  - Public profile: Import → Trakt, enter the username, mode `new` (skip items already there) or
    `overwrite`. No OAuth. A private profile can be made public just for the import.
  - Private profile or scheduled sync: create an app at trakt.tv/oauth/applications with the
    redirect URI Floppy shows in its import dialog, put its id/secret in `TRAKT_API` /
    `TRAKT_API_SECRET`, redeploy, then connect from the import dialog.
- **Jellyfin**: webhook plugin → Floppy (`Play`/`Stop`), and a one-time Playback Reporting TSV upload
  for history.
- **Steam**: `STEAM_API_KEY` plus the SteamID64 in the UI; the Steam profile's game details must be
  public.
- **Games metadata**: `IGDB_CLIENT_ID`/`IGDB_CLIENT_SECRET` (a Twitch developer app).
- **Music**: Floppy takes ListenBrainz-style scrobbles at `/apis/listenbrainz/` with a token from
  Settings → Access & Tokens, so any ListenBrainz client with a custom URL can scrobble to it.
- Others the project supports: Plex, Emby, Seerr, Simkl, Last.fm, AniList, MyAnimeList, Letterboxd,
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
