# Grafana: make sure the running Grafana has the Prometheus datasource back on its original UID
# (afhs5d6i6q328f, docker-compose/monitoring/grafana/provisioning/datasources/datasources.yml).
#
# Why: #113 changed that UID to "prometheus", which broke the six alert rules made in the UI
# ("data source not found", DatasourceError alerts). Provisioning is read at startup, and the apply job's
# redeploy (`docker compose up -d`) recreates the container only when the compose definition changed,
# which this fix does not change. This request:
# 1. Reads the UID from a read-only copy of grafana.db (the copy is deleted).
# 2. If it is not the original yet, restarts the grafana container and waits until it is healthy.
# 3. Checks the UID again, then that one rule evaluation cycle passes with no "data source not found".
#
# Undo: nothing to undo (a container restart). The UID itself is reverted by reverting the PR.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
WANT=afhs5d6i6q328f

uid() {
  PVE 'sh -s' <<'SH'
set -eu
# Grafana's data is /docker/grafana-monitoring/grafana inside CT 101; find what CT 101 mounts at /docker
# (a bind mount of the shared /flash/subvols/subvol-100-disk-0 today, or a storage volume).
src=$(pct config 101 | sed -n 's|^mp[0-9]*: \([^,]*\),mp=/docker\(,.*\)\{0,1\}$|\1|p')
case $src in /*) ;; ?*) src=$(pvesm path "$src") ;; *) echo "CT 101 has no /docker mount" >&2; exit 1 ;; esac
d=$src/grafana-monitoring/grafana/grafana.db
t=$(mktemp)
trap 'rm -f "$t"' EXIT
sqlite3 "file:$d?mode=ro" ".backup $t"
sqlite3 "$t" "select uid from data_source where name = 'prometheus'"
SH
}

healthy() {
  for _ in $(seq 1 24); do
    PVE 'pct exec 101 -- docker exec grafana wget -qO- http://localhost:3000/api/health' 2>/dev/null \
      | grep -q '"database": *"ok"' && return 0
    sleep 5
  done
  return 1
}

echo "== 1. Datasource UID"
now=$(uid) || { echo "grafana.db: could not read"; exit 1; }
echo "prometheus datasource uid: ${now:-<none>}"

echo "== 2. Restart if needed"
if [ "$now" = "$WANT" ]; then
  echo "already $WANT (the redeploy recreated grafana): no restart"
else
  PVE 'pct exec 101 -- docker restart grafana' >/dev/null || { echo "docker restart grafana: failed"; exit 1; }
  healthy || { echo "grafana: not healthy after 2 min"; exit 1; }
  echo "grafana: restarted, healthy"
fi

echo "== 3. Check"
now=$(uid) || { echo "grafana.db: could not read"; exit 1; }
[ "$now" = "$WANT" ] || { echo "prometheus datasource uid: ${now:-<none>}, expected $WANT"; exit 1; }
echo "prometheus datasource uid: $WANT"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sleep 90   # rules evaluate every minute
glog=$(PVE "pct exec 101 -- docker logs --since $since grafana 2>&1") || { echo "grafana: could not read its log"; exit 1; }
n=$(printf '%s\n' "$glog" | grep -c 'data source not found' || true)
[ "$n" = 0 ] || { echo "alert rules: still $n 'data source not found' lines in 90 s"; exit 1; }
echo "alert rules: no 'data source not found' in the last 90 s (DatasourceError alerts resolve on ntfy)"
