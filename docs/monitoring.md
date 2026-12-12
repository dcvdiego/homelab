# Monitoring

Everything is in the `monitoring` stack on docker-prod (`docker-compose/monitoring`). The config files
are mounted from git (Komodo's checkout), so a merge plus a deploy changes them. Nothing is copied by hand.

| What | Where it comes from | Stored in | Dashboard |
|---|---|---|---|
| Host CPU, memory, disk (pvehost, docker-prod, docker-tower) | node_exporter on each, scraped every 15s | Prometheus | Node Exporter Full |
| Containers on docker-prod: CPU, memory, network, block I/O | Alloy's built-in cAdvisor, remote-written every 30s | Prometheus | Homelab → Docker containers (cAdvisor) |
| Proxmox guests (each LXC's CPU, memory, disk, network), storage | `pve-exporter` → pvehost API, read-only token (`/docker/grafana-monitoring/pve-exporter/token` in CT 101) | Prometheus | Homelab → Proxmox (pve-exporter) |
| Frigate | its `/api/metrics` | Prometheus | — |
| Logs (all containers, `/var/log`) | Alloy | Loki, 14 days | Logging Dashboard via Loki, Logs / App |
| Up/down, alerts to ntfy | Uptime Kuma | its embedded MariaDB | status page |
| Memory near the limit, OOM kills, alerts to ntfy | Grafana alerting on Prometheus (below) | Grafana's database, rules from git | Alerting → Alert rules |

Prometheus keeps 30 days, capped at 5 GB on disk. There used to be a second database, InfluxDB 2, fed by
Telegraf. It was removed on 2026-11-26: Prometheus does the same job with one database instead of two, and
the Proxmox feed into InfluxDB had already stopped working.

## Alerts

Uptime Kuma pages when something is **down**. Grafana pages on what comes before that, from Prometheus.
The contact point, the policy and one rule are provisioned from `grafana/provisioning/alerting/homelab.yml`
(read-only in the UI; change them in git). The other rules were made in the UI and live in Grafana's database:
High CPU Usage, High Memory Usage, High Disk Usage, Host Down, Memory Pressure and OOM Kill (any OOM kill on
pvehost; `node_vmstat_oom_kill` counts kills inside CTs too, and `ssh pve-ro "journalctl -k --since -15min | grep
-E 'oom_memcg|Killed process'"` names the CT as `oom_memcg=/lxc/<vmid>`). They reference the Prometheus
datasource by its UID `afhs5d6i6q328f`: never change that UID in `datasources.yml`, or they all fail with
"data source not found".

| Rule | Fires when | First thing to check |
|---|---|---|
| LXC memory above 90 % | a CT stays above 90 % of its memory limit for 10 min (`pve_memory_usage_bytes / pve_memory_size_bytes`) | `ssh <host>-ro 'sudo docker stats --no-stream'`; if it's real growth, raise the CT's memory in `terraform/containers.tf` |

All rules go to ntfy topic `homelab` as user `grafana` (token `GRAFANA_NTFY_TOKEN` in the monitoring stack env,
set by `ops/requests/2026-12-11-grafana-alerts.sh`), with a short title and one line per CT. A firing alert
repeats every 12 h; when it clears you get "Resolved: …".

Why: on 2026-12-05 docker-tower (CT 104) sat at 97 % of 1.5 GB and the OOM killer took Renovate and
pr-agent at 01:30. Nobody heard about it; the fix (4 GB by hand) only surfaced as Terraform drift. Ten OOM
kills in the 30 days before went unnoticed.

## Memory

Each service has a `mem_limit` sized well above what it normally uses. This stops a runaway (a leak, or a
huge query) from pushing the whole host into swap. The Go services (Prometheus, Loki, Alloy) also set
`GOMEMLIMIT` to about 80% of their cap, so the garbage collector works harder as usage nears the cap
instead of being killed at it. If a service is OOM-killed (`docker inspect -f '{{.State.OOMKilled}}'`),
raise its cap rather than removing it.

What keeps the footprint small:
- The cAdvisor feed covers Docker containers only, keeps only the compose project and service labels, and
  sends only the metric groups the dashboard uses (cpu, memory, network, diskIO, oom_event), about 35
  series per container.
- There is a single time-series database. Every new feed goes into Prometheus.
- Uptime Kuma: most of its memory is its embedded MariaDB. Settings → Monitor History at 30 days keeps
  that database small.

## Grafana

Provisioned from `docker-compose/monitoring/grafana/`:
- Prometheus is the default data source, and the old InfluxDB data sources are deleted.
- The dashboards in `dashboards/` go in the **Homelab** folder. They can't be saved from the UI: export
  the JSON and commit it instead. Both were imported from grafana.com (10347, 14282), with the data
  source changed to a `$ds` variable.

Dashboards made in the UI (Node Exporter Full, the Loki ones) stay in Grafana's own database.
