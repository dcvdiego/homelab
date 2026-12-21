# Home Assistant Stack (`haos`)

Komodo stack: **haos** (server `docker-prod`). Compose file: [docker-compose/haos/docker-compose.yml](../docker-compose/haos/docker-compose.yml).

## Services

| Container | Image (see compose for pinned version) | Notes |
|---|---|---|
| `homeassistant` | `ghcr.io/home-assistant/home-assistant` | `network_mode: host`; config at `/docker/ha` |
| `mosquitto` | `eclipse-mosquitto` | MQTT broker; config at `/docker/mosquitto/config/mosquitto.conf`; port 1883 |
| `zigbee2mqtt` | `ghcr.io/koenkk/zigbee2mqtt` | Z2M; data at `/docker/zigbee2mqtt/data`; frontend at `https://zigbee2mqtt.$DOMAIN` |
| `otbr` | `openthread/border-router` | Thread border router; `network_mode: host`; REST API port 8083; `FIREWALL=0` required in LXC |
| `matter-server` | `ghcr.io/matter-js/matterjs-server` | Matter controller; `network_mode: host`; WebSocket `ws://localhost:5580/ws`; data owned by uid `1000:1000` |

## USB devices (passed through Proxmox host → LXC 101 → containers)

| Device | Host path | Container | Purpose |
|---|---|---|---|
| Silicon Labs ZBT-2 | `/dev/ttyACM0` | `otbr` | Thread RCP (flashed with OpenThread RCP firmware — not Zigbee) |
| Sonoff Zigbee 3.0 Plus V2 | `/dev/ttyUSB0` | `zigbee2mqtt` | Zigbee coordinator (`adapter: ember`, EFR32MG21 chip) |

Proxmox passthrough config is in `/etc/pve/lxc/101.conf` (cgroup2 allow entries + mount entries). Udev rules in `/etc/udev/rules.d/99-usb-serial.rules` on `pvehost` set mode `0666`.

## Key config files (inside LXC 101)

- `/docker/zigbee2mqtt/data/configuration.yaml` — Z2M config; MQTT server `mqtt://mosquitto:1883`
- `/docker/mosquitto/config/mosquitto.conf` — must have `listener 1883` (Mosquitto 2.x doesn't bind `0.0.0.0` by default)
- `/docker/ha/automations.yaml` — HA automations (written directly; reload via HA Developer Tools → YAML → Reload Automations)
- `/docker/ha/.storage/auth` — HA auth tokens (JSON); contains long-lived token for `homepage` integration

## Thread network

Network name, dataset, and OMR prefix: query OTBR live (`docker exec otbr ot-ctl dataset active`, `ot-ctl state`). IPv6 forwarding must be enabled on LXC 101 (`net.ipv6.conf.all.forwarding=1`); persisted via `/etc/sysctl.d/60-otbr-ip-forward.conf` written by the OTBR setup-host script.

## Devices and entities

Don't trust a hardcoded list: query them live.
- Z2M devices: the `zigbee2mqtt/bridge/devices` MQTT topic or the Z2M frontend.
- HA entities: `GET /api/states` with a long-lived token, or Developer Tools → States.
- Automations live in `/docker/ha/automations.yaml`.
