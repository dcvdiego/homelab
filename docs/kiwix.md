# Kiwix (offline Wikipedia & co.)

[kiwix-serve](https://github.com/kiwix/kiwix-tools) serving ZIM files (offline copies of Wikipedia,
Stack Exchange, DevDocs, iFixit, …). Stack `docker-compose/kiwix`, on **docker-prod**.

## Access

- `https://kiwix.$DOMAIN`. LAN and tailnet: split DNS → Traefik (192.168.1.224). Outside: the
  `*.$DOMAIN` tunnel wildcard behind **Cloudflare Access** (router `kiwix-access`). Kiwix has no
  login of its own, so don't add an Access bypass.
- OPDS catalog for the Kiwix apps (desktop/Android/iOS can browse and read from the server):
  `https://kiwix.$DOMAIN/catalog/v2/entries` (LAN/tailnet only, Access blocks apps).

## Storage

- ZIMs in **`/data/kiwix`** (14 TB HDD shared by docker-prod/tower), mounted read-only. They are
  re-downloadable, so they are not under `/docker` and not in rustic.
- **Exclude `/data/kiwix` from the Backblaze client** (it backs up all of `/data` via CT 100's SMB
  share), or a few hundred GB of public data goes off-site.
- No library to maintain: the container rebuilds `library.xml` (in a tmpfs) from `/data/kiwix/*.zim`
  at start and every 5 min, and `--monitorLibrary` reloads it. Add or delete a `.zim` and it shows up
  or disappears within 5 min, no redeploy.

## Getting ZIMs

`docker-compose/kiwix/get-zim.sh` downloads the newest release of each name into `/data/kiwix`
(resumable, `.part` until the mirror's sha256 matches, then renamed). `zims.txt` is the curated list
(~283 GB, of which English Wikipedia maxi 127 and 12 Gutenberg subjects 105; extras commented out at the bottom).

```bash
# on docker-prod (or tower: same /data), as a user that can write /data; long, so run it in tmux.
# get-zim.sh and zims.txt from a checkout of this repo, or copy the two files over.
# First time: do Setup below first (Backblaze exclusion before any download).
./get-zim.sh -f zims.txt
# one-off
./get-zim.sh gutenberg/gutenberg_en_lcc-q
# updates: re-run with --prune (skips names already current, deletes superseded dates)
./get-zim.sh --prune -f zims.txt
```

Names are `<dir>/<filename without _YYYY-MM.zim>` from https://download.kiwix.org/zim/. Pick one
Wikipedia flavour per language (maxi = images, nopic = text ~40% of the size, mini = intro only).

## Setup (once)

1. `sudo install -d -o diego -g diego /data/kiwix`, then **exclude it in the Backblaze client before
   downloading anything** (it would start uploading the ZIMs as they arrive).
2. Download something small (e.g. `wikivoyage/wikivoyage_en_all_maxi`) to check the stack with.
3. Check that `https://kiwix.$DOMAIN` from outside (phone on mobile data, Tailscale off) lands on the
   Cloudflare Access login. The `*.$DOMAIN` Access app covers it (checked 2026-12-18, before the first
   deploy), so there is no per-host app to create.
4. Komodo: stack `kiwix` (repo `dcvdiego/homelab`, run directory `docker-compose/kiwix`, server
   `docker-prod`, env `DOMAIN`), created and deployed by `ops/requests/2026-12-20-kiwix-stack.sh`,
   which also checks the Traefik and public (Cloudflare Access) routes.
5. Technitium, on both instances: a **Primary zone** named `kiwix.$DOMAIN` with one A record →
   192.168.1.224. Not an A record in the `$DOMAIN` Forwarder zone: that sends IPv6 and Chrome clients
   out through Access ([networking.md](networking.md#split-dns-names-are-per-host-primary-zones)).
6. The full list: `./get-zim.sh -f zims.txt`. Then run a few searches and check the 4 GB memory cap
   holds: `docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}' kiwix` should print `false 0`
   (only tested with a small ZIM before the first deploy). Optional: Uptime Kuma HTTP check, Homepage tile.

## Undo

Stop/delete the Komodo stack, `rm -r /data/kiwix`, delete the `kiwix.$DOMAIN` zones in Technitium.
