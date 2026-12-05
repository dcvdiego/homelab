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
