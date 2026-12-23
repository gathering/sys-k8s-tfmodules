# Machine config rendering. The talos provider is real: its data sources render locally
# from the secrets the setup module generates. The config is a stream of documents: an
# assert picks the documents of one kind out of it by how each starts. Netbox and Proxmox are mocked. The Talos
# resources that talk to a node are overridden in each run, because a file-level override
# would also have to match the setup module.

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
  node_keys             = ["a"]
  cluster_ip            = "2001:db8::1"
  talos_version         = "v1.14.2"
  kubernetes_version    = "v1.37.1"
  netbox_node_prefix    = "2001:db8:0:1::/64"
  netbox_node_prefix_id = 42
  node_vlan_vid         = 100
  netbox_site_id        = 1
  pod_subnets           = ["2001:db8:42::/56"]
  service_subnets       = ["2001:db8:42:100::/112"]
  talos_inline_manifests = [
    { name = "extra", contents = "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: extra\n" },
  ]
}

run "setup" {
  module {
    source = "./tests/setup"
  }
}

# A new cluster has no API to read during the plan: the version is read during the apply,
# after the bootstrap, and the config does not wait for it. First after setup, while the
# state has no kubeconfig yet
run "new_cluster_config_is_known_during_the_plan" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = data.talos_machine_configuration.this.machine_configuration != ""
    error_message = "The config of a new cluster must be known during the plan."
  }
}

run "controlplane_without_oidc" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.type == "controlplane" && yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.certSANs == ["localhost", "2001:db8::1"]
    error_message = "Expected a control-plane machine config with the certificate SANs."
  }

  assert {
    condition     = output.config_patches == tolist(local.controlplane_config_patches) && data.talos_machine_configuration.this.config_patches == tolist(local.controlplane_config_patches)
    error_message = "Control planes must get the control-plane patches."
  }

  assert {
    condition     = [for kind in ["KubeFlannelCNIConfig", "KubePrismConfig", "KubeAPIServerConfig", "KubeNodeConfig"] : length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : d if startswith(d, "apiVersion: v1alpha1\nkind: ${kind}\n")])] == [0, 1, 1, 1]
    error_message = "No Flannel and KubePrism on are part of the design."
  }

  # A missing KubeProxyConfig is Talos's default, which runs kube-proxy: it must be there, off
  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d).enabled if startswith(d, "apiVersion: v1alpha1\nkind: KubeProxyConfig\n")] == [false]
    error_message = "No kube-proxy is part of the design: control planes need a KubeProxyConfig with enabled: false."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAPIServerConfig\n")][0].certExtraSANs == ["localhost", "2001:db8::1"] && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubePrismConfig\n")][0].port == 7445
    error_message = "The API server certificate must have the cluster address, and KubePrism its port."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeNetworkConfig\n")][0].podSubnets == ["2001:db8:42::/56"] && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeNetworkConfig\n")][0].serviceSubnets == ["2001:db8:42:100::/112"]
    error_message = "The pod and service subnets must replace the ones Talos generates."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: ResolverConfig\n")][0].nameservers == [{ address = "2606:4700:4700::64" }] && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: TimeSyncConfig\n")][0].ntp.servers == ["time.cloudflare.com"]
    error_message = "Nameservers and time servers must be set."
  }

  assert {
    condition     = contains(["168h", "168h0m0s"], [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: FilesystemTrimConfig\n")][0].interval)
    error_message = "Every node must be trimmed weekly, so space freed on the disks is freed in Ceph."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: ResolverConfig\n")][0].hostDNS == { enabled = true, forwardKubeDNSToHost = true }
    error_message = "The nameservers must be added to the resolver Talos generates, not replace it."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: DiscoveryServiceConfig\n")][*].endpoint == ["https://discovery.talos.dev:443/"]
    error_message = "The discovery service must be on with the default endpoint."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeNodeConfig\n")][0].taints == { "node-role.kubernetes.io/control-plane" = "NoSchedule" }
    error_message = "Control planes must keep the NoSchedule taint unless scheduling on them is allowed."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAuthenticationConfig\n")][0].configuration.jwt == []
    error_message = "No OIDC issuer expected with OIDC off."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][*].name == ["extra"]
    error_message = "With OIDC off, control planes must get talos_inline_manifests and no OIDC binding."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeletConfig\n")][0].config == {} && !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.kubelet)
    error_message = "Without kubelet_max_pods the kubelet must keep its own default."
  }

  assert {
    condition     = output.running_kubernetes_version == "v1.37.1" && length(data.http.kubernetes_version) == 1
    error_message = "A control-plane pool must read the version the cluster runs."
  }

  assert {
    condition     = output.kubeconfig != "" && output.talosconfig != ""
    error_message = "Control planes must output kubeconfig and talosconfig."
  }
}

# The talos provider renders a patch that Talos rejects on the node without an error, so
# the asserts cannot catch it. A validate run hands the config of the run before it to
# `talosctl validate`: only the latest run of the module is there to read from
run "validate_controlplane_defaults" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.controlplane_without_oidc.machine_configuration
  }
}

run "scheduling_on_control_planes" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets              = run.setup.machine_secrets
    talos_client_configuration         = run.setup.client_configuration
    type                               = "controlplane"
    allow_scheduling_on_control_planes = true
  }

  assert {
    condition     = [for d in [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeNodeConfig\n")] : { labels = d.labels, taints = try(d.taints, {}) }] == [{ labels = { "node-role.kubernetes.io/control-plane" = "" }, taints = {} }]
    error_message = "With scheduling allowed a control plane must have no taint and must not be kept out of load balancers."
  }
}

run "extra_cert_sans" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    extra_cert_sans            = ["api.test.example.org"]
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.certSANs == ["localhost", "2001:db8::1", "api.test.example.org"] && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAPIServerConfig\n")][0].certExtraSANs == ["localhost", "2001:db8::1", "api.test.example.org"]
    error_message = "extra_cert_sans must be in the certificates of the Talos API and the Kubernetes API."
  }
}

run "discovery_off" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    discovery_enabled          = false
  }

  assert {
    condition     = length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: DiscoveryServiceConfig\n")]) == 0
    error_message = "With discovery off there must be no discovery service."
  }
}

run "null_oidc_attributes_give_the_defaults" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc = {
      issuer_url      = "https://sso.example.org/realms/test"
      client_id       = "kubernetes"
      audiences       = null
      username_claim  = null
      username_prefix = null
      groups_claim    = null
      groups_prefix   = null
    }
  }

  assert {
    condition = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAuthenticationConfig\n")][0].configuration.jwt == [{
      issuer = {
        url                 = "https://sso.example.org/realms/test"
        audiences           = ["kubernetes"]
        audienceMatchPolicy = "MatchAny"
      }
      claimMappings = {
        username = { claim = "preferred_username", prefix = "oidc:" }
        groups   = { claim = "groups", prefix = "oidc:" }
      }
    }]
    error_message = "A null claim, prefix or audiences must give its default."
  }
}

run "controlplane_with_oidc" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", audiences = ["dashboard", "kubernetes"], username_prefix = "" }
  }

  assert {
    condition = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAuthenticationConfig\n")][0].configuration == {
      anonymous = {
        enabled    = true
        conditions = [{ path = "/livez" }, { path = "/readyz" }, { path = "/healthz" }]
      }
      jwt = [{
        issuer = {
          url                 = "https://sso.example.org/realms/test"
          audiences           = ["kubernetes", "dashboard"]
          audienceMatchPolicy = "MatchAny"
        }
        claimMappings = {
          username = { claim = "preferred_username", prefix = "" }
          groups   = { claim = "groups", prefix = "oidc:" }
        }
      }]
    }
    error_message = "Unexpected authentication configuration: client_id first, then the other audiences, the claims as given, and anonymous requests to the health endpoints only."
  }

  assert {
    condition     = !can([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAPIServerConfig\n")][0].extraArgs) && !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.files)
    error_message = "OIDC must not need API server arguments or files: Talos owns the authentication configuration."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][*].name == ["oidc-test-cluster-admin", "extra"]
    error_message = "Control planes must get the OIDC binding followed by talos_inline_manifests."
  }

  assert {
    condition     = yamldecode([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][0].manifest).subjects[0].name == "oidc:test-cluster-admin"
    error_message = "The binding must name the group with the default groups prefix."
  }
}

run "oidc_without_groups_claim" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", groups_claim = "" }
  }

  assert {
    condition     = keys([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAuthenticationConfig\n")][0].configuration.jwt[0].claimMappings) == ["username"]
    error_message = "Without a groups claim there must be no groups mapping."
  }
}

run "oidc_without_cluster_admin_binding" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", cluster_admin_binding = false }
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][*].name == ["extra"] && length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeAuthenticationConfig\n")][0].configuration.jwt) == 1
    error_message = "With cluster_admin_binding off, OIDC must stay on and only the binding must go."
  }
}

run "oidc_groups_prefix_names_the_group" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", groups_prefix = "* #" }
  }

  assert {
    condition     = yamldecode([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][0].manifest).subjects[0].name == "* #test-cluster-admin"
    error_message = "The binding must use groups_prefix, also when it needs quoting in YAML."
  }
}

run "oidc_without_groups_prefix" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", groups_prefix = "" }
  }

  assert {
    condition     = yamldecode([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\n")][0].manifest).subjects[0].name == "test-cluster-admin"
    error_message = "Without a groups prefix the binding must name the bare group."
  }
}

run "kubernetes_talos_api_access" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets       = run.setup.machine_secrets
    talos_client_configuration  = run.setup.client_configuration
    type                        = "controlplane"
    kubernetes_talos_api_access = { allowed_roles = ["os:etcd:backup"], allowed_kubernetes_namespaces = ["talos-backup"] }
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.features.kubernetesTalosAPIAccess == { enabled = true, allowedRoles = ["os:etcd:backup"], allowedKubernetesNamespaces = ["talos-backup"] }
    error_message = "Expected Talos API access for the role and the namespace."
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.certSANs == ["localhost", "2001:db8::1"] && yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.features.diskQuotaSupport == true
    error_message = "The patch must leave the rest of the machine document alone, the other features included."
  }
}

run "kubernetes_talos_api_access_needs_a_role" {
  command = plan

  variables {
    talos_machine_secrets       = run.setup.machine_secrets
    talos_client_configuration  = run.setup.client_configuration
    type                        = "controlplane"
    kubernetes_talos_api_access = { allowed_roles = [], allowed_kubernetes_namespaces = ["talos-backup"] }
  }

  expect_failures = [var.kubernetes_talos_api_access]
}

run "kubernetes_talos_api_access_needs_a_namespace" {
  command = plan

  variables {
    talos_machine_secrets       = run.setup.machine_secrets
    talos_client_configuration  = run.setup.client_configuration
    type                        = "controlplane"
    kubernetes_talos_api_access = { allowed_roles = ["os:etcd:backup"], allowed_kubernetes_namespaces = [] }
  }

  expect_failures = [var.kubernetes_talos_api_access]
}

run "etcd_metrics_listen_on_ipv6_by_default" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).cluster.etcd.extraArgs == { "listen-metrics-urls" = "http://[::]:2381" }
    error_message = "By default etcd must serve metrics on the IPv6 wildcard address, port 2381."
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).cluster.etcd.ca.crt != ""
    error_message = "The patch must leave the rest of the etcd section alone."
  }
}

run "etcd_listen_metrics_urls" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    etcd_listen_metrics_urls   = ["http://[::1]:2381", "http://[2001:db8:0:1::abcd]:2381"]
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).cluster.etcd.extraArgs == { "listen-metrics-urls" = "http://[::1]:2381,http://[2001:db8:0:1::abcd]:2381" }
    error_message = "Expected the URLs given, joined with a comma."
  }
}

run "etcd_listen_metrics_urls_off" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    etcd_listen_metrics_urls   = []
  }

  assert {
    condition     = !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).cluster.etcd.extraArgs)
    error_message = "Without URLs the etcd arguments must be left to Talos."
  }
}

run "etcd_listen_metrics_urls_must_be_urls" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    etcd_listen_metrics_urls   = ["[::]:2381"]
  }

  expect_failures = [var.etcd_listen_metrics_urls]
}

run "bind_addresses_are_ipv6_by_default" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeControllerManagerConfig\n")][0].extraArgs == { "bind-address" = "::" } && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeSchedulerConfig\n")][0].extraArgs == { "bind-address" = "::" }
    error_message = "By default kube-controller-manager and kube-scheduler must bind to the IPv6 wildcard address."
  }

  assert {
    condition     = startswith([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeControllerManagerConfig\n")][0].image, "registry.k8s.io/kube-controller-manager:") && startswith([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeSchedulerConfig\n")][0].image, "registry.k8s.io/kube-scheduler:")
    error_message = "The patches must leave the rest of both documents alone."
  }
}

run "bind_addresses" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets           = run.setup.machine_secrets
    talos_client_configuration      = run.setup.client_configuration
    type                            = "controlplane"
    controller_manager_bind_address = "0.0.0.0"
    scheduler_bind_address          = null
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeControllerManagerConfig\n")][0].extraArgs == { "bind-address" = "0.0.0.0" }
    error_message = "Expected kube-controller-manager to bind to the address given."
  }

  assert {
    condition     = !can([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeSchedulerConfig\n")][0].extraArgs)
    error_message = "With null the kube-scheduler arguments must be left to Talos."
  }
}

run "bind_address_must_be_a_wildcard" {
  command = plan

  variables {
    talos_machine_secrets           = run.setup.machine_secrets
    talos_client_configuration      = run.setup.client_configuration
    type                            = "controlplane"
    controller_manager_bind_address = "[::]"
    scheduler_bind_address          = "2001:db8:0:1::abcd"
  }

  expect_failures = [var.controller_manager_bind_address, var.scheduler_bind_address]
}

run "kubelet_max_pods" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    kubelet_max_pods           = 250
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeletConfig\n")][0].config == { maxPods = 250 } && !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.kubelet)
    error_message = "kubelet_max_pods must set maxPods in the KubeletConfig document, not in the v1alpha1 document: Talos 1.14 rejects kubelet config in both."
  }
}

run "kubelet_max_pods_on_workers" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_max_pods           = 250
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeletConfig\n")][0].config == { maxPods = 250 } && !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.kubelet)
    error_message = "kubelet_max_pods must reach workers too."
  }
}

run "validate_worker_with_kubelet_max_pods" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.kubelet_max_pods_on_workers.machine_configuration
  }
}

run "kubelet_max_pods_must_be_a_whole_number" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_max_pods           = 0.5
  }

  expect_failures = [
    var.kubelet_max_pods,
  ]
}

run "kubelet_image_gc" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_image_gc           = { high_threshold_percent = 75, low_threshold_percent = 65 }
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeletConfig\n")][0].config == { imageGCHighThresholdPercent = 75, imageGCLowThresholdPercent = 65 }
    error_message = "kubelet_image_gc must set both thresholds, and leave maxPods to the kubelet."
  }
}

run "validate_worker_with_kubelet_image_gc" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.kubelet_image_gc.machine_configuration
  }
}

run "kubelet_image_gc_with_max_pods" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_max_pods           = 250
    kubelet_image_gc           = { high_threshold_percent = 75, low_threshold_percent = 65 }
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeletConfig\n")][0].config == { maxPods = 250, imageGCHighThresholdPercent = 75, imageGCLowThresholdPercent = 65 }
    error_message = "kubelet_image_gc and kubelet_max_pods must end up in the same KubeletConfig document."
  }
}

run "kubelet_image_gc_low_must_be_below_high" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_image_gc           = { high_threshold_percent = 75, low_threshold_percent = 75 }
  }

  expect_failures = [
    var.kubelet_image_gc,
  ]
}

run "kubelet_image_gc_must_be_a_percentage" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubelet_image_gc           = { high_threshold_percent = 101, low_threshold_percent = 65 }
  }

  expect_failures = [
    var.kubelet_image_gc,
  ]
}

run "worker" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets              = run.setup.machine_secrets
    talos_client_configuration         = run.setup.client_configuration
    type                               = "worker"
    node_keys                          = ["a", "b"]
    oidc                               = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes" }
    allow_scheduling_on_control_planes = true
    kubernetes_talos_api_access        = { allowed_roles = ["os:etcd:backup"], allowed_kubernetes_namespaces = ["talos-backup"] }
  }

  assert {
    condition     = yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.type == "worker"
    error_message = "Expected a worker machine config."
  }

  assert {
    condition     = output.config_patches == tolist(local.worker_config_patches) && data.talos_machine_configuration.this.config_patches == tolist(local.worker_config_patches)
    error_message = "Workers must get the worker patches."
  }

  assert {
    condition     = !can(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).cluster.etcd)
    error_message = "Workers must not get the etcd metrics URLs: Talos rejects etcd config on a worker."
  }

  assert {
    condition     = [for kind in ["KubeAPIServerConfig", "KubeAuthenticationConfig", "KubeInlineManifestConfig", "KubeProxyConfig", "KubeFlannelCNIConfig", "KubeControllerManagerConfig", "KubeSchedulerConfig"] : length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : d if startswith(d, "apiVersion: v1alpha1\nkind: ${kind}\n")])] == [0, 0, 0, 0, 0, 0, 0]
    error_message = "Workers must not get what only control planes act on."
  }

  assert {
    condition     = alltrue([for patch in output.config_patches : !strcontains(patch, "oidc") && !strcontains(patch, "extra") && !strcontains(patch, "KubeNodeConfig")])
    error_message = "OIDC settings, talos_inline_manifests and the scheduling setting must only reach control planes."
  }

  assert {
    condition     = alltrue([for patch in output.config_patches : !strcontains(patch, "kubernetesTalosAPIAccess")]) && try(yamldecode(split("\n---\n", data.talos_machine_configuration.this.machine_configuration)[0]).machine.features.kubernetesTalosAPIAccess, null) == null
    error_message = "Talos API access from Kubernetes must only reach control planes: Talos rejects it on a worker."
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubeNetworkConfig\n")][0].podSubnets == ["2001:db8:42::/56"] && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: KubePrismConfig\n")][0].port == 7445 && length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: DiscoveryServiceConfig\n")]) == 1
    error_message = "Workers must keep the settings every node uses."
  }
}

run "validate_worker" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.worker.machine_configuration
  }
}

# A control plane on the version the cluster runs. Leaves a kubeconfig in the state for the
# runs below, as on a running cluster
run "kubernetes_version_matches_the_cluster" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = output.running_kubernetes_version == "v1.37.1"
    error_message = "The version must be read from the API."
  }
}

# The module never moves the Kubernetes version: a config built for another version than
# the cluster runs is refused, on control planes and on workers. A bump of
# kubernetes_version changes the config and so the snippet files: the plan must refuse it,
# not an apply that has already uploaded them
run "kubernetes_version_must_match_the_cluster" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    kubernetes_version         = "v1.38.0"
  }

  expect_failures = [
    talos_machine_configuration_apply.this,
  ]
}

run "kubernetes_version_must_match_the_cluster_on_workers" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    running_kubernetes_version = "v1.36.5"
  }

  expect_failures = [
    talos_machine_configuration_apply.this,
  ]
}

run "kubernetes_version_without_v_matches" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    kubernetes_version         = "1.37.1"
    running_kubernetes_version = "v1.37.1"
  }
}

# kubernetes_version_matches_the_cluster leaves a kubeconfig in the state, so the version
# is read during the plan
run "kubernetes_version_read_must_succeed" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  override_data {
    target = data.http.kubernetes_version
    values = {
      status_code   = 403
      response_body = "{}"
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  expect_failures = [
    talos_machine_configuration_apply.this,
  ]
}

run "skip_kubernetes_version_check" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets         = run.setup.machine_secrets
    talos_client_configuration    = run.setup.client_configuration
    type                          = "controlplane"
    kubernetes_version            = "v1.36.5"
    skip_kubernetes_version_check = true
  }

  assert {
    condition     = length(data.http.kubernetes_version) == 0 && output.running_kubernetes_version == null
    error_message = "With the check skipped the version must not be read."
  }
}

run "oidc_needs_issuer_client_id_and_username_claim" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    oidc                       = { issuer_url = "https://sso.example.org/realms/test", client_id = "" }
  }

  expect_failures = [
    var.oidc,
  ]
}

run "talos_version_before_1_14_is_rejected" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    talos_version              = "v1.13.2"
  }

  expect_failures = [
    var.talos_version,
  ]
}

run "talos_version_without_a_patch_version" {
  command = plan

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    talos_version              = "v1.14"
  }
}

run "api_vip_is_off_by_default" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
  }

  assert {
    condition     = length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: Layer2VIPConfig\n")]) == 0 && length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: LinkAliasConfig\n")]) == 0
    error_message = "Without api_vip_enabled the control planes must not take cluster_ip."
  }

  assert {
    condition     = yamldecode(nonsensitive(output.talosconfig)).contexts["test"].endpoints == ["2001:db8::1"]
    error_message = "With a load balancer the talosconfig must point at cluster_ip."
  }

  assert {
    condition     = length(netbox_ip_address.this) == 0
    error_message = "The address of a load balancer is not registered in Netbox by this module."
  }
}

run "api_vip" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1::10"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  assert {
    condition     = [for d in [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: Layer2VIPConfig\n")] : [d.name, d.link]] == [["2001:db8:0:1::10", "net0"]]
    error_message = "The control planes must hold cluster_ip, on the aliased interface."
  }

  assert {
    condition     = length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: LinkAliasConfig\n")]) == 1 && [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: LinkAliasConfig\n")][0].name == "net0"
    error_message = "The only interface must get the alias the VIP refers to."
  }

  assert {
    condition     = yamldecode(nonsensitive(output.talosconfig)).contexts["test"].endpoints == ["2001:db8:0:1::abcd"]
    error_message = "The talosconfig must point at the nodes: the VIP is gone when etcd is down."
  }

  assert {
    condition     = [for ip in netbox_ip_address.this : [ip.ip_address, ip.status, ip.dns_name]] == [["2001:db8:0:1::10/64", "active", "api.test.gathering.systems"]]
    error_message = "The VIP must be registered in Netbox."
  }
}

run "validate_api_vip" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.api_vip.machine_configuration
  }
}

run "api_vip_link" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1::10"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
    api_vip_link               = "ens18"
  }

  assert {
    condition     = [for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: Layer2VIPConfig\n")][*].link == ["ens18"] && length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: LinkAliasConfig\n")]) == 0
    error_message = "With api_vip_link the VIP must go on that interface, without an alias."
  }
}

run "api_vip_is_registered_as_netbox_writes_it" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:DB8:0:1:0::10"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  assert {
    condition     = netbox_ip_address.this[0].ip_address == "2001:db8:0:1::10/64"
    error_message = "Written another way than Netbox returns it, the address would show a change on every plan."
  }
}

run "api_vip_dns_name_is_checked" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1::10"
    cluster_name               = "my cluster"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  expect_failures = [netbox_ip_address.this]
}

run "api_vip_not_on_workers" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    cluster_ip                 = "2001:db8:0:1::10"
    api_vip_enabled            = true
  }

  assert {
    condition     = length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: Layer2VIPConfig\n")]) == 0 && length([for d in split("\n---\n", data.talos_machine_configuration.this.machine_configuration) : yamldecode(d) if startswith(d, "apiVersion: v1alpha1\nkind: LinkAliasConfig\n")]) == 0
    error_message = "Workers must not take the VIP."
  }

  assert {
    condition     = length(netbox_ip_address.this) == 0
    error_message = "A worker pool must not register the VIP: the control-plane pool does."
  }
}

run "api_vip_must_be_in_the_node_prefix" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  expect_failures = [var.api_vip_enabled]
}

run "api_vip_must_not_be_the_first_address" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1:0::"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  expect_failures = [var.api_vip_enabled]
}

run "api_vip_needs_talos_1_15" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    api_vip_enabled            = true
    cluster_ip                 = "2001:db8:0:1::10"
    talos_version              = "v1.14.9"
  }

  expect_failures = [var.api_vip_enabled]
}

run "api_vip_dns_name" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    api_vip_enabled            = true
    cluster_ip                 = "2001:db8:0:1::10"
    talos_version              = "v1.15.0"
    api_vip_dns_name           = "k8s.example.org"
  }

  assert {
    condition     = netbox_ip_address.this[0].dns_name == "k8s.example.org"
    error_message = "api_vip_dns_name must replace the default DNS name."
  }
}

run "api_vip_dns_name_with_a_trailing_dot" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    api_vip_enabled            = true
    cluster_ip                 = "2001:db8:0:1::10"
    talos_version              = "v1.15.0"
    api_vip_dns_name           = "k8s.example.org."
  }

  assert {
    condition     = netbox_ip_address.this[0].dns_name == "k8s.example.org."
    error_message = "api_vip_dns_name must replace the default DNS name."
  }
}

run "api_vip_is_ignored_on_workers_in_another_prefix" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    api_vip_enabled            = true
    talos_version              = "v1.14.2"
  }

  assert {
    condition     = length(netbox_ip_address.this) == 0
    error_message = "A worker pool must ignore api_vip_enabled, in another prefix too."
  }
}

run "worker_must_not_have_cluster_ip" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    cluster_ip                 = "2001:db8:0:1::abcd"
    talos_version              = "v1.14.2"
  }

  expect_failures = [proxmox_virtual_environment_vm.this]
}

run "a_single_node_may_have_cluster_ip" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1::abcd"
    talos_version              = "v1.14.2"
  }

  assert {
    condition     = length(netbox_ip_address.this) == 0
    error_message = "Without the VIP, cluster_ip may be the address of the only control plane."
  }
}

# The node address is in the state of the runs before, so the plan already fails
run "api_vip_must_not_be_a_node_address" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1:0::ABCD"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  expect_failures = [proxmox_virtual_environment_vm.this]
}

run "api_vip_must_not_be_the_gateway" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    cluster_ip                 = "2001:db8:0:1::1"
    api_vip_enabled            = true
    talos_version              = "v1.15.0"
  }

  expect_failures = [proxmox_virtual_environment_vm.this]
}

# Labels per node. The config of the pool does not have them: they are a patch on the config
# apply. The validate runs patch the config like the apply does, with the patch of node a
run "no_node_labels_by_default" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
  }

  assert {
    condition     = alltrue([for apply in talos_machine_configuration_apply.this : apply.config_patches == null])
    error_message = "Without node_labels no node may get a patch: the plan would show a change."
  }
}

run "node_labels_on_control_planes" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "controlplane"
    node_keys                  = ["a", "b"]
    node_labels = {
      a = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = "pve1" }
      b = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = "pve2" }
    }
  }

  assert {
    condition     = { for key, apply in talos_machine_configuration_apply.this : key => [for patch in apply.config_patches : yamldecode(patch)] } == { for key, zone in { a = "pve1", b = "pve2" } : key => [{ apiVersion = "v1alpha1", kind = "KubeNodeConfig", labels = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = zone } }] }
    error_message = "Each node must get its own labels and no others."
  }

  assert {
    condition     = !strcontains(data.talos_machine_configuration.this.machine_configuration, "topology.kubernetes.io")
    error_message = "The config of the pool must not have the labels of one node."
  }
}

run "validate_node_labels_on_control_planes" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.node_labels_on_control_planes.machine_configuration
    config_patches        = ["apiVersion: v1alpha1\nkind: KubeNodeConfig\nlabels:\n  topology.kubernetes.io/region: r1\n  topology.kubernetes.io/zone: pve1\n"]
    expected_labels = {
      "node-role.kubernetes.io/control-plane"                   = ""
      "node.kubernetes.io/exclude-from-external-load-balancers" = ""
      "topology.kubernetes.io/region"                           = "r1"
      "topology.kubernetes.io/zone"                             = "pve1"
    }
  }
}

run "node_labels_on_workers" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels = {
      a = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = "pve1" }
      b = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = "pve2" }
    }
  }

  assert {
    condition     = { for key, apply in talos_machine_configuration_apply.this : key => [for patch in apply.config_patches : yamldecode(patch)] } == { for key, zone in { a = "pve1", b = "pve2" } : key => [{ apiVersion = "v1alpha1", kind = "KubeNodeConfig", labels = { "topology.kubernetes.io/region" = "r1", "topology.kubernetes.io/zone" = zone } }] }
    error_message = "Each node must get its own labels and no others."
  }

  assert {
    condition     = !strcontains(data.talos_machine_configuration.this.machine_configuration, "topology.kubernetes.io")
    error_message = "The config of the pool must not have the labels of one node."
  }
}

run "validate_node_labels_on_workers" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.node_labels_on_workers.machine_configuration
    config_patches        = ["apiVersion: v1alpha1\nkind: KubeNodeConfig\nlabels:\n  topology.kubernetes.io/region: r1\n  topology.kubernetes.io/zone: pve1\n"]
    expected_labels = {
      "topology.kubernetes.io/region" = "r1"
      "topology.kubernetes.io/zone"   = "pve1"
    }
  }
}

run "node_labels_on_one_node" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels                = { a = { "topology.kubernetes.io/zone" = "pve1" }, b = {} }
  }

  assert {
    condition     = length(talos_machine_configuration_apply.this["a"].config_patches) == 1 && talos_machine_configuration_apply.this["b"].config_patches == null
    error_message = "Only a node with labels may get a patch."
  }
}

run "node_labels_needs_a_node_of_the_pool" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels                = { c = { "topology.kubernetes.io/zone" = "pve1" } }
  }

  expect_failures = [var.node_labels]
}

run "node_labels_rejects_a_null_value" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels                = { a = { "topology.kubernetes.io/zone" = null } }
  }

  expect_failures = [var.node_labels]
}

run "node_labels_rejects_an_invalid_value" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels                = { a = { "topology.kubernetes.io/zone" = "pve 1!" } }
  }

  expect_failures = [var.node_labels]
}

run "node_labels_null_is_no_labels" {
  command = plan

  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets      = run.setup.machine_secrets
    talos_client_configuration = run.setup.client_configuration
    type                       = "worker"
    node_keys                  = ["a", "b"]
    node_labels                = { a = null, b = { "topology.kubernetes.io/zone" = "pve1", "example.org/empty" = "" } }
  }

  assert {
    condition     = talos_machine_configuration_apply.this["a"].config_patches == null && length(talos_machine_configuration_apply.this["b"].config_patches) == 1
    error_message = "A node with null for its labels has none, and an empty value is a valid label."
  }
}

# Every option the module has that changes the config of a control plane, for the
# validation below
run "controlplane_with_everything" {
  override_resource {
    target = talos_machine_bootstrap.this
  }

  override_resource {
    target = talos_machine_configuration_apply.this
  }

  override_resource {
    target = talos_cluster_kubeconfig.this
    values = {
      kubernetes_client_configuration = { host = "https://[2001:db8::1]:6443", ca_certificate = "dGVzdA==", client_certificate = "dGVzdA==", client_key = "dGVzdA==" }
    }
  }

  variables {
    talos_machine_secrets              = run.setup.machine_secrets
    talos_client_configuration         = run.setup.client_configuration
    type                               = "controlplane"
    extra_cert_sans                    = ["api.test.example.org"]
    discovery_enabled                  = false
    allow_scheduling_on_control_planes = true
    oidc                               = { issuer_url = "https://sso.example.org/realms/test", client_id = "kubernetes", audiences = ["dashboard"] }
    kubernetes_talos_api_access        = { allowed_roles = ["os:etcd:backup"], allowed_kubernetes_namespaces = ["talos-backup"] }
    etcd_listen_metrics_urls           = ["http://[::]:2381"]
    controller_manager_bind_address    = "::"
    scheduler_bind_address             = "::"
    kubelet_max_pods                   = 250
  }
}

run "validate_controlplane_with_everything" {
  module {
    source = "./tests/validate"
  }

  variables {
    machine_configuration = run.controlplane_with_everything.machine_configuration
  }
}
