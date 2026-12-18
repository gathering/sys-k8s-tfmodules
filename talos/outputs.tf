output "cluster_name" {
  description = "Cluster Name"
  value       = var.cluster_name

  # Checked on an output because bootstrap and kubeconfig have no instance in an empty pool,
  # and the machine configuration data source must not carry a precondition
  precondition {
    condition     = var.type != "controlplane" || length(var.node_keys) > 0
    error_message = "A control-plane pool needs at least one node: give node_keys at least one key."
  }
}

output "nodes_by_key" {
  description = "Nodes as a map from node key to an object with `name` and `ip`. The keys and names are known at plan time"
  value       = { for i, key in var.node_keys : key => { name = "${var.node_prefix}${key}", ip = local.node_ips[i] } }
}

output "talosconfig" {
  description = "Talosctl config. Output only on type controlplane"
  sensitive   = true
  value       = var.type == "controlplane" ? data.talos_client_configuration.this.talos_config : ""
}

output "kubeconfig" {
  description = "Kubeconfig. Output only on type controlplane"
  sensitive   = true
  value       = local.bootstrap ? talos_cluster_kubeconfig.this[0].kubeconfig_raw : ""
}

output "config_patches" {
  description = "Config patches of the pool, one per configuration document. For a worker the settings every node uses; for a control plane also the control-plane settings and the inline manifests"
  value       = local.config_patches
}

output "machine_configuration" {
  description = "Rendered machine config of the pool, as uploaded in the snippet. Holds the cluster secrets"
  sensitive   = true
  value       = data.talos_machine_configuration.this.machine_configuration
}

output "running_kubernetes_version" {
  description = "Kubernetes version the cluster runs, read from the API by a control-plane pool. Pass it to the worker pools as `running_kubernetes_version`. Null when the check is skipped"
  value       = local.running_kubernetes_version
}

output "vm_ids_by_key" {
  description = "Proxmox VM ID of each node, by node key. Known after the VM is created"
  value       = { for key, vm in proxmox_virtual_environment_vm.this : key => vm.vm_id }
}
