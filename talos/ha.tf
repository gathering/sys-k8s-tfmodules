locals {
  ha_keys = var.ha == null ? [] : var.node_keys

  # Only keys of this pool: one map can serve every pool of a cluster
  ha_preferred_nodes = var.ha == null ? {} : { for key, host in var.ha.preferred_nodes : key => host if contains(var.node_keys, key) }
}

# HA owns the power state of the VM from here on: it starts the VM again after a shutdown
# from inside the guest, and restarts it on another host when its host fails. `started` is
# under ignore_changes on the VM, so the two do not fight
resource "proxmox_haresource" "this" {
  for_each = toset(local.ha_keys)

  resource_id  = "vm:${proxmox_virtual_environment_vm.this[each.key].vm_id}"
  state        = var.ha.state
  failback     = var.ha.failback
  max_restart  = var.ha.max_restart
  max_relocate = var.ha.max_relocate
  comment      = "${var.node_prefix}${each.key}. Managed by OpenTofu"

  # Destroyed before the config apply, so a reset on destroy (on_destroy) does not race
  # with HA starting the VM again
  depends_on = [talos_machine_configuration_apply.this]

  lifecycle {
    # resource_id alone would be an update in place, run after the old VM is deleted. Deleting
    # a VM removes its HA resource and empty rules in Proxmox, and the update then fails.
    # Replaced, the HA resource goes before the old VM and comes back for the new one
    replace_triggered_by = [proxmox_virtual_environment_vm.this[each.key].id]
  }
}

# Non-strict: the VM prefers the host and runs on any other while that host is down.
# Rule IDs are global to the Proxmox cluster, so each is named after its node. Takes the
# resource ID from the HA resource, so the rule goes first on destroy
resource "proxmox_harule" "this" {
  for_each = local.ha_preferred_nodes

  rule      = "${var.node_prefix}${each.key}"
  type      = "node-affinity"
  strict    = false
  nodes     = { (each.value) = 1 }
  resources = [proxmox_haresource.this[each.key].resource_id]
  comment   = "${var.node_prefix}${each.key} prefers ${each.value}. Managed by OpenTofu"

  lifecycle {
    # Replaced with its HA resource, for the same reason
    replace_triggered_by = [proxmox_haresource.this[each.key].id]

    # The format of a Proxmox config ID. node_prefix allows dots, a rule ID does not
    precondition {
      condition     = can(regex("^[A-Za-z][A-Za-z0-9_-]+$", "${var.node_prefix}${each.key}"))
      error_message = "The HA rule of a node is named after the node, and ${var.node_prefix}${each.key} is no valid Proxmox rule ID: letters, digits, hyphens and underscores only, starting with a letter."
    }
  }
}
