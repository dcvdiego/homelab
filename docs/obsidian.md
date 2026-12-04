Trying to get obsidian to work not only by syncing the notes themselves, but also have some integration with git and configuration as well. Meaning I can write the documentation for my homelab using it.

Obsidian will be installed with both LiveSync and Git, Vim motions are also available and will be used.

I will be testing a push now, after having to enable personal access tokens to be able to push using my work laptop CLI rather than GitHub desktop.

## Obsidian config
The vault layout and the rules agents follow are in the vault itself (`AGENTS.md`, `Home.md`); how
it fits with Vikunja, Zulip and the rest is in [productivity.md](productivity.md).

- **Sync:** LiveSync only, on every device. No Obsidian Git plugin anywhere.
- **Server copy (phase 3):** a headless LiveSync client on the server (candidates:
  `ghcr.io/vrtmrz/livesync-cli`, `obsidian-livesync-headless`; untested) keeps a plain-Markdown
  copy of the vault, and a scheduled job commits it to a private Forgejo repo `diego/vault`. That
  gives agents files to read, and history/undo for anything they write. If LiveSync end-to-end
  encryption is on, that client needs the passphrase as a server-side secret.
- **Why Forgejo, not GitHub:** the vault holds health/money/ID notes; it stays on own hardware and
  in the rustic off-site backups, and `homelabsito` already has access there.
- Settings: new notes → `00 Inbox`, templates → `System/Templates`, daily notes →
  `Calendar/Daily` with template `System/Templates/daily`, Bases core plugin on (for
  `Efforts/Efforts.base`), Vim mode on.
## CouchDB (LiveSync server)
Stack `docker-compose/notes`, container `obsidian-livesync` on docker-prod, `https://notesdb.$DOMAIN`.

Settings live in `/docker/obsidian/livesync/etc/livesync.ini`, mounted as `/opt/couchdb/etc/local.d`
(owned by 1000:1000; the image also writes `docker.ini` there with the admin hash). The values match
upstream `utils/couchdb/provision.ts`: single node, `require_valid_user`, CORS enabled with origins
`app://obsidian.md,capacitor://localhost,http://localhost` and credentials, 4 GiB request and 50 MB
document limits.

Previously only `local.ini` was mounted, so settings applied through the `_config` API or the init
script were written to the container's own `local.d` and were lost when the container was recreated.
Sync then fails with "native fetch API failed, check CORS". Check with:
`curl -si -X OPTIONS https://notesdb.$DOMAIN/ -H 'Origin: app://obsidian.md' -H 'Access-Control-Request-Method: GET'`:
it must return 200 with `access-control-allow-origin: app://obsidian.md`.
