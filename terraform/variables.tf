variable "proxmox_endpoint" {
  description = "Proxmox VE API endpoint."
  type        = string
  default     = "https://192.168.1.148:8006/"
}

variable "node_name" {
  description = "The Proxmox node the containers run on."
  type        = string
  default     = "pvehost"
}
