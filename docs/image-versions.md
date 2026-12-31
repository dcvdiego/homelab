# Image versions

Every image follows **its own project's docs** on which tag to run and how to upgrade. Those rules are
written down here once per image, and from then on they're enforced by config instead of memory:

| Layer | What it does |
|---|---|
| Compose files | Every image is pinned as `tag@sha256:digest`: the exact version, and a digest a re-pushed tag can't change. |
| `renovate.json` | Renovate opens the update PRs, with release notes, on Saturdays (3-day minimum release age, only where the registry gives a release date: Docker Hub does, GHCR and Codeberg don't, so check the date of those yourself). Non-critical minor/patch/digest updates come as one weekly batch PR; critical or breaking-prone images get one PR per update (label `review`); majors get `breaking` and are only opened once ticked on the dashboard issue. Images that answer the internet without Cloudflare Access (label `exposed`, list in `renovate.json`) get their own minor/patch/digest PRs on any day, outside the PR limit. Per-image notes from this page are added to the PR body. |
| `scripts/image-policy.json` | What Renovate can't express: companion images that must match the app's upstream compose, and images that may not skip a release line. |
| `cmd/upstream-compose` | On a Renovate PR for Immich, authentik or Zulip, CI rewrites the companion images to the ones in the project's compose file for the new version (`--fix`), and every Monday it reports drift as an issue. |
| `cmd/check-images` | CI on every PR: fails if an image isn't pinned, uses a moving tag, has no row below, has no Renovate rule, has no release-notes source, or (for sequential images) skips a release line. |
| PR-Agent | On Renovate PRs, summarises breaking changes and manual steps from the release notes in the PR body. |
| `cmd/release-notes` | Quotes each project's **official** upgrade notes for every release between what runs and the update (breaking changes, upgrade steps, deprecations, removals), as comments on the Renovate dashboard issue and on each PR that changes a version (workflow `release-notes`). Where to read them per image: `"release_notes"` in `scripts/image-policy.json`. Quotes, not summaries: the vetting is still a person's (or an agent's) job, against this repo's config. |
| Komodo pre-deploy | Critical stacks back up their data before every deploy, and the deploy stops if the backup fails ([docs/backups.md](backups.md#pre-deploy-backups)). |

## Adding or updating a stack

Every image runs the version **its own project's docs** say to run, pinned, and updated through Renovate PRs. CI (`cmd/check-images`) fails a PR that breaks any of this, so do it before opening the PR:

1. **Read the project's install and upgrade docs** (not a blog post, not memory). Note: the image the docs name (registry and repo), its tag scheme, whether it ships its own compose file with companion images (database, cache), and its upgrade rules: can versions be skipped, backups, migrations, downgrades.
2. **Companions from the project's compose**: if the project publishes a compose file per release (like Immich, authentik, Zulip), copy its companion images verbatim from the compose **for the version you pin** and add the stack under `upstream_compose` in `scripts/image-policy.json`.
3. **Pin every image as `repo:<exact version>@sha256:<digest>`**: the version the docs recommend (or the one you deploy), never `latest`/`stable`/`main` or a bare major (`:2`), and no `${VARS}` in `image:` (Renovate can't read them). Companions keep the upstream tag (`postgres:16-alpine@sha256:…`). Get the digest without pulling:
   ```bash
   go run ./cmd/image-digest <repo> <tag>
   ```
4. **Add a row to the table below** for each new image: stacks, kind (`review` / `batch` / `sequential` / `companion` / `db`), what the docs say, and the link you read.
5. **Classify it in `renovate.json`**: add it to the weekly-batch or the review rule; add a `versioning` rule if its tags aren't plain semver (linuxserver `-lsN`, hotio `release-…`); add `prBodyNotes` with the upgrade rules and docs link if it's `review`; and add it under `sequential` in `scripts/image-policy.json` if the docs forbid skipping releases.
   **Release notes source:** add the image under `"release_notes"` in `scripts/image-policy.json` (kinds in `cmd/release-notes`). Prefer the project's own upgrade or breaking-changes page over a generic changelog. Check it with `go run ./cmd/release-notes --base origin/main` after bumping the tag locally.
6. **Back up before deploys** if it holds data that matters: add the stack to `scripts/pre-deploy-backup.sh` and to the ops request that sets Komodo's pre-deploy command ([docs/backups.md](backups.md#pre-deploy-backups)).
7. Run `go run ./cmd/check-images` and `go run ./cmd/upstream-compose` locally; both must pass.

### Updating an image by hand

Same rules: read the release notes of every version in between, follow the docs' upgrade path (never skip a release line where the docs say so), keep companions matching the upstream compose for the new version, and update the row below if the rule changed.

### Reviewing (vetting) a Renovate PR or dashboard entry

The `release-notes` workflow comments the official upgrade notes of every release in between (also on the dashboard issue, before a PR exists); the PR body has the image's rule; PR-Agent summarises. Check each quoted change **against this repo**: the compose file, its env names in `example.env`, Traefik labels (ports), volumes, and the docs row. Say per update: safe / needs a change in the same PR (and make it) / needs a manual step (write it down) / wait. Merging deploys it (after deployment approval); the pre-deploy backup runs first for critical stacks.

## Rules

Kinds:
- **review**: own PR per update; read the release notes (and the notes Renovate adds) before merging.
- **batch**: minor/patch/digest updates in the weekly batch PR; majors get their own PR.
- **sequential**: review, and CI fails a PR that skips a release line.
- **companion**: the image and tag come from the app's upstream compose for the version we run; Renovate only refreshes the digest (or nothing, if upstream pins the digest).
- **db**: batch for minor/patch; Renovate never offers a major (a dump and restore, done by hand).
- **off**: no updates.

| Image | Stacks | Kind | What the project's docs say | Source |
|---|---|---|---|---|
| `ghcr.io/immich-app/immich-server` | photos | review | Pin a version (`IMMICH_VERSION`), read release notes for breaking changes; breaking changes only in majors; upgrade mobile apps before a major. Server and ML on the same version. | [upgrading](https://docs.immich.app/install/upgrading/) |
| `ghcr.io/immich-app/immich-machine-learning` | photos | review | Same version as immich-server (grouped PR). | [upgrading](https://docs.immich.app/install/upgrading/) |
| `ghcr.io/immich-app/postgres` | photos | companion | Use the image (with digest) from the release's `docker-compose.yml`. | [release compose](https://github.com/immich-app/immich/releases) |
| `docker.io/redis` | photos | companion | Immich ≥ 2.x composes use `valkey/valkey:9@sha256:…` instead (see catch-up). | [release compose](https://github.com/immich-app/immich/releases) |
| `ghcr.io/goauthentik/server` | security | sequential | Never skip a release line (each `YYYY.M`); back up the DB first; no downgrades; outposts on the same version. 2025.10 removed Redis. | [upgrade](https://docs.goauthentik.io/install-config/upgrade/) |
| `postgres` | security, nextcloud, recipes, windmill, tfstate, paperless | companion (security, windmill, paperless) / db | authentik: the tag in its compose (`16-alpine`). Windmill and Paperless-ngx: the tag in their release compose (`18`). tfstate (Terraform's state backend): our own choice, `18.x-alpine`, minors through Renovate. Others: Postgres majors need dump/restore. | [authentik compose](https://github.com/goauthentik/authentik/blob/main/lifecycle/container/compose.yml), [windmill: upgrade to 18](https://www.windmill.dev/docs/advanced/self_host/postgres_18_upgrade), [paperless db upgrades](https://docs.paperless-ngx.com/administration/#database-upgrades) |
| `redis` | security, zulip, nextcloud, floppy | companion (security, zulip) / batch | authentik and Zulip: the tag in their compose (`alpine`). Nextcloud: a cache, any supported version. Floppy: its deployment docs use `redis:8-alpine` (Celery broker/cache), pinned to the exact `8.12.2-alpine` behind it. | [docker-zulip compose](https://github.com/zulip/docker-zulip/blob/main/compose.yaml) |
| `vaultwarden/server` | security | review | Examples use `latest`; release notes flag client/config changes, so pin and read them. Back up `/data` first. | [wiki](https://github.com/dani-garcia/vaultwarden/wiki/Using-Docker-Compose) |
| `ghcr.io/home-assistant/home-assistant` | haos | review | Docs use `stable`; monthly releases each have backward-incompatible changes, so pin `YYYY.M.x` and read them. | [install](https://www.home-assistant.io/installation/linux#docker-compose), [release notes](https://www.home-assistant.io/blog/categories/release-notes/) |
| `eclipse-mosquitto` | haos | review | Major tag `2` in docs; pinned exact (`2.x.y-alpine`) because the haos stack is critical. | [Docker Hub](https://hub.docker.com/_/eclipse-mosquitto) |
| `ghcr.io/koenkk/zigbee2mqtt` | haos | review | Tags `latest`, `X.Y.Z`; check the changelog for breaking changes. | [docker](https://www.zigbee2mqtt.io/guide/installation/02_docker.html) |
| `openthread/border-router` | haos | review | Docs use `latest`; monthly `vYYYY.MM.x` release tags exist and are what Renovate follows. | [docker guide](https://openthread.io/guides/border-router/docker) |
| `ghcr.io/matter-js/matterjs-server` | haos | review | `stable` in the docs; versions `X.Y.Z` published. | [README](https://github.com/matter-js/matterjs-server) |
| `ghcr.io/riddix/home-assistant-matter-hub` | matter-hub | review | `latest` = stable channel; some releases need devices re-paired. | [README](https://github.com/RiDDiX/home-assistant-matter-hub) |
| `ghcr.io/blakeblackshear/frigate` | frigate | review | Pin the version tag, read release notes for config changes, back up `/config` (config.yml, frigate.db) first. | [updating](https://docs.frigate.video/frigate/updating) |
| `nextcloud` | nextcloud | sequential | One major version at a time (30 → 31 → …). | [docker README](https://github.com/nextcloud/docker#update-to-a-newer-version), [release schedule](https://github.com/nextcloud/server/wiki/Maintenance-and-Release-Schedule) |
| `collabora/code` | nextcloud | batch | Versioned tags `YY.MM.x.y.z`. | [Docker Hub](https://hub.docker.com/r/collabora/code) |
| `ghcr.io/zulip/zulip-server` | zulip | review | Pin the image tag; read the upgrade notes for every version in between; companions from docker-zulip's compose. From 12.x the container refuses to start if an old variable name is set (e.g. `QUEUE_WORKERS_MULTIPROCESS`, now `CONFIG_application_server__queue_workers_multiprocess`): on a major, check `entrypoint.sh` for renamed ones. | [docker-zulip](https://github.com/zulip/docker-zulip) |
| `zulip/zulip-postgresql` | zulip | companion | The tag in docker-zulip's compose (`14`). | [compose](https://github.com/zulip/docker-zulip/blob/main/compose.yaml) |
| `memcached` | zulip | companion | The tag in docker-zulip's compose (`alpine`). | [compose](https://github.com/zulip/docker-zulip/blob/main/compose.yaml) |
| `rabbitmq` | zulip | companion | The tag in docker-zulip's compose (`4.2`). | [compose](https://github.com/zulip/docker-zulip/blob/main/compose.yaml) |
| `vabene1111/recipes` | recipes | review | Use `X.Y.Z` for stability; migrations can't be undone (no downgrade). | [docker](https://docs.tandoor.dev/install/docker/) |
| `ghcr.io/open-webui/open-webui` | open-webui | review | Pin `vX.Y.Z` (never `:main`), read release notes, back up before every update. | [updating](https://docs.openwebui.com/getting-started/updating) |
| `ollama/ollama` | open-webui | batch | Versioned tags. | [Docker Hub](https://hub.docker.com/r/ollama/ollama) |
| `vikunja/vikunja` | notes | review | Examples untagged; changelog lists breaking changes. | [docker example](https://vikunja.io/docs/full-docker-example/), [changelog](https://vikunja.io/changelog) |
| `mariadb` | notes | db | Vikunja's example uses `mariadb:10`; 10.11 is the LTS line. | [docker example](https://vikunja.io/docs/full-docker-example/) |
| `couchdb` | notes | db | Obsidian LiveSync needs CouchDB 3.x. Public, so its updates come as their own PR, not in the batch. | [Docker Hub](https://hub.docker.com/_/couchdb) |
| `technitium/dns-server` | network | review | Docs show `latest`; versioned tags published. DNS for the LAN: read the changelog. | [Docker Hub](https://hub.docker.com/r/technitium/dns-server) |
| `cloudflare/cloudflared` | network | review | Calendar-versioned tags; keep within Cloudflare's supported window (about a year). | [Docker Hub](https://hub.docker.com/r/cloudflare/cloudflared) |
| `traefik` | traefik | review | Exact `vX.Y.Z`; read the migration guide for minors. | [migration](https://doc.traefik.io/traefik/migration/v3/) |
| `tecnativa/docker-socket-proxy` | traefik | batch | Versioned tags. | [README](https://github.com/Tecnativa/docker-socket-proxy) |
| `crowdsecurity/crowdsec` | crowdsec | review | Versioned tags. In the public path, so its updates come as their own PR, not in the batch. | [Docker Hub](https://hub.docker.com/r/crowdsecurity/crowdsec) |
| `binwiederhier/ntfy` | ntfy | batch | Versioned tags. | [install](https://docs.ntfy.sh/install/) |
| `ghcr.io/kiwix/kiwix-serve` | kiwix | batch | Versioned tags (kiwix-tools releases; `-N` suffixes are image rebuilds). Stateless, ZIMs read-only. | [docker README](https://github.com/kiwix/kiwix-tools/blob/main/docker/README.md) |
| `devture/exim-relay` | smtp-relay | batch | Versioned tags `X.Y-rN-N`. | [Docker Hub](https://hub.docker.com/r/devture/exim-relay) |
| `grafana/grafana-oss` | monitoring | batch | Versioned tags. | [docker](https://grafana.com/docs/grafana/latest/setup-grafana/installation/docker/) |
| `prom/prometheus` | monitoring | batch | Versioned tags. | [install](https://prometheus.io/docs/prometheus/latest/installation/) |
| `grafana/loki` | monitoring | batch | Versioned tags; read upgrade notes on majors. | [upgrade](https://grafana.com/docs/loki/latest/setup/upgrade/) |
| `grafana/alloy` | monitoring | batch | Versioned tags. | [docker](https://grafana.com/docs/alloy/latest/set-up/install/docker/) |
| `hashicorp/terraform` | tfstate (drift) | batch | Versioned tags (`X.Y.Z`); the official image is Alpine + git. Keep it at or above the Terraform you run from WSL: an older binary refuses state written by a newer one (the drift check then alerts "check failed"). | [docker](https://hub.docker.com/r/hashicorp/terraform), [releases](https://github.com/hashicorp/terraform/releases) |
| `prompve/prometheus-pve-exporter` | monitoring | batch | Versioned tags `X.Y.Z`. | [README](https://github.com/prometheus-pve/prometheus-pve-exporter) |
| `ghcr.io/druggeri/nut_exporter` | monitoring | batch | Versioned tags `X.Y.Z` on ghcr.io; pinned exact. | [README](https://github.com/DRuggeri/nut_exporter) |
| `grafana/mcp-grafana` | agents box (`ops/agents/mcp-grafana`) | batch | Versioned tags `X.Y.Z` (also `-alpine`); docs use `latest`, pinned exact. Releases are frequent. | [README](https://github.com/grafana/mcp-grafana) |
| `louislam/uptime-kuma` | monitoring | batch | Major tag `2` in docs; pinned exact. | [README](https://github.com/louislam/uptime-kuma) |
| `bugattiguy527/termix` | dev | batch | Tags `X.Y.Z` (older `release-X.Y.Z`). | [README](https://github.com/Termix-SSH/Termix) |
| `ghcr.io/moghtech/komodo-core` | komodo | review | Upstream compose uses major tag `2`; Core and Periphery on the same version (grouped PR). Not a Komodo stack: deploy by hand (below). | [setup](https://komo.do/docs/setup/mongo) |
| `ghcr.io/moghtech/komodo-periphery` | komodo-periphery | review | As komodo-core. | [setup](https://komo.do/docs/setup/connect-servers) |
| `mongo` | komodo | sequential | Komodo's compose runs untagged `mongo`; MongoDB upgrades one major at a time, setting featureCompatibilityVersion after each. | [release notes](https://www.mongodb.com/docs/manual/release-notes/) |
| `ghcr.io/nikosch86/docker-proxmox-backup-server` | pbs (pbs-pc) | review | Versioned tags `vX.Y.Z-<pbs version>`; it's a backup server. | [README](https://github.com/nikosch86/docker-proxmox-backup-server) |
| `ghcr.io/actions/actions-runner` | ops (Dockerfile) | batch | Versioned tags; the runner self-updates too. | [releases](https://github.com/actions/runner/releases) |
| `codeberg.org/forgejo/forgejo` | forgejo | review | Pin the exact release (`X.Y.Z-rootless`; the docs' `17` tag moves). Majors need a backup and manual checks (`forgejo doctor check --all`); downgrades refuse to start, restore the backup instead. LTS is the Q1 release; stable lines get 3 months. | [docker install](https://forgejo.org/docs/latest/admin/installation/docker/), [upgrade](https://forgejo.org/docs/latest/admin/upgrade/) |
| `data.forgejo.org/forgejo/runner` | forgejo (Dockerfile) | batch | Versioned tags (docs example `:13`); pinned exact. Host executor, no Docker socket. | [runner install](https://forgejo.org/docs/latest/admin/actions/installation/docker/) |
| `ghcr.io/windmill-labs/windmill` | windmill | review | Docs' compose uses `main` via `WM_IMAGE`; releases are tagged `X.Y.Z` (often daily), pinned exact. Update = pull + up; DB migrations run on their own at startup. No documented downgrade: back up first (`pg_dumpall` of the whole cluster, Komodo pre-deploy does). Server and workers share the image; postgres from the release's compose. | [self-host](https://www.windmill.dev/docs/advanced/self_host), [release compose](https://github.com/windmill-labs/windmill/blob/main/docker-compose.yml) |
| `ghcr.io/windmill-labs/windmill-extra` | windmill | review | Upstream compose runs `:latest`; it is released with the same `X.Y.Z` as the server (same digest as `latest` at 1.884.1), so pinned to the server's version (grouped PR). | [self-host](https://www.windmill.dev/docs/advanced/self_host) |
| `ghcr.io/karakeep-app/karakeep` | karakeep | review | Docs' compose uses `KARAKEEP_VERSION=release`; they say to pin a version to control upgrades (`X.Y.Z` tags). DB migrations run at startup, no downgrade: back up `/data` first (Komodo pre-deploy does). Read the release notes for config changes. | [docker install](https://docs.karakeep.app/installation/docker), [releases](https://github.com/karakeep-app/karakeep/releases) |
| `ghcr.io/karakeep-app/karakeep-chrome` | karakeep | companion (review) | Karakeep's own Chrome image; its compose uses `:release`, so we run that tag. `:release` moves with Karakeep releases, so a digest update is a new version: it comes in the reviewed **Karakeep** group PR, never the weekly batch. Replaces `alpine-chrome` (migration guide). | [chrome image migration](https://docs.karakeep.app/administration/chrome-image-migration) |
| `getmeili/meilisearch` | karakeep | companion | The tag in Karakeep's compose for the version we run (`v1.55.0` at 0.35.0). A Meilisearch version change needs a one-time index upgrade (Karakeep's Meilisearch upgrade guide), so it only moves with Karakeep's compose. | [meilisearch upgrade](https://docs.karakeep.app/administration/meilisearch-upgrade) |
| `ghcr.io/dannyvfilms/floppy` | floppy | review | Docs' compose uses `latest` (`latest-bundled` embeds Postgres/Valkey; not used); versioned calver tags `YY.MM.DD` are published. Single maintainer; migrations run at startup and may not be reversible: back up `/floppy/db` first (Komodo pre-deploy does). | [deployment](https://github.com/dannyvfilms/Floppy/blob/latest/docs/deployment.md), [releases](https://github.com/dannyvfilms/Floppy/releases) |
| `ghcr.io/atuinsh/atuin` | atuin | review | Docs: run a tagged release (`X.Y.Z`), never `main` or `latest`; upgrades usually need no manual steps, but some may, so read the release notes. Back up `/config` first (Komodo pre-deploy does). | [docker](https://docs.atuin.sh/latest/self-hosting/docker/), [releases](https://github.com/atuinsh/atuin/releases) |
| `ghcr.io/renovatebot/renovate` | renovate | batch | Semver tags; docs run the default (not `-full`) image, which installs tools at runtime. Minors and patches weekly; majors as their own PR. | [running Renovate](https://docs.renovatebot.com/getting-started/running/) |
| `pragent/pr-agent` | pr-agent | batch | Tags `X.Y.Z-<target>`; this stack runs the `-gitea_app` target (Forgejo 17 needs 0.49.0+). Keep its settings in step with `.github/workflows/pr-agent.yml`. Stateless. | [Gitea install](https://docs.pr-agent.ai/installation/gitea/) |
| `alpine` | pre-deploy backups (`scripts/pre-deploy-backup.sh`) | batch | Helper for tar; any current release. | [Docker Hub](https://hub.docker.com/_/alpine) |
| `oven/bun` | open-webui (llm-wake) | batch | Exact `X.Y.Z-alpine` tag; runs `wake-proxy.ts` directly, no packages or build. | [Docker Hub](https://hub.docker.com/r/oven/bun) |
| `ghcr.io/rustic-rs/rustic` | offsite-backup (Dockerfile, binary copied into the rclone image) | review | Pin `vX.Y.Z` (the image is `FROM scratch`, just `/rustic`). 0.x: minor releases carry breaking changes (prune/chunker/options in 0.12), listed per version on the breaking-changes page; read it and check `docker-compose/offsite-backup/rustic/rustic.toml` against it. Repository format stays compatible with restic. | [installation](https://rustic.cli.rs/docs/installation.html), [breaking changes](https://rustic.cli.rs/docs/breaking_changes.html) |
| `rclone/rclone` | offsite-backup (Dockerfile) | batch | Official image, semver tags `X.Y.Z` (docs show `latest`); pinned exact. Config and remotes are backward compatible; read the changelog for backend changes (Drive, OneDrive). | [install: Docker](https://rclone.org/install/#docker), [changelog](https://rclone.org/changelog/) |
| `ghcr.io/paperless-ngx/paperless-ngx` | paperless | review | Docs' compose uses `:latest`; pin exact `X.Y.Z` tags, read release notes for breaking changes, back up Postgres before upgrading (Komodo pre-deploy does). Exports are tied to the version that made them; DB migrations run at startup. | [setup](https://docs.paperless-ngx.com/setup/#docker), [releases](https://github.com/paperless-ngx/paperless-ngx/releases) |
| `valkey/valkey` | paperless | companion | The tag in Paperless-ngx's compose for the version we run (`9-alpine` at 3.6.1). Ephemeral Celery broker/cache. | [compose](https://github.com/paperless-ngx/paperless-ngx/blob/main/docker/compose/docker-compose.postgres-tika.yml) |
| `gotenberg/gotenberg` | paperless | companion | The tag in Paperless-ngx's compose for the version we run (`8.38` at 3.6.1). Stateless Office/email to PDF converter. | [compose](https://github.com/paperless-ngx/paperless-ngx/blob/main/docker/compose/docker-compose.postgres-tika.yml) |
| `apache/tika` | paperless | companion | The tag in Paperless-ngx's compose for the version we run (`3.3.1.0` at 3.6.1). Stateless Office text extractor. | [compose](https://github.com/paperless-ngx/paperless-ngx/blob/main/docker/compose/docker-compose.postgres-tika.yml) |

## Catch-up (state on 2026-10-24)

Pinned at what was running. These are behind enough that the docs' upgrade path matters; each step is
its own PR (Renovate opens most of them), merged in order:

1. **Nextcloud 30 → 35** (30 is end of life since 2025-10): 31, 32, 33, 34, 35, one at a time.
2. **authentik 2024.10.2 → 2026.8.x**: every release line in order (2024.12, 2025.2, … 2026.8). At
   2025.10 remove the `redis` service (CI flags it from the upstream compose).
3. **Immich**: first switch `redis` and `database` to the images in the v2.7.5 release compose
   (`valkey/valkey:9@…`, `postgres:14-vectorchord0.4.3…@…`), then v3 (read the v3.0.0 breaking changes,
   update the phone apps first). Then delete the `allow_drift` entries in `scripts/image-policy.json`.
4. **cloudflared 2024.10.1**: outside Cloudflare's support window; update (Renovate's first review PR).
5. **OpenThread Border Router**: pinned to the running build `sha-57d556f`. Renovate only understands the
   monthly `vYYYY.MM.x` tags, so move it to one by hand once (next haos change).

## Komodo itself

`docker-compose/komodo` and `docker-compose/komodo-periphery` aren't Komodo stacks (Komodo can't redeploy
itself), so merging their Renovate PR deploys nothing. After merging, in an attended `pve-root` session
(or an ops request), Core first, then the Periphery on each Docker host (104 = docker-tower, 101 = docker-prod):

```bash
R=https://raw.githubusercontent.com/dcvdiego/homelab/main/docker-compose
pct exec 104 -- sh -c "cd /etc/komodo/core && cp docker-compose.yml docker-compose.yml.bak && curl -fsSLo docker-compose.yml $R/komodo/docker-compose.yml && docker compose --env-file compose.env up -d"
for ct in 104 101; do pct exec $ct -- sh -c "cd /etc/komodo/periphery && cp docker-compose.yml docker-compose.yml.bak && curl -fsSLo docker-compose.yml $R/komodo-periphery/docker-compose.yml && docker compose up -d"; done
```

The files on the hosts are copies of the repo's; diff them first if anything was changed there by hand.
