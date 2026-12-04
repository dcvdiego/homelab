# Proxmox host (pvehost)

## Proxmox VE 8 → 9 upgrade

PVE 8 reached end of life on 2026-08-31. Plan checked against the official guide
(https://pve.proxmox.com/wiki/Upgrade_from_8_to_9) and `pve8to9 --full` on 2026-10-24.

### Checker results (2026-10-24)

- `pve8to9 --full`: 0 failures. Warnings: pending updates (fixed), running guests (stop them in
  Phase B), removable bootloader not maintained by GRUB (fixed), no `intel-microcode` (fixed).
  Notice "unusual suite" = the third-party `deb.gierens.de stable` repo (eza): expected.
- `pbs3to4 --full` in CT 105: the "proxmox-backup package" FAIL is the known false positive for PBS
  in an LXC; NTP and GRUB warnings don't apply in a container.
- Containers: Ubuntu 22.04 / Debian 12 (systemd ≥ 249), so the cgroup v1 removal doesn't affect them.
- `/etc/sysctl.conf` is empty; `sshd_config` has no deprecated options.
- `lvm.conf`, `/etc/default/grub`, `chrony.conf`, `/etc/issue` differ from the package defaults:
  keep the local versions (`--force-confold`), then review the `.dpkg-dist` files.

### Phase A: prep (done 2026-10-24, no downtime)

| Step | State |
|---|---|
| `apt full-upgrade` on 8.4 (24 packages) | done, pve-manager 8.4.21 |
| `non-free-firmware` on the Debian lines of `/etc/apt/sources.list`, `intel-microcode` installed | done; backup `sources.list.bak-2026-10-24`; microcode loads at next reboot |
| Removable bootloader: `grub2/force_efi_extra_removable=true`, `apt install --reinstall grub-efi-amd64` | done; ESP backup `/root/esp-backup-2026-10-24.tar.gz`; boot entry 0000 `proxmox` (shim) first |
| NIC pinning: `pve-network-interface-pinning generate` (enp4s0 → `nic0`) | generated, **pending until the next reboot** (see below) |
| Fresh backups (all CTs to PBS + `pve-host-backup.service`) | **do right before Phase B** |

#### Pending NIC rename (applies at the next reboot, planned or not)

- `/usr/local/lib/systemd/network/50-pve-nic0.link`: matches the onboard NIC by MAC (only in that file, not here) → `nic0`.
- `/etc/network/interfaces.new`: `enp4s0` → `nic0` in `iface` and `bridge-ports` of `vmbr0`; swapped in at boot.
- Side effect: an empty `/etc/pve/sdn/controllers.cfg` (SDN unused).
- **Don't** "Apply Configuration" in the web UI's Network panel or run `ifreload -a` before that
  reboot: `nic0` doesn't exist until then, so the host would lose its network. "Revert" is safe.
- Undo before rebooting: delete the `.link` file, `/etc/network/interfaces.new` and the empty
  `controllers.cfg`. Backups: `/root/nic-pinning-backup-2026-10-24/`.

### Phase B: 8.4 → 9 (about 45–60 min downtime; needs physical console access)

1. Step 5 of Phase A: fresh backups. Re-run `pve8to9 --full` (expect only "running guests").
2. Sources to trixie in deb822 format (`.sources`), keep the gierens repo; `apt update`. Review before continuing.
3. Stop all containers.
4. `apt dist-upgrade` detached, `--force-confdef --force-confold`; check `dpkg --audit`.
5. Review `.dpkg-dist` files (`lvm.conf`, `grub`, `chrony.conf`, `sshd_config`) before rebooting.
6. Reboot. Check: `nic0` exists and is in `vmbr0`, host reachable, kernel, ZFS module/tools match,
   all onboot containers up, USB (`/dev/ttyUSB0` Zigbee, `/dev/ttyACM0` Thread) and `/dev/dri` in
   CT 101/201, SMB on CT 100, `pvesm status` (pbs-lxc), Prometheus targets, Kuma green.

### Phase C: PBS 3 → 4 (CT 105, about 15 min, backups only)

`apt full-upgrade` on 3.4 → `vzdump 105` to local `backups` storage → sources to trixie →
`dist-upgrade` → restart → test backup + `proxmox-backup-manager notification target test ntfy`.

### Phase D: later

`apt modernize-sources`, remove old kernels after a stable period, `zpool upgrade` only once a
rollback is no longer wanted. Then: move CT rootfs volumes to `zfspool` storage so vzdump can use
snapshot mode (see [backups.md](backups.md)).

## Power saving

Hardware: i3-13100 (4C/8T, 4.5 GHz boost) on an ASUS PRIME B760M-K, RTL8125 NIC, 2× NVMe, 2× SATA SSD, 2× HDD.

### Done (2026-11-22)

- **CPU policy**: `ops/pvehost/cpu-powersave.service` sets intel_pstate to `powersave` with EPP
  `balance_power` at boot. The PVE kernel defaults to `performance`, which pins EPP at 0. With HWP,
  intel_pstate's `powersave` still boosts under load; it is not the old fixed-lowest-clock governor
  ([kernel docs](https://kernel.org/doc/html/v7.0/admin-guide/pm/intel_pstate.html)). Measured with
  `turbostat` (package, 60 s, similar load): 24.9 W / 60 °C / 4.1 GHz → 17.2 W / 51 °C / 2.4 GHz.
  To check: `sort /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference | uniq -c`.
- `linux-cpupower` installed for `turbostat`:
  `turbostat --quiet --show Busy%,Bzy_MHz,PkgWatt,PkgTmp,Pkg%pc2,Pkg%pc6,Pkg%pc8 -i 60 -n 1`.

### Done (2026-11-29)

- **Package power limits**: the ASUS BIOS default was PL1 125 W / PL2 253 W. The same unit now sets
  Intel's i3-13100 spec (PL1 60 W base power, PL2 89 W max turbo power) through
  `/sys/class/powercap/intel-rapl:0` (MSR path only; there is no `intel-rapl-mmio` on this board; the
  MSR is unlocked and the kernel reports 60 W as the PL1 max). This only clips heat spikes: normal
  draw is 8–25 W. To check: `turbostat -n 1 -i 1 | grep "PKG Limit"`. Doing the same in the BIOS
  would make it independent of the OS.
- **NIC ASPM L1 tested, not kept.** With an automatic revert armed (`systemd-run --on-active=10min …`),
  `echo 1 > /sys/bus/pci/devices/0000:04:00.0/link/l1_aspm` brought no link errors or loss
  (router RTT 0.88 → 1.33 ms), but package C-states stayed at 0% and package power moved only
  8.4 → 7.8 W (within noise). The revert ran and restored `l1_aspm=0`.
- **Why package C-states stay at 0%:** not a BIOS limit (`pkg-cstate-limit=8 (unlimited)` in
  `MSR_PKG_CST_CONFIG_CONTROL`), not the iGPU (RC6 about 91% with Frigate decoding). The host is never
  idle on all cores at once (about 30% busy across 7 containers), which deep package states need.

### Container CPU pinning: don't set `cores:` on CT 101 or CT 104 (2026-11-29)

For a container, `cores` is a cpuset pin, not a quota ([PVE docs, CPU](https://pve.proxmox.com/pve-docs/chapter-pct.html)),
and `pvestatd` re-spreads the pins whenever a container starts. That caused two problems here:

- **Phantom CPUs in monitoring.** lxcfs lists `/proc/stat` rows up to the highest pinned host CPU.
  The rows for CPUs a container isn't pinned to have idle counters that never move, so node_exporter
  counted them as 100% busy. CT 104 (pinned to host CPU 4) showed 90–97% while really at about 50%, and
  CT 101 (pinned to 1,3–5) showed 60–67% instead of about 45%. The same symptom is reported in
  [this forum thread](https://forum.proxmox.com/threads/cpu-numbers-assigned-to-ct-container-are-no-longer-numbered-from-0.147877).
  It started when CT 201 restarted and the pins moved.
- **docker-prod boxed in.** Its 4 pinned CPUs ran at 40–50% while CPUs 0 and 2 idled at about 6%,
  so nightly peaks (Music Assistant analysis) crossed Komodo's 90% CPU alert threshold. Komodo opens an
  alert after two consecutive polls ≥ `cpu_warning` (default 90) and clears it 5 points below.

Fix: `pct set 101 --delete cores` and `pct set 104 --delete cores`, then restart each (changing
cores is not applied live). Both now see all 8 threads. Five minutes after the restarts, host, docker-prod
and docker-tower all read 25–27%. Inside an unpinned container, `/proc/stat` is the whole host's usage,
so Grafana and Komodo show real host load. For priority between containers use `cpuunits`; for a hard cap use
`cpulimit` (CPU time, no pinning). The other containers (100, 102, 105, 106, 201) still have `cores`
and are small. Unpin them too if their graphs look wrong. Config backups: `/root/{101,104}.conf.bak-2026-11-29`.

### Open (at the console)

- **BIOS** (names vary by version): unused onboard devices (audio, serial) off; optionally set PL1/PL2
  to 60/89 W there as well.

### Not doing

- `powertop --auto-tune`: it enables USB autosuspend, which can put the Zigbee coordinator to sleep,
  and it has been reported to raise power draw on PVE.
- HDD spindown: Frigate and the media apps touch the disks constantly.
- Forcing ASPM with `pcie_aspm=force` or `max_cstate` kernel parameters.
