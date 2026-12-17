# NUT on pvehost

The APC Smart-UPS C 1000 is on pvehost's USB (`051d:0003`). NUT runs there as a **netserver**:

- `usbhid-ups` driver, UPS name `apc` (`ups.conf`).
- `upsd` listens on 127.0.0.1 and 192.168.1.148, port 3493 (`upsd.conf`). Reading values needs no
  login, which is how `nut-exporter` in the monitoring stack works.
- `upsmon` is the primary: on low battery it shuts pvehost down (`upsmon.conf`).
- Users (`upsd.users`): `upsmon` (local, primary) and `homeassistant` (secondary: the Home Assistant NUT
  integration). Their passwords are only in `/etc/nut/upsd.users` on pvehost (backed up daily by
  `pve-config-export`), never in git: `upsd.users.example` has placeholders.

**Exposure (accepted trade-off).** upsd on 192.168.1.148:3493 is reachable from the whole LAN, and NUT 2.8
has no client ACL in `upsd.conf`. Anyone on the LAN can read UPS telemetry (status, charge, runtime),
which is what lets nut-exporter run without a credential. Logging in is needed for anything more:
`upsmon` (primary, which could set forced shutdown) and `homeassistant` (secondary, read-only) have
random 24-character passwords. The only remote client is docker-prod (192.168.1.224: nut-exporter and
Home Assistant). To narrow it, allow TCP 3493 on pvehost only from 192.168.1.224, e.g. in the Proxmox
host firewall. That firewall isn't in use on pvehost yet, and turning it on brings the datacenter's
default inbound DROP, so do that as its own change.

**Low battery** is NUT's, not the UPS's: `ignorelb` with `battery.charge.low = 35` and
`battery.runtime.low = 420` (7 min). The UPS's own threshold leaves too little time for Proxmox to stop
every guest. When either is reached on battery, upsmon shuts pvehost down; on the way down NUT tells
the UPS to cut its outlets and restore them when mains returns, so pvehost boots again if its BIOS is
set to power on after AC loss.

Set up live on 2026-12-17 (`apt install nut-server nut-client`, these files into `/etc/nut`, owner
`root:nut`, mode 640). To rebuild: same packages, these files, real passwords in `upsd.users` and
`upsmon.conf`, then `systemctl restart nut-driver.target nut-server nut-monitor` and
`upsc apc@localhost`.

Monitoring and alerts: [docs/monitoring.md](../../../docs/monitoring.md#ups).
