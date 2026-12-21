# Cameras / Frigate Stack (`frigate`)

Komodo stack: **frigate** (server `docker-prod`, deploys from git).
- Compose: [docker-compose/frigate/docker-compose.yml](../docker-compose/frigate/docker-compose.yml)
- Seed config: [docker-compose/frigate/config/config.yml](../docker-compose/frigate/config/config.yml) → live at `/docker/frigate/config/config.yml` (push with `pct push 101`; Frigate 0.18 can also edit it from its Settings UI, so read the live file before overwriting).
- Running Frigate **0.18.0**, checked against the v0.18.0 docs.

## Cameras

Names below match the seed config; the live config may use others, so read it first.

| Frigate name | Source | Main stream | Sub/detect stream | Recorded by |
|---|---|---|---|---|
| `doorbell` | NVR ch0 | H.264 2560×1920, http-flv | H.264 896×672, http-flv | NVR |
| `garden` | NVR ch1 | H.265 4608×1728, RTSP `Preview_02_main` | H.264 1536×576, RTSP `Preview_02_sub` | NVR |
| `front_porch` | NVR ch2 | H.265 7680×2160, RTSP `Preview_03_main` | H.264 1536×432, RTSP `Preview_03_sub` | NVR |
| `kitchen` | E1 Pro (WiFi), `FRIGATE_WIFI1_IP` | H.264 2880×1616, RTSP `h264Preview_01_main` | H.264 896×512, RTSP `h264Preview_01_sub` | **Frigate**, 24/7, 7 days continuous (~32 GB/day) |
| `wifi_cam2` | E1 Pro (WiFi), `FRIGATE_WIFI2_IP` | H.264 2880×1616, RTSP | H.264 896×512, RTSP | **Frigate**, 24/7, 7 days continuous |

- **E1 Pros:** login in `FRIGATE_WIFI_*` in `.env`. I-frame interval set to 1× on both streams via API `SetEnc` (`gop: 1`). `http-flv` hangs on this firmware, so they use RTSP. Reolink locks accounts after about 5 failed logins — never guess passwords.
- **E1 Pro addresses** are fixed in the Komodo stack env (`FRIGATE_WIFI1_IP`, `FRIGATE_WIFI2_IP`), so each camera needs a DHCP reservation in UniFi (per MAC: wired and WiFi differ). When one moves, Frigate retries the old address forever and "Frigate camera has no frames" fires: `ops/requests/2026-12-21-frigate-wifi2-address.sh` shows the fix.
- **NVR cameras:** keep their default I-frame intervals (main 2×, sub 4×); the NVR records them, so they were deliberately left alone.
- **NVR** at `FRIGATE_NVR_IP` (credentials in `FRIGATE_NVR_*` in `.env`): RTSP and RTMP (`http-flv`) must be enabled on it for Frigate. The NVR returns EOF for `http-flv` on the ≥6MP cameras → those use RTSP for both streams (matches the docs' Reolink table).
- **NVR HTTP API:** `https://$FRIGATE_NVR_IP/api.cgi?cmd=...`. Its `Search` doesn't return file names on this firmware; use `NvrDownload` (time range → `fileList`), then `cgi-bin/api.cgi?cmd=Download&source=<fileName>` (~0.8 MB/s).
- **Recording:** NVR cameras are detect + live only in Frigate (`record.enabled: false` globally). Recording has to be enabled per camera **in YAML**; the UI/MQTT toggle can't turn on recording that's disabled in config.

## Host / hardware

- LXC 101: 4 cores, `dev0: /dev/dri/renderD128,gid=108,mode=0660` (gid 108 = `render` inside the LXC). Backup of the previous config: `/root/101.conf.bak-2026-09-24` on `pvehost`.
- Detector: OpenVINO on the iGPU (bundled SSDLite model, ~10 ms). The docs now recommend YOLOv9 (needs an ONNX export).
- hwaccel: `preset-intel-qsv-h264` (docs recommend it for gen13+ Intel).
- Storage: recordings on `/data/frigate` (16TB HDD); config/DB on `/docker/frigate/config` (backed up).

## Access

- Ports: `8971` (authenticated UI, TLS disabled, Traefik → `frigate.${DOMAIN}`), `5000` (unauthenticated API, bound to `127.0.0.1` only), `8554` (RTSP restream), `8555` tcp/udp (WebRTC).
- Admin login: `FRIGATE_ADMIN_USER` / `FRIGATE_ADMIN_PASSWORD` in `.env`. Reset: add `auth: {reset_admin_password: true}` and restart; the new password is printed in the logs.
- DNS: Technitium split-DNS Primary zone `frigate.$DOMAIN` and `frigate.homelab.lan` → `192.168.1.224` ([docs/networking.md](networking.md#split-dns-names-are-per-host-primary-zones)). Externally reachable through the `*.$DOMAIN` tunnel wildcard, behind **Cloudflare Access** (same as `zigbee2mqtt`).

## Integrations

- **HA:** native Reolink integration (NVR entry: `camera.*_fluent`, Reolink AI person/vehicle/animal sensors, sirens, lights) + Frigate custom integration **v5.15.6**, installed manually in `/docker/ha/custom_components/frigate` (no HACS; update by replacing the folder) at `http://127.0.0.1:5000` → `camera.doorbell`/`garden`/`front_porch`. MQTT via `mosquitto` (anonymous).
- **Prometheus:** job `frigate` scrapes `frigate:5000/api/metrics` over `network_default`. The config is `docker-compose/monitoring/config/prometheus.yml`, mounted from git (since 2026-11-26); a change needs `docker restart prometheus` after the deploy (no lifecycle API).
- **Homepage** (`docker-tower`): Frigate widget via `https://frigate.$DOMAIN`, pinned to `192.168.1.224` with `extra_hosts` (`docker-tower` resolves through `1.1.1.1`). Uses `HOMEPAGE_VAR_FRIGATE_*` stack env vars.
