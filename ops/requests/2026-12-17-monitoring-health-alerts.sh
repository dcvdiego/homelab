# Monitoring: check Loki's log signals reach Prometheus, then load the health alerts into Grafana.
#
# The apply job's redeploy recreates loki (its compose definition changed: config and rules now come
# from git), not grafana, which reads alert provisioning only at startup (same as
# 2026-12-17-monitoring-ups-reload.sh). Order matters: "A log source went silent" looks for the log:*
# series, so Grafana is restarted only once they exist.
#
# 0. Restart prometheus (new jobs loki and alloy: the pipeline's own counters; its compose definition is
#    unchanged, so the redeploy doesn't restart it), wait until ready and both jobs are up.
# 1. Loki ready; its ruler has the 10 rules of config/loki-rules/fake/homelab.yml.
# 2. Prometheus receives log:lines:count15m for pvehost's journal and docker-prod's containers
#    (stops here if not: Grafana untouched).
# 3. Restart grafana, healthy, no provisioning errors; the 20 health rules and ups-alarm (homelab.yml) exist (read-only copy of
#    grafana.db), each has been evaluated and none is in Error. Firing ones are reported, not a
#    failure: on 2026-12-17 four were expected (two failed systemd units, two cameras without frames).
#
# Undo: revert the PR (Loki then reads /docker/grafana-monitoring/loki/loki-config.yml again: keep it), then restart grafana with the UIDs of health.yml under deleteRules.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PROM=http://192.168.1.224:9090
LOKI=http://192.168.1.224:3100

echo "== 0. Prometheus"
PVE 'pct exec 101 -- docker restart prometheus' >/dev/null || { echo "docker restart prometheus: failed"; exit 1; }
ready=no
for _ in $(seq 1 24); do curl -fsS -o /dev/null "$PROM/-/ready" 2>/dev/null && { ready=yes; break; }; sleep 5; done
[ "$ready" = yes ] || { echo "prometheus: not ready after 2 min"; exit 1; }
jobs=""
for _ in $(seq 1 24); do
  jobs=$(curl -fsS "$PROM/api/v1/targets?state=active" \
         | jq -r '[.data.activeTargets[] | select(.labels.job == "loki" or .labels.job == "alloy") | "\(.labels.job)=\(.health)"] | sort | join(" ")') || jobs=""
  [ "$jobs" = "alloy=up loki=up" ] && break
  sleep 5
done
echo "prometheus: ready; $jobs"
[ "$jobs" = "alloy=up loki=up" ] || { echo "jobs loki/alloy not both up after 2 min"; exit 1; }
echo "loki discards so far: $(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=sum by (reason) (loki_discarded_samples_total)' | jq -r '[.data.result[] | "\(.metric.reason)=\(.value[1])"] | join(" ")')"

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

echo "== metrics the rules read"
# A rule on a series that doesn't exist is Normal forever (noDataState: OK). Not loki_discarded_*: it
# only exists once Loki has discarded something.
missing=""
for m in smartmon_device_smart_healthy smartmon_reallocated_sector_ct_raw_value smartmon_current_pending_sector_raw_value \
         smartmon_temperature_celsius_raw_value nvme_critical_warning nvme_media_errors_total nvme_percentage_used_ratio \
         nvme_temperature_celsius 'node_textfile_mtime_seconds{file=~".*/smartmon.prom"}' \
         'node_textfile_mtime_seconds{file=~".*/nvme.prom"}' node_zfs_zpool_state node_systemd_unit_state \
         frigate_camera_fps network_ups_tools_ups_status; do
  n=$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode "query=count($m)" | jq -r '.data.result[0].value[1] // "0"') || n=0
  [ "$n" -gt 0 ] || missing="$missing $m"
done
[ -z "$missing" ] || { echo "no data for:$missing (Grafana NOT restarted)"; exit 1; }
echo "all present"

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
states() { PVE 'sh -s' <<'SH'
set -eu
src=$(pct config 101 | sed -n 's|^mp[0-9]*: \([^,]*\),mp=/docker\(,.*\)\{0,1\}$|\1|p')
case $src in /*) ;; ?*) src=$(pvesm path "$src") ;; *) echo "CT 101 has no /docker mount" >&2; exit 1 ;; esac
t=$(mktemp)
trap 'rm -f "$t"' EXIT
sqlite3 "file:$src/grafana-monitoring/grafana/grafana.db?mode=ro" ".backup $t"
U="'disk-smart-failing','disk-bad-sectors','nvme-health-warning','ssd-wear-high','disk-hot','nvme-hot','smart-data-stale','zfs-pool-unhealthy','systemd-unit-failed','frigate-camera-down','frigate-metrics-missing','loki-discarding','ssh-auth-failures','kernel-hardware-errors','kernel-crashes','zfs-events','pve-task-errors','journal-error-spike','container-error-spike','logs-silent','ups-alarm'"
echo "rules: $(sqlite3 "$t" "select count(*) from alert_rule where uid in ($U)")"
sqlite3 "$t" "select 'state: ' || r.uid || ' ' || coalesce(i.current_state,'(not evaluated yet)') from alert_rule r left join alert_instance i on i.rule_uid = r.uid where r.uid in ($U) order by i.current_state, r.uid"
SH
}
# Every group evaluates each minute. Wait (5 min at most) until all rules have a state and none is Error:
# a rule whose query fails would otherwise stay silent for good.
out="" bad=""
for _ in $(seq 1 20); do
  out=$(states) || { echo "grafana.db: could not read"; exit 1; }
  bad=$(printf '%s\n' "$out" | grep -E '^state: .* (Error.*|\(not evaluated yet\))$' || true)
  [ -z "$bad" ] && break
  sleep 15
done
printf '%s\n' "$out" | sort -u
printf '%s\n' "$out" | grep -qx 'rules: 21' || { echo "expected 21 rules"; exit 1; }
if [ -n "$bad" ]; then echo "rules that can't evaluate after 5 min:"; printf '%s\n' "$bad" | sort -u; exit 1; fi
echo "done (any 'Alerting' above is a real finding, see the PR)"
