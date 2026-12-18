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
(lean bundle ~110 GB; full-bundle extras commented out at the bottom).

```bash
# on docker-prod (or tower: same /data), as a user that can write /data; long, so run it in tmux.
# get-zim.sh and zims.txt from a checkout of this repo, or copy the two files over.
sudo install -d -o diego -g diego /data/kiwix
./get-zim.sh -f zims.txt
# one-off
get-zim.sh wikipedia/wikipedia_en_all_maxi
# updates: re-run with --prune (skips names already current, deletes superseded dates)
get-zim.sh --prune -f zims.txt
```

Names are `<dir>/<filename without _YYYY-MM.zim>` from https://download.kiwix.org/zim/. Pick one
Wikipedia flavour per language (maxi = images, nopic = text ~40% of the size, mini = intro only).

## Setup (once)

1. `/data/kiwix` + first downloads (above). Something small first (e.g. `wikivoyage/wikivoyage_en_all_maxi`)
   to check the stack before the big ones.
2. Komodo: new Stack `kiwix`, repo `dcvdiego/homelab`, run directory `docker-compose/kiwix`, server
   `docker-prod`, env `DOMAIN=<the domain>`. Deploy.
3. Technitium: `kiwix.$DOMAIN` → 192.168.1.224 on both instances.
4. Backblaze exclusion (above). Optional: Uptime Kuma HTTP check, Homepage tile.

## Undo

Stop/delete the Komodo stack, `rm -r /data/kiwix`, remove the DNS records.
