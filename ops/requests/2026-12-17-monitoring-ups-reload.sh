# Monitoring: load this commit's Prometheus job "nut" and the Grafana UPS alert rules.
#
# Why: the apply job's redeploy (`docker compose up -d`) recreates only services whose compose definition
# changed: nut-exporter is new, prometheus and grafana are not, so they keep running the old
# prometheus.yml and alert provisioning (read at startup; same as 2026-12-12-grafana-datasource-uid.sh).
# Order matters: "UPS unreachable" counts no data as alerting, so Grafana is only restarted once
# Prometheus is scraping the UPS. Otherwise ntfy gets a false "UPS unreachable".
#
# 1. Restart prometheus, wait until ready and until job "nut" is up (stops here if not: Grafana untouched).
# 2. Restart grafana, wait until healthy, no provisioning errors in its log.
# 3. From a read-only copy of grafana.db: the four ups-* rules exist; after two evaluations none is firing.
#
# Undo: nothing to undo (container restarts). The rules and the job go by reverting the PR.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PROM=http://192.168.1.224:9090

echo "== 1. Prometheus"
PVE 'pct exec 101 -- docker restart prometheus' >/dev/null || { echo "docker restart prometheus: failed"; exit 1; }
ready=no
for _ in $(seq 1 24); do
  curl -fsS -o /dev/null "$PROM/-/ready" 2>/dev/null && { ready=yes; break; }
  sleep 5
done
[ "$ready" = yes ] || { echo "prometheus: not ready after 2 min"; exit 1; }
echo "prometheus: ready"
nut=none
for _ in $(seq 1 24); do
  nut=$(curl -fsS "$PROM/api/v1/targets?state=active" \
        | jq -r '[.data.activeTargets[] | select(.labels.job == "nut") | .health] | first // "none"') || nut=none
  [ "$nut" = up ] && break
  sleep 5
done
if [ "$nut" != up ]; then
  echo "prometheus: job nut is '$nut' after 2 min, so Grafana is NOT restarted (it would page 'UPS unreachable')."
  echo "check: docker logs nut-exporter (CT 101); ssh pve-ro 'upsc apc@localhost'"
  exit 1
fi
echo "prometheus: job nut up, battery charge $(curl -fsS -G "$PROM/api/v1/query" \
  --data-urlencode 'query=max(network_ups_tools_battery_charge)' | jq -r '.data.result[0].value[1] // "?"') %"

echo "== 2. Grafana"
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

echo "== 3. UPS rules"
# Grafana's data is /docker/grafana-monitoring/grafana inside CT 101 (as in 2026-12-12-grafana-datasource-uid.sh)
db() {
  PVE 'sh -s' <<'SH'
set -eu
src=$(pct config 101 | sed -n 's|^mp[0-9]*: \([^,]*\),mp=/docker\(,.*\)\{0,1\}$|\1|p')
case $src in /*) ;; ?*) src=$(pvesm path "$src") ;; *) echo "CT 101 has no /docker mount" >&2; exit 1 ;; esac
t=$(mktemp)
trap 'rm -f "$t"' EXIT
sqlite3 "file:$src/grafana-monitoring/grafana/grafana.db?mode=ro" ".backup $t"
echo "rules: $(sqlite3 "$t" "select count(*) from alert_rule where uid in ('ups-on-battery','ups-battery-low','ups-replace-battery','ups-unreachable')")"
sqlite3 "$t" "select 'state: ' || rule_uid || ' ' || current_state from alert_instance where rule_uid like 'ups-%' order by rule_uid"
SH
}
sleep 75   # the ups group evaluates every 30 s
out=$(db) || { echo "grafana.db: could not read"; exit 1; }
printf '%s\n' "$out"
printf '%s\n' "$out" | grep -qx 'rules: 4' || { echo "expected 4 ups-* rules"; exit 1; }
if printf '%s\n' "$out" | grep -E '^state: ' | grep -v -E ' Normal$' | grep -q .; then
  echo "a UPS rule is not Normal (see above)"; exit 1
fi
echo "done"
