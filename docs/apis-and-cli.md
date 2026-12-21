# APIs, CLIs, and Host Access

Reference for querying and managing homelab hosts, stacks, DNS, and monitoring. **Always prefer APIs and local CLIs over SSH; reserve `homelab-root` / `pve-root` as a last resort.**

On the owner's WSL machine, load `.env` for credentials before making API calls and `site.env` for `$DOMAIN`. On the agents box (LXC 102) there is no `.env` or host SSH key: use Warpgate (`pve-ro`, `docker-prod-ro`, `docker-tower-ro`, `pve-root`) or unauthenticated read APIs; see [docs/agent-access.md](agent-access.md).

## Access Priority (owner machine)

| Priority | Method | Use when |
|---|---|---|
| 1 | **Proxmox API** | Reading node/LXC/storage/network/firewall state |
| 2 | **Komodo** | Stacks and containers on both Docker hosts: state, logs, deploys |
| 3 | **Local CLIs** | `promtool` (Prometheus), `logcli` (Loki), `grafanactl` (Grafana) |
| 4 | **SSH `docker-prod` / `docker-tower`** | Reading files inside LXCs not exposed via API |
| 5 | **SSH `homelab`** | Reading Proxmox host files not exposed via API |
| 6 | **SSH `homelab-root`** | **Last resort only** — writing to Proxmox host, `pct exec`, editing LXC configs |

## Proxmox API (read-only)

```bash
source .env
curl -sk -H "Authorization: PVEAPIToken=$PROXMOX_USER!$PROXMOX_TOKEN_ID=$PROXMOX_TOKEN_SECRET" \
  https://$PROXMOX_HOST:8006/api2/json/<endpoint>
```

Role: `PVEAuditor` — read-only across nodes, VMs, storage, network, firewall.

Key endpoints:
- `GET /api2/json/nodes` — list nodes
- `GET /api2/json/nodes/{node}/lxc` — list all LXCs
- `GET /api2/json/nodes/{node}/lxc/{vmid}/config` — LXC config (network, resources)
- `GET /api2/json/nodes/{node}/lxc/{vmid}/status/current` — LXC status (running/stopped, uptime, CPU, memory)
- `GET /api2/json/nodes/{node}/network` — host network interfaces
- `GET /api2/json/nodes/{node}/firewall/rules` — firewall rules
- `GET /api2/json/nodes/{node}/lxc/{vmid}/firewall/rules` — per-LXC firewall rules
- `GET /api2/json/nodes/{node}/storage` — storage pools
- `GET /api2/json/cluster/resources` — all resources in one call

## Komodo (Docker stacks)

Every stack is a Komodo stack deploying `docker-compose/<dir>/docker-compose.yml` from `main`, with the same compose project name it always had ([docs/komodo-migration.md](komodo-migration.md)).

- **Change a stack:** edit its compose file in a PR. On merge, `apply.yml` (after the owner approves the deployment) calls Komodo `DeployStack` for every stack whose directory changed. Exception: `ops` (the runner itself) is deployed from the Komodo UI.
- **New stack:** an ops request creates it (`CreateStack`) and deploys it, with the runner's admin key, after the owner approves. Template: `ops/requests/2026-12-15-paperless.sh` (directories, DNS, `CreateStack` with generated secrets that are never printed, deploy, health and Cloudflare Access checks); drop the parts a stack doesn't need. Merging the compose alone deploys nothing: `apply.yml` only deploys stacks that already exist.
- **Env/secrets** live in each Komodo stack's config, not in git. They are set by an ops request (`CreateStack`/`UpdateStack`, values generated or copied on the runner, never printed) or by the owner in the Komodo UI. Reading a stack's config shows its env values, so agents get **Server** read + logs only, never Stack read: the read-only key in `~/.config/homelab/komodo-ro.env` lists servers but **no stacks**, so it can't tell you whether a stack exists. It can list containers, so check whether a stack's containers are running instead.
- **API:** `POST $KOMODO_URL/{read|write|execute}/<Type>` with JSON params and headers `x-api-key` + `x-api-secret` (`KOMODO_URL=http://192.168.1.248:9120`). Types used here: `ListServers`, `ListContainers {server}`, `ListStacks`, `ListStackServices {stack}`, `DeployStack {stack}`, `GetUpdate {id}` (an update's id is `_id.$oid`). With the agents' read-only key (checked 2026-12-21): `ListServers`, `ListContainers` and `ListUpdates` work; `ListStacks` returns an empty list and `ListStackServices` is refused. Stack calls need the runner's admin key, i.e. an ops request. Reference: https://docs.rs/komodo_client
- **Caution:** Komodo admin keys can deploy and change any stack — be careful with `write` and `execute` calls.
- **Hosts:** servers `docker-tower`, `docker-prod`. Stacks on both hosts with the same name are `network-tower` / `network-prod` (project `network`). Periphery terminals and container exec are disabled: shells go through Warpgate.

### Common Komodo tasks (owner)

Redeploy a stack outside the PR flow (or use Komodo UI → Stacks → `<stack>` → Deploy):
```bash
curl -sS -X POST -H "Content-Type: application/json" -H "x-api-key: $KOMODO_API_KEY" -H "x-api-secret: $KOMODO_API_SECRET" \
  -d '{"stack":"<stack>"}' "$KOMODO_URL/execute/DeployStack"
```

List stacks and their states:
```bash
curl -sS -X POST -H "Content-Type: application/json" -H "x-api-key: $KOMODO_API_KEY" -H "x-api-secret: $KOMODO_API_SECRET" \
  -d '{}' "$KOMODO_URL/read/ListStacks" | python3 -c 'import sys,json;[print(s["name"], s["info"]["state"]) for s in json.load(sys.stdin)]'
```

## Cloudflare API (DNS + Tunnel)

```bash
source .env
# CF_TOKEN, CF_ACCOUNT, CF_ZONE, CF_TUNNEL are in .env

# Add CNAME for a new subdomain
curl -sS -X POST -H "Authorization: Bearer $CF_TOKEN" -H "Content-Type: application/json" \
  -d "{\"type\":\"CNAME\",\"name\":\"<sub>.$DOMAIN\",\"content\":\"$CF_TUNNEL.cfargotunnel.com\",\"proxied\":true}" \
  "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/dns_records"

# Get current tunnel ingress config (always GET first before PUT)
curl -sS -H "Authorization: Bearer $CF_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$CF_ACCOUNT/cfd_tunnel/$CF_TUNNEL/configurations"

# PUT full tunnel config (replace entire ingress array; always end with catchall)
# Each rule: {"hostname":"<sub>.$DOMAIN","service":"https://traefik","originRequest":{"noTLSVerify":true}}
# Catchall:  {"service":"http_status:404"}
```

## Technitium DNS API (192.168.1.248:5380 and 192.168.1.224:5380)

Technitium containers have no curl/wget; call their API directly over the LAN (from WSL, or from a `pve-root` session with tokens in `/root/homelab.env`).

```bash
source .env
TECH_IP="192.168.1.248"; TECH_PORT="5380"

# Login and get token
TOKEN=$(curl -sS "http://$TECH_IP:$TECH_PORT/api/user/login?user=admin&pass=$TECHNITIUM_PASSWORD&includeInfo=false" | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

# Add an A record to homelab.lan
curl -sS "http://$TECH_IP:$TECH_PORT/api/zones/records/add?token=$TOKEN&domain=<name>.homelab.lan&zone=homelab.lan&type=A&ipAddress=192.168.1.224&ttl=3600"

# List records in a zone
curl -sS "http://$TECH_IP:$TECH_PORT/api/zones/records/get?token=$TOKEN&domain=homelab.lan&zone=homelab.lan" | python3 -m json.tool
```

**Required in `.env`:** `TECHNITIUM_PASSWORD=<admin password>`.

- Records are per instance: add `homelab.lan` and split-DNS records to **both** `192.168.1.248` and `192.168.1.224`.
- Local `*.$DOMAIN` split-DNS names use per-host Primary zones, not Forwarder-zone A records: see [docs/networking.md](networking.md#split-dns-names-are-per-host-primary-zones).
- **Tailnet DNS depends on docker-prod:** never remove `/etc/systemd/resolved.conf.d/no-stub-listener.conf` (`DNSStubListener=no`) on docker-prod or `technitium-dns` cannot bind `:53`, breaking public DNS for all tailnet devices ([docs/networking.md](networking.md#failure-modes-and-monitoring)).

## Uptime Kuma (monitoring stack, docker-prod)

No host port: reach it at `https://status.$DOMAIN`, which is behind Cloudflare Access publicly but resolves to Traefik (`192.168.1.224`) via Technitium split DNS on LAN/tailnet (its own Primary zone, A only: [docs/networking.md](networking.md#split-dns-names-are-per-host-primary-zones)).

Provision monitors with `scripts/uptime-kuma-monitors.py` **in the private repo** (`~/homelab-private`, [docs/forgejo-split.md](forgejo-split.md): it lists every monitored app). It is idempotent (creates missing monitors, updates changed HTTP URLs, deletes `RETIRED` ones) and needs `KUMA_USER`, `KUMA_PWD`, `KUMA_PUSH_DB_DUMPS`, `KUMA_NTFY_TOKEN` from `.env` and `DOMAIN` from `site.env`. Push tokens for checks that run on the agents box (`KUMA_PUSH_TAILNET_DNS`, `KUMA_PUSH_DNS_PROD_LAN`, `KUMA_PUSH_DNS_ZONE_LAN`, `KUMA_PUSH_Z2M`) live in `~/.config/homelab/kuma-push.env` there, next to the timers that use them. WSL has no venv support; run it on the agents box:

```bash
scp -q ~/homelab-private/scripts/uptime-kuma-monitors.py agents:/tmp/k.py
cat site.env <(grep -E '^KUMA_' .env) | ssh agents 'set -a; . /dev/stdin; . ~/.config/homelab/kuma-push.env; set +a; \
  /home/linuxbrew/.linuxbrew/bin/uv run -q --no-project --with "python-socketio[client]" \
  --with websocket-client python /tmp/k.py; rm -f /tmp/k.py'
```

Kuma v2 delivers the monitor list as a `monitorList` **event**, not as `getMonitorList`'s callback; the script refuses to run without it (it once duplicated every monitor).

## Local CLI tools

```bash
# Prometheus — query metrics, check config, check rules
export PROMETHEUS_ADDR="http://192.168.1.224:9090"
promtool query instant 'up'
promtool check config prometheus.yml

# Loki — query logs from any container/service
export LOKI_ADDR="http://192.168.1.224:3100"
logcli query '{container="grafana"}' --limit=20 --since=1h

# Grafana — manage dashboards, datasources, alerts
grafanactl <subcommand>
```

## SSH (fallback only, owner machine)

```bash
ssh homelab           # ai-agent user (restricted sudo) — reads on Proxmox host
ssh homelab-root      # root — LAST RESORT, only for writes to host/LXC configs
ssh docker-prod       # ai-agent@192.168.1.224 (LXC 101) — reads inside container
ssh docker-tower      # ai-agent@192.168.1.248 (LXC 104) — reads inside container
ssh agents            # diego@192.168.1.226 (LXC 102) — agents box, owns its own workloads
```

Key: `~/.ssh/homelab_agent`. Use `homelab-root` + `pct exec <vmid> -- <cmd>` (or `pct enter 101` / `104`) only when writes to an LXC are needed and no API alternative exists.
