# Paperless-ngx

Document management system (OCR, full-text search via Tantivy, Office and email parsing via Tika +
Gotenberg) for the productivity system ([productivity.md](productivity.md)). Komodo stack
**paperless** on docker-prod, compose `docker-compose/paperless/`, created by
`ops/requests/2026-12-15-paperless.sh`. Version 3.6.1, set up from the official docs:
[Docker setup](https://docs.paperless-ngx.com/setup/#docker),
[configuration](https://docs.paperless-ngx.com/configuration/),
[administration](https://docs.paperless-ngx.com/administration/).

## Access

- `https://paperless.$DOMAIN`. LAN and tailnet: split DNS → Traefik (records on both Technitium
  instances). Outside: the `*.$DOMAIN` tunnel wildcard behind **Cloudflare Access** (router
  `paperless-access`, so CrowdSec's Access whitelist covers it).
- Mobile apps (Paperless Mobile, Swift Paperless) talk to the API, which Access blocks: use them on
  LAN or with Tailscale on.
- **Accounts:** Paperless's own auth (signups are off by default). The ops request creates the
  initial superuser `admin` with a random password saved in CT 101
  `/root/paperless-initial-password` (mode 600). Sign in, change the password (or create a regular
  daily-use account as the docs suggest), then delete that file.

## Layout

| Service | What | Notes |
|---|---|---|
| `webserver` (`paperless-webserver`) | Django app, Celery worker, consumer, :8000 | `/docker/paperless/{data,media,export,consume}` (uid/gid `1000:1000`). On `network_default` for Traefik (and Ollama if built-in AI is enabled later) |
| `db` (`paperless-db`) | PostgreSQL 18 | `/docker/paperless/db` (uid/gid `999:999`). Stack `backend` network only |
| `broker` (`paperless-broker`) | Valkey 9 | Named volume `redisdata` (ephemeral Celery queue/cache). Stack `backend` network only |
| `gotenberg` (`paperless-gotenberg`) | Office & `.eml` → PDF | Stateless, Chromium JS disabled and restricted to `file:///tmp/.*`. Stack `document-processing` (internal) network only |
| `tika` (`paperless-tika`) | Office text extraction | Stateless. Stack `document-processing` (internal) network only |

## Getting documents in

- Web UI upload or mobile app scan/share (on LAN/tailnet).
- Drop files into `/docker/paperless/consume` on docker-prod (CT 101).
- Mail rules (IMAP) can be configured in the UI under Settings → Mail.

## Backups and upgrades

- `/docker/paperless` is on the shared `/docker` disk: vzdump/PBS and off-site rustic backups cover
  documents (`media`), data, and exports.
- Nightly logical dump: `paperless-db` is included in `scripts/db-dumps.sh` (`/docker/db-dumps/`).
- Pre-deploy backup (`scripts/pre-deploy-backup.sh paperless`): runs `pg_dumpall` on `paperless-db`
  before every deploy.
- Renovate: Paperless-ngx gets its own PR (label `review`); Valkey, Postgres, Gotenberg and Tika
  follow the release's `docker/compose/docker-compose.postgres-tika.yml` (`scripts/upstream-compose.py`).
