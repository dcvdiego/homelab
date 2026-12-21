#!/bin/sh
# Komodo pre-deploy backup: runs before every deploy of the stacks listed below, so an upgrade (or any
# redeploy) always has a fresh copy of the data to go back to. The project docs of these apps say to
# back up before updating (docs/image-versions.md); this makes it automatic.
#
# How it runs: Komodo stack config "Pre Deploy" = `sh ../../scripts/pre-deploy-backup.sh <stack>`, set
# by ops/requests/2026-10-24-komodo-pre-deploy-backups.sh. Periphery runs it inside its container, in
# the stack's run directory, with the Docker socket. A non-zero exit stops the deploy (Komodo
# periphery: "Pre Deploy" failure returns before `compose up`), so nothing is upgraded without a backup.
#
# What it writes: /etc/komodo/pre-deploy-backups/<stack>/<YYYYmmdd-HHMMSS>/ on the Docker host (the
# path is bind-mounted into Periphery at the same place), newest 3 kept per stack. The host rootfs is in
# the vzdump/PBS jobs, so these also land in PBS.
#   - Postgres: pg_dumpall inside the DB container (its own credentials, nothing on argv), checked for
#     pg_dumpall's completion marker.
#   - MariaDB: mariadb-dump --all-databases --single-transaction inside the DB container (root password
#     from its own environment via MYSQL_PWD, not argv), checked for "-- Dump completed".
#   - Files: a throwaway alpine container tars the bind-mounted host directory read-only.
#   - Apps with live SQLite (Home Assistant, Vaultwarden, Frigate, Open WebUI) and Matter/Thread state
#     are stopped for the copy so it's consistent, then started again (also if anything fails). Compose
#     recreates them right after anyway when their image or config changed.
#
# Restore: Postgres `gzip -dc <file> | docker exec -i <container> psql -U <user> postgres`; MariaDB
# `gzip -dc <file> | docker exec -i <container> sh -c 'MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" mariadb -uroot'`; files: stop
# the service, `tar xzf <file> -C <host dir>`, start it.
# Undo: clear "Pre Deploy" on the stacks in Komodo; rm -r /etc/komodo/pre-deploy-backups.
set -eu

STACK=${1:?usage: pre-deploy-backup.sh <komodo stack name>}
ROOT=/etc/komodo/pre-deploy-backups
KEEP=3
HELPER=alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf # renovate: image
OUT=$ROOT/$STACK/$(date +%Y%m%d-%H%M%S)
STOPPED=""
COMPLETE=false

log() { echo "pre-deploy-backup[$STACK]: $*"; }

# On exit: start what we stopped; drop a partial backup so it never counts toward the $KEEP kept
on_exit() {
  for c in $STOPPED; do
    if docker start "$c" >/dev/null 2>&1; then log "started $c"; else log "WARNING: could not start $c"; fi
  done
  if [ "$COMPLETE" != true ] && [ -d "$OUT" ]; then
    rm -rf "$OUT" && log "removed incomplete $OUT"
    rmdir "$ROOT/$STACK" 2>/dev/null || true
  fi
}
trap on_exit EXIT

running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }

# stop <container>...: stop running ones (60s grace) for a consistent copy; restarted on exit
stop() {
  for c in "$@"; do
    if running "$c"; then
      docker stop -t 60 "$c" >/dev/null
      STOPPED="$STOPPED $c"
      log "stopped $c"
    fi
  done
}

# pg <container>: pg_dumpall as the container's POSTGRES_USER
pg() {
  c=$1 f="$OUT/$1.sql.gz"
  if ! running "$c"; then log "skip $c: not running (first deploy?)"; return 0; fi
  docker exec "$c" sh -c 'pg_dumpall -U "$POSTGRES_USER"' | gzip > "$f"
  if ! gzip -dc "$f" | tail -n 5 | grep -q 'PostgreSQL database cluster dump complete'; then
    log "FAIL $c: dump incomplete"; exit 1
  fi
  log "ok $c $(du -h "$f" | cut -f1)"
}

# mariadb <container>: mariadb-dump of every database as root, password from the container's env
# (MARIADB_ROOT_PASSWORD, or the older MYSQL_ROOT_PASSWORD name)
mariadb() {
  c=$1 f="$OUT/$1.sql.gz"
  if ! running "$c"; then log "skip $c: not running (first deploy?)"; return 0; fi
  docker exec "$c" sh -c 'MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-$MYSQL_ROOT_PASSWORD}" exec mariadb-dump -uroot --all-databases --single-transaction --routines --events' | gzip > "$f"
  if ! gzip -dc "$f" | tail -n 1 | grep -q '^-- Dump completed'; then
    log "FAIL $c: dump incomplete"; exit 1
  fi
  log "ok $c $(du -h "$f" | cut -f1)"
}

# files <name> <host dir> [tar --exclude patterns...]
# The host dir isn't visible inside Periphery, so a helper container reads it. --mount (unlike -v)
# fails on a missing path instead of creating it. The helper image is pulled up front, so the probe
# below can only fail on a missing path.
files() {
  name=$1 src=$2; shift 2
  if ! docker run --rm --network none --mount "type=bind,src=$src,dst=/src,readonly" "$HELPER" true >/dev/null 2>&1; then
    log "skip $name: $src not found"; return 0
  fi
  # Exclude patterns as separate quoted args so the shell never expands their globs
  n=$#
  for p; do set -- "$@" "--exclude=./$p"; done
  shift "$n"
  docker run --rm --network none --mount "type=bind,src=$src,dst=/src,readonly" \
    --mount "type=bind,src=$OUT,dst=/out" "$HELPER" tar czf "/out/$name.tar.gz" -C /src "$@" .
  log "ok $name $(du -h "$OUT/$name.tar.gz" | cut -f1)"
}

# Without Docker every check below would look like "not running" and skip
docker version >/dev/null 2>&1 || { log "FAIL: Docker not reachable"; exit 1; }
# Pull the helper before anything is stopped
docker image inspect "$HELPER" >/dev/null 2>&1 || docker pull -q "$HELPER" >/dev/null \
  || { log "FAIL: could not pull $HELPER"; exit 1; }

mkdir -p "$OUT"
chmod 700 "$ROOT"

case "$STACK" in
  photos)
    pg immich_postgres ;;
  security)
    pg security-postgresql-1
    files authentik /docker/authentik database redis
    stop vaultwarden
    files vaultwarden /docker/vw-data ;;
  haos)
    stop homeassistant zigbee2mqtt matter-server otbr
    files homeassistant /docker/ha 'backups' '*.log' '*.log.*'
    files zigbee2mqtt /docker/zigbee2mqtt/data 'log'
    files matter-server /docker/matter-server/data
    files otbr /docker/otbr/data
    files mosquitto /docker/mosquitto 'log' ;;
  matter-hub)
    stop matter-hub
    files matter-hub /docker/matter-hub ;;
  network-prod|network-tower)
    files technitium /docker/technitium 'logs' 'stats' ;;
  frigate)
    stop frigate
    files frigate-config /docker/frigate/config 'model_cache' ;;
  nextcloud)
    pg nextcloud-db ;;
  tfstate)
    pg tfstate-db ;;
  zulip)
    pg zulip-database ;;
  recipes)
    pg tandoor-db ;;
  notes)
    # Vikunja stopped so the dump and its attachment files match (a few seconds; the deploy restarts it anyway)
    stop notes-vikunja-1
    mariadb notes-db-1
    files vikunja-files /docker/vikunja/files ;;
  karakeep)
    # SQLite DB (db.db) and assets (screenshots, uploads). Stopped so the DB and assets match. Meilisearch
    # isn't copied: it's an index Karakeep rebuilds (Admin > Background jobs > Reindex).
    stop karakeep-web
    files karakeep-data /docker/karakeep/data ;;
  floppy)
    # SQLite DB (db.sqlite3). Stopped for a consistent copy. Floppy's own snapshots (backups/) and
    # Redis (Celery queue/cache) aren't copied.
    stop floppy
    files floppy-db /docker/floppy/db ;;
  atuin)
    # SQLite DB (atuin.db, WAL mode). Stopped for a consistent copy; clients retry at their next sync.
    stop atuin
    files atuin-config /docker/atuin/config ;;
  forgejo)
    # SQLite DB, repos, LFS, custom/conf/app.ini: all under /docker/forgejo/data. Stopped so the DB and
    # the repos match. The runner holds only its registration (re-creatable) and is not copied.
    stop forgejo
    files forgejo /docker/forgejo/data 'tmp' 'log' ;;
  windmill)
    # Whole cluster: Windmill keeps datatable/DuckLake/wm_fork_* databases and cluster-level roles
    # beside the windmill DB (its docs: dump with pg_dumpall, never one database)
    pg windmill-db ;;
  open-webui)
    stop open-webui
    files open-webui /docker/open-webui 'cache' ;;
  paperless)
    pg paperless-db ;;
  *)
    # Pre Deploy is only set on the stacks above; an unknown name means this list wasn't updated
    log "FAIL: no backup defined for this stack; add it to the case list in this script"
    exit 1 ;;
esac

COMPLETE=true

# Keep the newest $KEEP backups of this stack. A failure here only warns: the new backup is good, so
# it shouldn't block the deploy.
find "$ROOT/$STACK" -mindepth 1 -maxdepth 1 -type d | sort -r | tail -n +$((KEEP + 1)) | while read -r old; do
  rm -rf "$old" || log "WARNING: could not remove old backup $old"
done
log "done: $OUT"
