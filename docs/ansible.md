# Ansible

`ansible/` manages the config **inside pvehost** that lives outside `/etc/pve`: packages, the ZFS ARC cap,
udev rules, and the systemd units and scripts that ops requests used to install by hand. The containers
themselves (memory, cores, network, …) are Terraform ([terraform.md](terraform.md)); compose stacks are Komodo.

The source files stay in `ops/pvehost/` (one copy, each with a comment saying what it is for); the role
only says where they go on the host.

| Managed | Source | On pvehost |
|---|---|---|
| Packages | `roles/pvehost/tasks/main.yml` | intel-microcode, linux-cpupower, prometheus-node-exporter(+collectors), sqlite3 |
| ZFS ARC 4 GiB | `ops/pvehost/zfs.conf` | `/etc/modprobe.d/zfs.conf` (also set live) |
| Zigbee/USB serial access | `ops/pvehost/99-usb-serial.rules` | `/etc/udev/rules.d/` |
| CPU power policy | `ops/pvehost/cpu-powersave.service` | `/etc/systemd/system/` ([proxmox.md](proxmox.md), Power saving) |
| Config export (off-site) | `ops/pvehost/pve-config-export/` | `/usr/local/sbin/`, `/etc/systemd/system/` ([backups.md](backups.md)) |
| Weekly host backup to PBS | `ops/pvehost/pve-host-backup/` | units only |

## Phases

1. **Adopt (now).** The files match the host as found; `--check --diff` reports what differs and nothing is
   written. Done when the check run reports `changed=0`.
2. **Apply.** Changes go through a PR to `ops/pvehost/` or the role, then a run without `--check`
   (owner watching, `pve-root`). Later: from the apply workflow, like the ops requests.
3. **More.** `pve-host-backup.sh` (it has `PBS_PASSWORD` inline: move that to `/root/homelab.env`
   first), apt sources, the pending NIC rename (`50-pve-nic0.link` matches a MAC; that stays
   out of this public repo), then the LXCs (base packages, Periphery, node_exporter) through `pct exec`.

## Running it

From the agents box, in `ansible/` (ansible-core pinned, nothing installed system-wide):

```sh
cd ~/homelab/ansible
uvx --from ansible-core==2.22.1 ansible-playbook site.yml --check --diff   # read-only
uvx --from ansible-core==2.22.1 ansible-playbook site.yml                  # applies (after the PR is merged)
```

The host is the `pve-root` alias, so the first connection waits for the owner's approval on the phone
(AGENTS.md, `pve-root`). Warpgate allows exec channels but no SFTP, so `ansible.cfg` sets pipelining and
`transfer_method = piped`. Lint before a PR: `uvx ansible-lint site.yml` (profile `production` passes).

When something on pvehost is changed by hand (an emergency, a `pve-root` session), put it into
`ops/pvehost/` in a PR in the same session; the next `--check` shows anything that was missed.
