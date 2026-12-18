# Proxmox HA, with every provider mocked: which HA resources and rules exist and what they
# are configured with. Whether Proxmox accepts them, and how HA moves the VMs, needs a real
# cluster.

mock_provider "netbox" {
  mock_data "netbox_cluster" {
    defaults = {
      id = 7
    }
  }

  mock_data "netbox_device_role" {
    defaults = {
      id = 8
    }
  }

  mock_data "netbox_prefix" {
    defaults = {
      id = 77
    }
  }

  mock_resource "netbox_virtual_machine" {
    defaults = {
      id = "101"
    }
  }

  mock_resource "netbox_interface" {
    defaults = {
      id = "201"
    }
  }

  mock_resource "netbox_available_ip_address" {
    defaults = {
      id         = "301"
      ip_address = "2001:db8:0:1::abcd/64"
    }
  }
}

mock_provider "proxmox" {
  mock_data "proxmox_virtual_environment_nodes" {
    defaults = {
      names  = ["pve1", "pve2", "pve3"]
      online = [true, false, true]
    }
  }

  mock_resource "proxmox_virtual_environment_file" {
    defaults = {
      id = "local:snippets/mock.yaml"
    }
  }
}

# Its own VM ID for each node, so a rule wired to another node's VM shows
override_resource {
  target = proxmox_virtual_environment_vm.this["a"]
  values = {
    vm_id = 101
  }
}

override_resource {
  target = proxmox_virtual_environment_vm.this["b"]
  values = {
    vm_id = 102
  }
}

# Mocked as well: these tests are about addressing and placement, not about the rendered config
mock_provider "talos" {
  # The kubeconfig certificates are read as base64
  mock_resource "talos_cluster_kubeconfig" {
    defaults = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }
}

# The Kubernetes version the cluster runs, as the API answers it. A run that needs another
# answer overrides data.http.kubernetes_version
mock_provider "http" {
  mock_data "http" {
    defaults = {
      status_code   = 200
      response_body = "{\"gitVersion\": \"v1.37.1\"}"
    }
  }
}

variables {
  cluster_name          = "test"
  node_prefix           = "n-"
  type                  = "worker"
  node_keys             = ["a", "b"]
  cluster_ip            = "2001:db8::1"
  talos_version         = "v1.14.2"
  kubernetes_version    = "v1.37.1"
  netbox_node_prefix    = "2001:db8:0:1::/64"
  netbox_node_prefix_id = 42
  node_vlan_vid         = 100
  netbox_site_id        = 1
  pod_subnets           = ["2001:db8:42::/56"]
  service_subnets       = ["2001:db8:42:100::/112"]

  # Placeholders: the mocked talos provider does not read them
  talos_machine_secrets = {
    certs = {
      etcd               = { cert = "dGVzdA==", key = "dGVzdA==" }
      k8s                = { cert = "dGVzdA==", key = "dGVzdA==" }
      k8s_aggregator     = { cert = "dGVzdA==", key = "dGVzdA==" }
      k8s_serviceaccount = { key = "dGVzdA==" }
      os                 = { cert = "dGVzdA==", key = "dGVzdA==" }
    }
    cluster = { id = "dGVzdA==", secret = "dGVzdA==" }
    secrets = {
      bootstrap_token             = "abcdef.0123456789abcdef"
      secretbox_encryption_secret = "dGVzdA=="
    }
    trustdinfo = { token = "abcdef.0123456789abcdef" }
  }
  talos_client_configuration = {
    ca_certificate     = "dGVzdA=="
    client_certificate = "dGVzdA=="
    client_key         = "dGVzdA=="
  }
}

run "off_by_default" {
  assert {
    condition     = length(proxmox_haresource.this) == 0 && length(proxmox_harule.this) == 0
    error_message = "Without ha, no VM may be put under HA."
  }

  assert {
    condition     = output.vm_ids_by_key == { a = 101, b = 102 }
    error_message = "vm_ids_by_key must give the VM ID of every node by key."
  }
}

run "ha_with_preferred_nodes" {
  variables {
    # c is not in the pool: one map serves every pool of a cluster
    ha = { preferred_nodes = { a = "pve1", b = "pve2", c = "pve3" } }
  }

  assert {
    condition     = keys(proxmox_haresource.this) == ["a", "b"]
    error_message = "Every node of the pool must be an HA resource."
  }

  assert {
    condition = alltrue([for key, r in proxmox_haresource.this : alltrue([
      r.resource_id == "vm:${output.vm_ids_by_key[key]}",
      r.state == "started",
      r.failback == true,
      r.max_restart == null,
      r.max_relocate == null,
    ])])
    error_message = "The HA resources must be the VMs, started, with failback, and the cluster defaults for restarts and relocations."
  }

  assert {
    condition     = keys(proxmox_harule.this) == ["a", "b"]
    error_message = "Only the pool's keys in preferred_nodes may get a rule."
  }

  assert {
    condition = alltrue([
      proxmox_harule.this["a"].rule == "n-a",
      proxmox_harule.this["a"].type == "node-affinity",
      proxmox_harule.this["a"].strict == false,
      proxmox_harule.this["a"].nodes == tomap({ pve1 = 1 }),
      proxmox_harule.this["a"].resources == toset(["vm:101"]),
      proxmox_harule.this["b"].nodes == tomap({ pve2 = 1 }),
      proxmox_harule.this["b"].resources == toset(["vm:102"]),
    ])
    error_message = "Each rule must be named after its node, be a non-strict node-affinity rule for that VM, and prefer its host."
  }
}

run "ha_without_preferred_nodes" {
  variables {
    ha = { state = "stopped", failback = false, max_restart = 2, max_relocate = 1 }
  }

  assert {
    condition     = length(proxmox_haresource.this) == 2 && length(proxmox_harule.this) == 0
    error_message = "Without preferred_nodes the VMs must be HA resources without rules."
  }

  assert {
    condition = alltrue([
      proxmox_haresource.this["a"].state == "stopped",
      proxmox_haresource.this["a"].failback == false,
      proxmox_haresource.this["a"].max_restart == 2,
      proxmox_haresource.this["a"].max_relocate == 1,
    ])
    error_message = "The settings of ha must reach the HA resources."
  }
}

run "ha_state_is_validated" {
  command = plan

  variables {
    ha = { state = "running" }
  }

  expect_failures = [var.ha]
}

run "rule_id_is_checked" {
  command = plan

  variables {
    node_prefix = "n.x-"
    ha          = { preferred_nodes = { a = "pve1" } }
  }

  expect_failures = [proxmox_harule.this]
}
