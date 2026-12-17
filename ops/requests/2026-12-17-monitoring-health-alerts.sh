# Monitoring: check Loki's log signals reach Prometheus, then load the health alerts into Grafana.
#
# The apply job's redeploy recreates loki (its compose definition changed: config and rules now come
# from git), not grafana, which reads alert provisioning only at startup (same as
# 2026-12-17-monitoring-ups-reload.sh). Order matters: "A log source went silent" looks for the log:*
# series, so Grafana is restarted only once they exist.
#
# 1. Loki ready; its ruler has the 10 rules of config/loki-rules/fake/homelab.yml.
# 2. Prometheus receives log:lines:count15m for pvehost's journal and docker-prod's containers
#    (stops here if not: Grafana untouched).
# 3. Restart grafana, healthy, no provisioning errors; the 19 health rules exist (read-only copy of
#    grafana.db) and after two evaluations their states are listed. Firing ones are reported, not a
#    failure: on 2026-12-17 four were expected (two failed systemd units, two cameras without frames).
#
# Undo: revert the PR, then restart grafana with the UIDs of health.yml under deleteRules.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PROM=http://192.168.1.224:9090
LOKI=http://192.168.1.224:3100

echo "== 1. Loki ruler"
ready=no
for _ in $(seq 1 36); do curl -fsS -o /dev/null "$LOKI/ready" 2>/dev/null && { ready=yes; break; }; sleep 5; done
[ "$ready" = yes ] || { echo "loki: not ready after 3 min"; exit 1; }
n=$(curl -fsS "$LOKI/prometheus/api/v1/rules" | jq '[.data.groups[].rules[]] | length') || n=0
echo "loki ruler: $n rules"
[ "$n" = 10 ] || { echo "expected 10 rules: is config/loki-rules mounted at /etc/loki-rules?"; exit 1; }

echo "== 2. log signals in Prometheus"
got=""
for _ in $(seq 1 36); do
  got=$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=log:lines:count15m' \
        | jq -r '[.data.result[] | "\(.metric.host)/\(.metric.source)=\(.value[1])"] | sort | join(" ")') || got=""
  case "$got" in *pvehost/journal=*docker-prod/containers=*|*docker-prod/containers=*pvehost/journal=*) break ;; esac
  sleep 5
done
echo "log:lines:count15m: ${got:-none}"
case "$got" in
  *pvehost/journal=*) ;;
  *) echo "no pvehost series after 3 min: Grafana NOT restarted (it would page 'A log source went silent')"; exit 1 ;;
esac
case "$got" in
  *docker-prod/containers=*) ;;
  *) echo "no docker-prod containers series after 3 min: Grafana NOT restarted"; exit 1 ;;
esac

echo "== 3. Grafana"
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
glog=$(PVE "pct exec 101 -- docker logs --since $since grafana 2>&1") || { echo "grafana: could not read its log"; exit 1; }
errs=$(printf '%s\n' "$glog" | grep -i -E 'provisioning' | grep -i -E 'level=error' | head -n 5 || true)
if [ -n "$errs" ]; then echo "provisioning errors:"; printf '%s\n' "$errs" | cut -c1-300; exit 1; fi
echo "provisioning: no errors"
sleep 150   # every group evaluates each minute: two cycles plus margin
out=$(PVE 'sh -s' <<'SH'
set -eu
src=$(pct config 101 | sed -n 's|^mp[0-9]*: \([^,]*\),mp=/docker\(,.*\)\{0,1\}$|\1|p')
case $src in /*) ;; ?*) src=$(pvesm path "$src") ;; *) echo "CT 101 has no /docker mount" >&2; exit 1 ;; esac
t=$(mktemp)
trap 'rm -f "$t"' EXIT
sqlite3 "file:$src/grafana-monitoring/grafana/grafana.db?mode=ro" ".backup $t"
U="'disk-smart-failing','disk-bad-sectors','nvme-health-warning','ssd-wear-high','disk-hot','nvme-hot','smart-data-stale','zfs-pool-unhealthy','systemd-unit-failed','frigate-camera-down','frigate-metrics-missing','ssh-auth-failures','kernel-hardware-errors','kernel-crashes','zfs-events','pve-task-errors','journal-error-spike','container-error-spike','logs-silent'"
echo "rules: $(sqlite3 "$t" "select count(*) from alert_rule where uid in ($U)")"
sqlite3 "$t" "select 'state: ' || r.uid || ' ' || coalesce(i.current_state,'(not evaluated yet)') from alert_rule r left join alert_instance i on i.rule_uid = r.uid where r.uid in ($U) order by i.current_state, r.uid"
SH
) || { echo "grafana.db: could not read"; exit 1; }
printf '%s\n' "$out" | sort -u
printf '%s\n' "$out" | grep -qx 'rules: 19' || { echo "expected 19 health rules"; exit 1; }
echo "done (any 'Alerting' above is a real finding, see the PR)"
