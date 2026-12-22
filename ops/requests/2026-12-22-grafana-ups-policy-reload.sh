# Monitoring: load this commit's Grafana notification policy (UPS alerts and their "Resolved" sent at once).
#
# Why: the apply job's redeploy (`docker compose up -d`) recreates only services whose compose definition
# changed. Only alerting/homelab.yml did, and Grafana reads it at startup, so it needs a restart
# (same as 2026-12-17-monitoring-ups-reload.sh).
#
# 1. Restart grafana, wait until healthy, no provisioning errors in its log.
# 2. From a read-only copy of grafana.db: the nested "UPS .*" policy is there with its two timings.
#
# Undo: revert the PR, then restart grafana (CT 101: docker restart grafana).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. Grafana"
since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
PVE 'pct exec 101 -- docker restart grafana' >/dev/null || { echo "docker restart grafana: failed"; exit 1; }
up=no
for _ in $(seq 1 24); do
  PVE 'pct exec 101 -- docker exec grafana wget -qO- http://localhost:3000/api/health' 2>/dev/null \
    | grep -q '"database": *"ok"' && { up=yes; break; }
  sleep 5
done
[ "$up" = yes ] || { echo "grafana: not healthy after 2 min"; exit 1; }
echo "grafana: restarted, healthy"
# Fetch first so a failed fetch fails the request; `|| true` only on the greps (pipefail; no match is good)
glog=$(PVE "pct exec 101 -- docker logs --since $since grafana 2>&1") || { echo "grafana: could not read its log"; exit 1; }
errs=$(printf '%s\n' "$glog" | grep -i -E 'provisioning' | grep -i -E 'level=error' | head -n 5 || true)
if [ -n "$errs" ]; then echo "provisioning errors:"; printf '%s\n' "$errs" | cut -c1-300; exit 1; fi
echo "provisioning: no errors"

echo "== 2. Policy"
# Only the nested routes are printed: the same JSON also holds the contact point.
out=$(PVE 'sh -s' <<'SH'
set -eu
src=$(pct config 101 | sed -n 's|^mp[0-9]*: \([^,]*\),mp=/docker\(,.*\)\{0,1\}$|\1|p')
case $src in /*) ;; ?*) src=$(pvesm path "$src") ;; *) echo "CT 101 has no /docker mount" >&2; exit 1 ;; esac
t=$(mktemp)
trap 'rm -f "$t"' EXIT
sqlite3 "file:$src/grafana-monitoring/grafana/grafana.db?mode=ro" ".backup $t"
sqlite3 "$t" "select coalesce(json_extract(alertmanager_configuration, '\$.alertmanager_config.route.routes'), 'none') from alert_configuration where org_id = 1"
SH
) || { echo "grafana.db: could not read"; exit 1; }
printf 'nested policies: %s\n' "$out"
printf '%s\n' "$out" | jq -e 'any(.[]; .object_matchers == [["alertname","=~","UPS .*"]] and .group_wait == "0s" and .group_interval == "30s")' >/dev/null 2>&1 \
  || { echo "the UPS policy is not loaded"; exit 1; }
echo "done"
