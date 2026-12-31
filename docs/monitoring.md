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
| pvehost's systemd journal (Proxmox, kernel, NUT, smartd, sshd, CT start/stop) | Alloy on pvehost (apt, `ops/pvehost/alloy/`) → Loki on docker-prod | Loki, 14 days, labels `host="pvehost"`, `unit`, `identifier`, `level` | Explore; Homelab → UPS (NUT) for warnings and errors |
| UPS: on battery, charge, runtime, battery health | `nut-exporter` → NUT's upsd on pvehost:3493 (`ops/pvehost/nut/`) | Prometheus | Homelab → UPS (NUT) |
| Up/down, alerts to ntfy | Uptime Kuma | its embedded MariaDB | status page |
| Disk health and wear, ZFS, failed units, cameras, log signals | Grafana alerting on Prometheus, `health.yml` (below) | Prometheus | Alerting → Alert rules |
| Memory near the limit, OOM kills, alerts to ntfy | Grafana alerting on Prometheus (below) | Grafana's database, rules from git | Alerting → Alert rules |

Prometheus keeps 30 days, capped at 5 GB on disk. There used to be a second database, InfluxDB 2, fed by
Telegraf. It was removed on 2026-11-26: Prometheus does the same job with one database instead of two, and
the Proxmox feed into InfluxDB had already stopped working.

## Alerts

Uptime Kuma pages when something is **down**. Grafana pages on what comes before that, from Prometheus.
The contact point, the policy, the LXC memory rule and the UPS rules are provisioned from `grafana/provisioning/alerting/homelab.yml`, the health rules from `health.yml`
(read-only in the UI; change them in git). The other rules were made in the UI and live in Grafana's database:
High CPU Usage, High Memory Usage, High Disk Usage, Host Down, Memory Pressure and OOM Kill (any OOM kill on
pvehost; `node_vmstat_oom_kill` counts kills inside CTs too, and `ssh pve-ro "journalctl -k --since -15min | grep
-E 'oom_memcg|Killed process'"` names the CT as `oom_memcg=/lxc/<vmid>`). They reference the Prometheus
datasource by its UID `afhs5d6i6q328f`: never change that UID in `datasources.yml`, or they all fail with
"data source not found".

| Rule | Fires when | First thing to check |
|---|---|---|
| LXC memory above 90 % | a CT stays above 90 % of its memory limit for 10 min (`pve_memory_usage_bytes / pve_memory_size_bytes`) | `ssh <host>-ro 'sudo docker stats --no-stream'`; if it's real growth, raise the CT's memory in `terraform/containers.tf` |
| UPS on battery | the UPS reports OB (checked every 30 s) | expected in a power cut; the message has the runtime left |
| UPS battery low, pvehost shutting down | FSD, or LB while on battery (35 % or 7 min, NUT's threshold) | nothing to do: pvehost is going down; it boots when mains returns if the BIOS powers on after AC loss |
| UPS battery needs replacing | RB for 10 min (the UPS's own self-test) | order the replacement cartridge; runtime is unreliable until then |
| UPS alarm: no battery protection | the ALARM flag for 1 min (`ups.alarm` has the text) | on 2026-12-18 the UPS dropped its load with "No battery installed!" while charge read 100 % and RB stayed 0; shut pvehost down, then check the battery connector |
| UPS unreachable | no data from NUT for 5 min | `ssh pve-ro 'upsc apc@localhost'`; USB cable, `systemctl status nut-driver@apc nut-server` |

All rules go to ntfy topic `homelab` as user `grafana` (token `GRAFANA_NTFY_TOKEN` in the monitoring stack env,
set by `ops/requests/2026-12-11-grafana-alerts.sh`), with a short title and one line per CT. A firing alert
repeats every 12 h; when it clears you get "Resolved: …". "Resolved" can lag up to 5 min (`group_interval`),
except for the UPS rules: a nested policy matching `alertname =~ "UPS .*"` sends those at once and their
"Resolved" within about 30 s, so keep "UPS " at the start of their titles.

Why: on 2026-12-05 docker-tower (CT 104) sat at 97 % of 1.5 GB and the OOM killer took Renovate and
pr-agent at 01:30. Nobody heard about it; the fix (4 GB by hand) only surfaced as Terraform drift. Ten OOM
kills in the 30 days before went unnoticed.

## Catching what nobody is watching

Dashboards only help when someone looks. These alerts (`grafana/provisioning/alerting/health.yml`, all to
ntfy) cover what stopped quietly or is wearing out, from data that was already collected but unwatched.
Written 2026-12-17, when a look at the logs found two cameras that had sent no frames for over a week
(about 460,000 ffmpeg crashes, 55 % of all container log volume), `systemd-resolved` failed on docker-prod
since 2026-12-04 and a SATA link reset on sda, none of which had alerted. The same look found Loki silently discarding lines (~1.9M since 2026-12-04,
including all 10 error-level kernel lines of that SATA reset) while the senders saw success: Prometheus
now scrapes Loki and Alloy, and a discard pages.

| Group | Rule | Source |
|---|---|---|
| disks (1 min) | SMART health failing, bad sectors, NVMe critical warning or media errors, SSD wear > 80 %, HDD/SSD > 55 °C, NVMe > 70 °C, SMART data older than 2 h, ZFS pool not ONLINE | node_exporter textfile collector on pvehost (`prometheus-node-exporter-collectors`: `smartmon.prom`, `nvme.prom`), node_exporter ZFS collector |
| services (1 min) | a systemd unit failed for 15 min (any host), a Frigate camera with < 1 fps for 10 min, Frigate's camera metrics missing for 10 min | node_exporter systemd collector, Frigate's metrics |
| logs (1 min) | > 10 SSH login failures in 15 min, kernel disk/hardware errors, kernel crashes or hangs, ZFS events, failed Proxmox tasks, a spike in error-level journal lines or in a container's error lines (> 5x its daily average), a log source silent for 30 min, Loki discarding lines (its own counters, scraped since 2026-12-17) | `log:*` series (below) |

**Log signals.** Loki's ruler runs LogQL recording rules (`config/loki-rules/fake/homelab.yml`) every
minute and remote-writes the counts to Prometheus as `log:*:count15m`. Grafana alerts on them through the
Prometheus datasource, so the rules don't depend on the Loki datasource's UID (left as made in the UI).
Each pattern was run against 24 h of real logs before it went in. Spike rules compare with the last day's
average, so steady noise (Frigate's crash loop) doesn't page but a new burst does, including
the first errors of a source that had none. They arm a day after the log rules first run. Loki's config and rules
are mounted from git since 2026-12-17; the old copy in `/docker/grafana-monitoring/loki/loki-config.yml`
is shadowed by the mount. Keep it: reverting the mount makes Loki read it again.

A rule that fires for something meant to be that way should be fixed at the source (disable the unit, fix
the camera's address) rather than silenced.

## UPS

APC Smart-UPS C 1000 on pvehost's USB, run by NUT on pvehost ([ops/pvehost/nut/](../ops/pvehost/nut/README.md)).
NUT decides "battery low" (35 % or 7 min left) and shuts pvehost down then. Three things read it:
- **Prometheus**, through `nut-exporter` (no login: upsd serves values anonymously, and only to pvehost and
  docker-prod: `nut-guard`, see the NUT README). Over USB this UPS
  reports status, charge, runtime and battery voltage, not input voltage or load.
- **Home Assistant**, through its NUT integration as user `homeassistant` (password only in
  `/etc/nut/upsd.users` on pvehost).
- **Loki**: NUT's own log lines (power lost, back on mains, shutdown) are in pvehost's journal:
  `{host="pvehost", identifier=~"upsmon|upsd|usbhid-ups|nut-.*"}`.

## Logs

Loki keeps 14 days (`config/loki-config.yml`). Each host sends its own logs: Alloy in this stack for
docker-prod's containers and `/var/log`, and Alloy on pvehost for its journal (`ops/pvehost/alloy/`,
installed by `ops/requests/2026-12-17-pvehost-alloy-journal.sh`; about 0.5 MB a day). Both drop debug lines and lines
over 8 KB before they are sent. pvehost's Alloy comes from Grafana's apt repo, so it updates with the
host's `apt upgrade`; its config is changed in git and installed by a new request.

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
- `dashboards/ups.json` (UPS (NUT)) was written for this repo: UPS status and history from Prometheus,
  NUT's log lines and pvehost's journal warnings from Loki (`$loki` variable).

Dashboards made in the UI (Node Exporter Full, the Loki ones) stay in Grafana's own database.
