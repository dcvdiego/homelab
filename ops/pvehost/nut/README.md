# NUT on pvehost

The APC Smart-UPS C 1000 is on pvehost's USB (`051d:0003`). NUT runs there as a **netserver**:

- `usbhid-ups` driver, UPS name `apc` (`ups.conf`).
- `upsd` listens on 127.0.0.1 and 192.168.1.148, port 3493 (`upsd.conf`). Reading values needs no
  login, which is how `nut-exporter` in the monitoring stack works.
- `upsmon` is the primary: on low battery it shuts pvehost down (`upsmon.conf`).
- Users (`upsd.users`): `upsmon` (local, primary) and `homeassistant` (secondary: the Home Assistant NUT
  integration). Their passwords are only in `/etc/nut/upsd.users` on pvehost (backed up daily by
  `pve-config-export`), never in git: `upsd.users.example` has placeholders.

**Who can reach upsd.** upsd listens on 192.168.1.148:3493 and serves UPS values without a login; NUT 2.8
has no client ACL and Debian's upsd has no libwrap. `nut-guard.service` loads `nut-guard.nft`: its own
nftables table (`inet nut_guard`) that lets only pvehost itself and docker-prod (192.168.1.224:
nut-exporter and Home Assistant) reach port 3493 and drops everyone else. It has drop rules only (no accept),
so it can only narrow access, never open 3493 past another firewall; it touches nothing but that
port, never runs `flush ruleset` (`nftables.service` and its `/etc/nftables.conf` stay disabled), starts
before upsd at boot, and fails closed (no ExecStop: stopping the unit leaves the table in place). Installed by `ops/requests/2026-12-17-nut-guard.sh`. A new remote client
needs its address added there. `nft list table inet nut_guard` shows the drop counter.
Logins: `upsmon` (primary, could set forced shutdown) and `homeassistant` (secondary, read-only) have
random 24-character passwords.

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
