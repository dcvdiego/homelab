terraform {
  required_version = ">= 1.11"

  # Partial config: the connection string comes from PG_CONN_STR and the password from PGPASSWORD
  # (docs/terraform.md), so nothing about the backend's credentials is in git.
  backend "pg" {}

  required_providers {
    proxmox = {
      source = "bpg/proxmox"
      # Pre-1.0: minor releases can change behaviour, so allow patch updates only; Renovate proposes bumps.
      version = "~> 0.125.0"
    }
  }
}
