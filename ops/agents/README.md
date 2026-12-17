# Agents box (LXC 102) user units

Uptime Kuma push checks that have to run from a real LAN/tailnet client: the DNS checks (see
`docs/networking.md`, "DNS: … (push)") and the Zigbee2MQTT health check over MQTT (see `docs/backups.md`). They run as systemd **user** units for `diego` (linger is on).

Install:

    install -m 755 lan-dns-check tailnet-dns-check z2m-health-check ~/.local/bin/
    cp *.service *.timer ~/.config/systemd/user/
    systemctl --user daemon-reload
    systemctl --user enable --now lan-dns-check.timer tailnet-dns-check.timer z2m-health-check.timer

`DOMAIN` comes from the gitignored `~/homelab/site.env`. The push tokens are in `~/.config/homelab/kuma-push.env` on the box (`KUMA_PUSH_DNS_PROD_LAN`,
`KUMA_PUSH_DNS_ZONE_LAN`, `KUMA_PUSH_Z2M`), never in this repo.

Timers fire on fixed 5-minute marks with `AccuracySec=1s`. With `OnUnitActiveSec=5min` and the
default `AccuracySec=1min`, each run started up to a minute late and the delay carried over, so
pushes came every ~6 min, the same as the Kuma push monitors' 360 s window. Every few hours a push
landed just after Kuma's check and paged "DNS down" (2026-12-05, 03:10, 05:05, 09:22).

All three scripts push to `https://status.$DOMAIN`, which is behind Cloudflare Access on the internet.
The box reaches Kuma directly only because its resolver is Technitium, whose split-DNS record for
`status.$DOMAIN` points at Traefik on the LAN (A record only, hence `curl -4`). If the box ever
resolves through a public resolver instead, every push hits the Access login and all three monitors
alert. In that case the journal shows `curl: (22)` errors with good `dig` answers, not
"no answer from …": check `resolvectl status` / `/etc/resolv.conf` before suspecting DNS itself.

## Grafana MCP

`mcp-grafana` gives the agent CLIs read-only Grafana: PromQL and LogQL queries, dashboards, and the state
of every alert rule. It runs on demand over stdio (`docker run -i --rm`), nothing stays up.

One-time setup (owner, because it needs a Grafana admin). It also reads `DOMAIN` from `~/homelab/site.env`,
already on the box for the push checks above.

1. Grafana → Administration → Users and access → Service accounts → **Add service account**
   `mcp-agents`, role **Viewer** → **Add service account token** (name `agents-box`).
2. On the agents box, paste the token without it reaching the shell history or argv:

       install -m 600 /dev/null ~/.config/homelab/grafana-mcp.env
       read -rs T && printf 'GRAFANA_SERVICE_ACCOUNT_TOKEN=%s\n' "$T" > ~/.config/homelab/grafana-mcp.env; unset T

3. Install and register it for Claude Code (user scope, every project):

       install -m 755 ~/homelab/ops/agents/mcp-grafana ~/.local/bin/
       claude mcp add --scope user grafana -- ~/.local/bin/mcp-grafana

Why each layer: the Viewer role is what Grafana enforces; `--disable-write` and the `--enabled-tools`
list keep write, admin and raw-API tools from being offered at all; `--usage-stats disabled` sends
nothing to Grafana Labs. Revoke: delete the token in Grafana and the env file here.
