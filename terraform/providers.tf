# Auth: PROXMOX_VE_API_TOKEN="terraform@pve!homelab=<uuid>" in the environment, never in a variable, so
# it can't land in state or a saved plan. The token starts with the PVEAuditor role (read-only): imports
# and plans work, and an apply that would change a container fails at the API (docs/terraform.md).
provider "proxmox" {
  endpoint = var.proxmox_endpoint
  insecure = true # PVE's self-signed certificate

  # No ssh block: nothing here needs SSH or root@pam yet. Bind mounts, idmap and the raw lxc.* lines
  # (USB/TUN/DRI passthrough) are root@pam-only, which is why containers.tf only reads them.
}
