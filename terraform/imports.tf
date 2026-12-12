# Adopt the existing containers into state; nothing is created. Once `terraform apply` has recorded
# them, these blocks are no-ops and can stay as documentation (or be deleted).
import {
  for_each = local.containers
  to       = proxmox_virtual_environment_container.ct[each.key]
  id       = "${var.node_name}/${each.value.vm_id}"
}
