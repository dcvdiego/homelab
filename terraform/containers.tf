# The LXCs on pvehost, as `pct config <vmid>` showed them on 2026-12-02 (memory of 101/102 re-read 2026-12-04).
#
# Phase 1 (this file): adopt, don't change. Every container has prevent_destroy, and the parts this
# provider can't safely manage yet are declared for documentation but listed in ignore_changes:
#   - mount_point: positional (mp0, mp1...), and changing a volume or host path *recreates* the container.
#     data:100/vm-100-disk-0.raw (the 14 TB data disk) belongs to CT 100 but is also mp0 of 101, 104 and
#     201; the provider warns against two containers on one volume. Host bind mounts need root@pam.
#   - device_passthrough: the provider doesn't document whether it needs root@pam.
#   - operating_system: the template a container was created from isn't recorded by Proxmox.
# Not visible to the API at all (root@pam only), so not here: the raw lxc.* lines on 101, 102 and 201
# (TUN, FUSE, Zigbee/Thread USB serial, /dev/dri). They stay in /etc/pve/lxc/<vmid>.conf.
#
# Keys are the Terraform addresses (ct["docker-prod"]): renaming one needs a `moved` block, or
# Terraform plans a destroy (which prevent_destroy then refuses).

locals {
  containers = {
    vault = {
      vm_id       = 100
      cores       = 2
      memory      = 1024
      swap        = 0
      rootfs_size = 32
      ipv4        = "192.168.1.172/24"
      startup     = { order = 1, up_delay = 15 }
      mount_points = [
        { volume = "data:100/vm-100-disk-0.raw", path = "/data", size = "14000G", backup = false },
        { volume = "flash-zfs:subvol-100-disk-0", path = "/docker", size = "128G", backup = true },
      ]
    }

    docker-prod = {
      vm_id       = 101
      memory      = 32768
      swap        = 0
      rootfs_size = 128
      ipv4        = "192.168.1.224/24"
      ipv6        = "auto"
      startup     = { order = 4 }
      hook_script = "local:snippets/disable-mcast-snooping.sh"
      mount_points = [
        { volume = "data:100/vm-100-disk-0.raw", path = "/data", size = "14000G", backup = false },
        { volume = "/flash/subvols/subvol-100-disk-0", path = "/docker", backup = false }, # bind mount
      ]
      devices = [
        { path = "/dev/dri/renderD128", gid = 108, mode = "0660" }, # QuickSync for Frigate
      ]
    }

    agents = {
      vm_id       = 102
      description = "AI agents box: herdr + collie + codexbar (repurposed from docker-dev)\n"
      cores       = 4
      memory      = 8192
      swap        = 2048
      rootfs_size = 32
      ipv4        = "192.168.1.226/24"
      dns_servers = ["192.168.1.248"]
    }

    # memory: 1536 until 2026-12-05, when CT 104 hit OOM at 01:30 (Renovate + pr-agent) and was raised
    # to 4096 by hand; the drift check caught it.
    docker-tower = {
      vm_id       = 104
      memory      = 4096
      swap        = 0
      rootfs_size = 20
      ipv4        = "192.168.1.248/24"
      startup     = { order = 3 }
      mount_points = [
        { volume = "data:100/vm-100-disk-0.raw", path = "/data", size = "14000G", backup = false },
        { volume = "/flash/subvols/subvol-100-disk-0", path = "/docker", backup = false }, # bind mount
      ]
    }

    pbs = {
      vm_id        = 105
      unprivileged = false
      cores        = 2
      memory       = 1024
      swap         = 512
      rootfs_size  = 20
      ipv4         = "192.168.1.251/24"
      startup      = { order = 2, up_delay = 10 }
      mount_points = [
        { volume = "data:105/vm-105-disk-1.raw", path = "/mnt/datastore", size = "3000G", backup = false },
      ]
    }

    warpgate = {
      vm_id       = 106
      description = "Warpgate SSH gateway: agents reach hosts only through it, root sessions need approval (homelab docs/agent-access.md)\n"
      tags        = ["agents"]
      memory      = 512 # cores: 1, which the provider reads back as no cpu block
      swap        = 256
      rootfs_size = 4
      ipv4        = "192.168.1.227/24"
      dns_servers = ["192.168.1.248"]
      dns_domain  = "homelab.lan"
      startup     = { order = 6 }
    }

    jellyfin = {
      vm_id        = 201
      tags         = ["proxmox-helper-scripts"]
      unprivileged = false # privileged: a helper-script install with raw device access (lxc.cgroup2.devices.allow: a)
      cores        = 2
      memory       = 2048
      swap         = 0
      rootfs_size  = 32
      ipv4         = "192.168.1.174/24"
      firewall     = false
      startup      = { order = 5 }
      mount_points = [
        { volume = "data:100/vm-100-disk-0.raw", path = "/data", size = "14000G", backup = false },
      ]
    }
  }

  gateway = "192.168.1.254"
}

resource "proxmox_virtual_environment_container" "ct" {
  for_each = local.containers

  node_name           = var.node_name
  vm_id               = each.value.vm_id
  description         = try(each.value.description, null)
  tags                = try(each.value.tags, [])
  unprivileged        = try(each.value.unprivileged, true)
  started             = true
  start_on_boot       = true
  hook_script_file_id = try(each.value.hook_script, null)

  dynamic "startup" {
    for_each = can(each.value.startup) ? [each.value.startup] : []
    content {
      order    = startup.value.order
      up_delay = try(startup.value.up_delay, null)
    }
  }

  # Only with cores > 1: unset (101, 104: all host cores) and 1 (106) both read back as no cpu block
  dynamic "cpu" {
    for_each = try(each.value.cores, 1) > 1 ? [each.value.cores] : []
    content {
      cores = cpu.value
    }
  }

  console {
    enabled   = true
    type      = "tty"
    tty_count = 2
  }

  memory {
    dedicated = each.value.memory
    swap      = each.value.swap
  }

  disk {
    datastore_id = "flash-zfs"
    size         = each.value.rootfs_size
  }

  dynamic "mount_point" {
    for_each = try(each.value.mount_points, [])
    content {
      volume = mount_point.value.volume
      path   = mount_point.value.path
      size   = try(mount_point.value.size, null)
      backup = mount_point.value.backup
    }
  }

  dynamic "device_passthrough" {
    for_each = try(each.value.devices, [])
    content {
      path = device_passthrough.value.path
      gid  = device_passthrough.value.gid
      mode = device_passthrough.value.mode
    }
  }

  features {
    nesting = true
  }

  network_interface {
    name     = "eth0"
    bridge   = "vmbr0"
    firewall = try(each.value.firewall, true)
  }

  initialization {
    hostname = each.key

    ip_config {
      ipv4 {
        address = each.value.ipv4
        gateway = local.gateway
      }
      dynamic "ipv6" {
        for_each = can(each.value.ipv6) ? [each.value.ipv6] : []
        content {
          address = ipv6.value
        }
      }
    }

    dynamic "dns" {
      for_each = can(each.value.dns_servers) ? [1] : []
      content {
        servers = each.value.dns_servers
        domain  = try(each.value.dns_domain, null)
      }
    }
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes = [
      mount_point,
      device_passthrough,
      operating_system,
      # Import doesn't record these; they exist only in Terraform's state, never in Proxmox
      vm_id,
      timeout_start,
    ]
  }
}
