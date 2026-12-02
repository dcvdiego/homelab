output "containers" {
  description = "VMID and LAN address of each container."
  value = {
    for name, ct in local.containers : name => {
      vm_id = ct.vm_id
      ipv4  = ct.ipv4
    }
  }
}
