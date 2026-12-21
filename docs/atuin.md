# Atuin (shell history sync)

`docker-compose/atuin` on docker-prod, `https://atuin.$DOMAIN`. One container, SQLite in
`/docker/atuin/config/atuin.db`. Clients encrypt history before upload, so the server (and its
backups) hold ciphertext only: **without the client key the history can't be recovered**.

- Reachable on the LAN and tailnet only. From outside, Cloudflare Access answers instead, which the
  client can't pass; it keeps recording locally and catches up at the next sync.
- Registration is closed. `ops/requests/2026-12-21-atuin.sh` creates the user `diego` and saves its
  password in `/root/atuin-initial-password` on CT 101.
- Pre-deploy backup: [backups.md](backups.md#pre-deploy-backups).

## First machine

1. In `~/.config/atuin/config.toml`, at the top level (above any `[section]`):
   ```toml
   sync_address = "https://atuin.<domain>"
   ```
2. `atuin login -u diego`: enter the password, and leave the key **blank** to use this machine's key.
   "could not load encryption key" means Atuin has recorded nothing here yet: open a new shell, run any
   command, and log in again.
3. `atuin sync`, then `atuin status`.
4. `atuin key`: save the output in Vaultwarden, with the password. Then delete
   `/root/atuin-initial-password` on CT 101.

## More machines

Same `sync_address`, then `atuin login -u diego` with the password **and the key from the first
machine**. A blank key here would give this machine a different key, and it couldn't read the rest.

To bring in history from before Atuin: `atuin import auto`, then `atuin sync`.

## Why SQLite, with many agents

Agents write to their own machine's local database; the server only sees one short write per sync.
Tested 2026-12-21 on 18.29.0: 20 clients recording and syncing at once lost nothing and hit no lock errors,
with sync times about the same as on Postgres 18. Never put `atuin.db`, or a client's
`~/.local/share/atuin`, on NFS/SMB.

## Users

On CT 101 (each asks for the password):

```bash
docker exec -it atuin atuin-server admin user create --email <email> <name>
docker exec -it atuin atuin-server admin user set-password --help
```
