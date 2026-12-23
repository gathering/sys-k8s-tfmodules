locals {
  kube_apiserver_port = 6443

  cluster_endpoint = "https://[${var.cluster_ip}]:${local.kube_apiserver_port}"

  cert_sans = concat(["localhost", var.cluster_ip], var.extra_cert_sans)

  oidc_enabled = var.oidc != null

  oidc_claim_mappings = local.oidc_enabled ? {
    username = { claim = var.oidc.username_claim, prefix = var.oidc.username_prefix }
    groups   = { claim = var.oidc.groups_claim, prefix = var.oidc.groups_prefix }
  } : {}

  # The group as kube-apiserver sees it: the groups claim value with the groups prefix in front
  oidc_admin_group = "${local.oidc_enabled ? var.oidc.groups_prefix : ""}${var.cluster_name}-cluster-admin"

  # The group is quoted only when YAML needs it. Quoting the default too would change the
  # rendered config and re-apply it on every control plane
  oidc_inline_manifests = local.oidc_enabled && try(var.oidc.cluster_admin_binding, false) ? [
    {
      name     = "oidc-${var.cluster_name}-cluster-admin"
      contents = <<-EOT
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: oidc-${var.cluster_name}-cluster-admin
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- apiGroup: rbac.authorization.k8s.io
  kind: Group
  name: ${can(regex("^[A-Za-z0-9][A-Za-z0-9:._-]*$", local.oidc_admin_group)) ? local.oidc_admin_group : jsonencode(local.oidc_admin_group)}
EOT
    }
  ] : []

  # The config is the one Talos generates for talos_version, with the documents below
  # patched in, one patch per document and in this order. A document with `$patch = "delete"`
  # takes the generated one out. The v1alpha1 document gets more patches on control
  # planes, for what workers must not get.

  # Only when set: a patch that is always there would re-apply the config on every node
  kubelet_config = {
    for name, value in {
      maxPods                     = var.kubelet_max_pods
      imageGCHighThresholdPercent = try(var.kubelet_image_gc.high_threshold_percent, null)
      imageGCLowThresholdPercent  = try(var.kubelet_image_gc.low_threshold_percent, null)
    } : name => value if value != null
  }
  kubelet_config_patches = length(local.kubelet_config) > 0 ? [
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeletConfig", config = local.kubelet_config }),
  ] : []

  # What every node gets
  node_config_patches = concat(
    [
      yamlencode({ machine = { certSANs = local.cert_sans } }),
      yamlencode({ apiVersion = "v1alpha1", kind = "ResolverConfig", nameservers = [for address in var.nameservers : { address = address }] }),
      yamlencode({ apiVersion = "v1alpha1", kind = "TimeSyncConfig", ntp = { servers = var.time_servers } }),
      # The config Talos 1.14 generates already has this document with the same interval:
      # set here so the weekly trim does not depend on the generated defaults
      yamlencode({ apiVersion = "v1alpha1", kind = "FilesystemTrimConfig", interval = "168h" }),
      yamlencode({ apiVersion = "v1alpha1", kind = "KubeNetworkConfig", podSubnets = var.pod_subnets, serviceSubnets = var.service_subnets }),
      var.discovery_enabled
      ? yamlencode({ apiVersion = "v1alpha1", kind = "DiscoveryServiceConfig", name = "default", endpoint = var.discovery_service_endpoint })
      : yamlencode({ apiVersion = "v1alpha1", kind = "DiscoveryServiceConfig", name = "default", "$patch" = "delete" }),
    ],
    local.kubelet_config_patches,
  )

  # Talos generates the node document of a control plane with the NoSchedule taint and a
  # label that keeps the node out of load balancers. A patch cannot take one label out,
  # so the document is replaced
  scheduling_config_patches = var.allow_scheduling_on_control_planes ? [
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeNodeConfig", "$patch" = "delete" }),
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeNodeConfig", labels = { "node-role.kubernetes.io/control-plane" = "" } }),
  ] : []

  # The patch replaces `configuration` as a whole, so `anonymous` repeats what Talos
  # generates: anonymous requests to the health endpoints only
  oidc_config_patches = local.oidc_enabled ? [
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeAuthenticationConfig"
      configuration = {
        anonymous = {
          enabled    = true
          conditions = [{ path = "/livez" }, { path = "/readyz" }, { path = "/healthz" }]
        }
        jwt = [{
          issuer = {
            url                 = var.oidc.issuer_url
            audiences           = distinct(concat([var.oidc.client_id], var.oidc.audiences))
            audienceMatchPolicy = "MatchAny"
          }
          # Without a groups claim the users are in no groups
          claimMappings = { for k, v in local.oidc_claim_mappings : k => v if v.claim != "" }
        }]
      }
    }),
  ] : []

  # Talos rejects this on a worker. It is part of the v1alpha1 machine document
  talos_api_access_config_patches = var.kubernetes_talos_api_access != null ? [
    yamlencode({ machine = { features = { kubernetesTalosAPIAccess = {
      enabled                     = true
      allowedRoles                = var.kubernetes_talos_api_access.allowed_roles
      allowedKubernetesNamespaces = var.kubernetes_talos_api_access.allowed_kubernetes_namespaces
    } } } }),
  ] : []

  # Talos rejects this on a worker too. It is part of the v1alpha1 cluster section
  etcd_metrics_config_patches = length(var.etcd_listen_metrics_urls) > 0 ? [
    yamlencode({ cluster = { etcd = { extraArgs = { "listen-metrics-urls" = join(",", var.etcd_listen_metrics_urls) } } } }),
  ] : []

  # Talos generates both with 127.0.0.1, where nothing can scrape them, and probes them on
  # localhost: only a wildcard address keeps the probes working. `::` also takes IPv4
  bind_address_config_patches = [
    for kind, address in {
      KubeControllerManagerConfig = var.controller_manager_bind_address
      KubeSchedulerConfig         = var.scheduler_bind_address
    } : yamlencode({ apiVersion = "v1alpha1", kind = kind, extraArgs = { "bind-address" = address } }) if address != null
  ]

  # A node that is left out or null has no labels
  node_labels = { for key in var.node_keys : key => try(length(var.node_labels[key]), 0) == 0 ? {} : var.node_labels[key] }

  # The control planes hold cluster_ip themselves: Talos elects one through etcd
  api_vip          = var.type == "controlplane" && var.api_vip_enabled
  api_vip_dns_name = var.api_vip_dns_name != null ? var.api_vip_dns_name : "api.${var.cluster_name}.${var.domain_name}"

  # The VMs have one network interface. Its name depends on the kernel arguments of the
  # template, so by default it gets an alias to refer to it by. `true` matches physical
  # interfaces only; with more than one Talos sets no alias, and api_vip_link is needed
  api_vip_config_patches = local.api_vip ? concat(
    var.api_vip_link == null ? [
      yamlencode({ apiVersion = "v1alpha1", kind = "LinkAliasConfig", name = "net0", selector = { match = "true" } }),
    ] : [],
    [
      yamlencode({ apiVersion = "v1alpha1", kind = "Layer2VIPConfig", name = var.cluster_ip, link = var.api_vip_link == null ? "net0" : var.api_vip_link }),
    ],
  ) : []

  # What only control planes get. No kube-proxy and no Flannel: the cluster brings its own CNI
  # with kube-proxy replacement. kube-proxy is turned off, not removed: without a
  # KubeProxyConfig document Talos falls back to v1alpha1's cluster.proxy, unset here, which
  # runs kube-proxy. Without a KubeFlannelCNIConfig document it falls back to cluster.network,
  # unset too, which runs no Flannel. One with no CNI name would bring Flannel back
  controlplane_config_patches = concat(
    local.node_config_patches,
    [
      yamlencode({ apiVersion = "v1alpha1", kind = "KubeAPIServerConfig", certExtraSANs = local.cert_sans }),
      yamlencode({ apiVersion = "v1alpha1", kind = "KubeProxyConfig", enabled = false }),
      yamlencode({ apiVersion = "v1alpha1", kind = "KubeFlannelCNIConfig", "$patch" = "delete" }),
    ],
    local.scheduling_config_patches,
    local.oidc_config_patches,
    local.talos_api_access_config_patches,
    local.etcd_metrics_config_patches,
    local.bind_address_config_patches,
    local.api_vip_config_patches,
    [
      for manifest in concat(local.oidc_inline_manifests, var.talos_inline_manifests) :
      yamlencode({ apiVersion = "v1alpha1", kind = "KubeInlineManifestConfig", name = manifest.name, manifest = manifest.contents })
    ],
  )

  # Null when there is nothing to compare with: the check is skipped, or a worker pool was
  # not given the version
  running_kubernetes_version = (
    var.skip_kubernetes_version_check ? null
    : local.bootstrap ? try(jsondecode(data.http.kubernetes_version[0].response_body).gitVersion, null)
    : var.running_kubernetes_version
  )

  # Checked by the config apply: a read that failed has no version to compare
  kubernetes_version_read_status = (
    local.bootstrap && !var.skip_kubernetes_version_check ? data.http.kubernetes_version[0].status_code : null
  )

  worker_config_patches = local.node_config_patches
  config_patches        = var.type == "controlplane" ? local.controlplane_config_patches : local.worker_config_patches
}

# No preconditions or postconditions here: with one, the data source is read during apply
# whenever something it references has a change pending, even when the value it uses is
# known. The config is then unknown at plan time, which replaces every snippet file and
# re-applies the config on every node. tests/pending_change.tftest.hcl checks this.
data "talos_machine_configuration" "this" {
  cluster_name       = var.cluster_name
  machine_type       = var.type
  cluster_endpoint   = local.cluster_endpoint
  machine_secrets    = var.talos_machine_secrets
  docs               = false
  examples           = false
  talos_version      = var.talos_version
  kubernetes_version = var.kubernetes_version

  config_patches = local.config_patches
}

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = var.talos_client_configuration
  # Not the VIP of Talos itself: it is gone when etcd or kube-apiserver is down, which is
  # when the Talos API is needed
  endpoints = local.api_vip ? local.node_ips : [var.cluster_ip]
  nodes     = local.node_ips
}

# We only bootstrap the first controlplane
resource "talos_machine_bootstrap" "this" {
  count = local.bootstrap ? 1 : 0

  node                 = local.node_ips[0]
  client_configuration = var.talos_client_configuration

  # Waits for all VMs of the pool: depends_on cannot pick the first key
  depends_on = [
    proxmox_virtual_environment_vm.this
  ]
}

# The version the cluster runs, from the API. The module never moves it: Kubernetes is
# upgraded with `talosctl upgrade-k8s`, and the config apply below refuses a config that is
# built for another version. On a new cluster the kubeconfig is unknown until bootstrap, so
# this is read during the apply, after the bootstrap; the retries wait up to about 10
# minutes for the API to come up. A plan while the API is down waits as long before the
# config apply refuses it.
# Read from the first node, like the kubeconfig: Talos puts the node addresses in the API
# server certificate, and the VIP comes from outside the module, so a plan that targets
# the module would not have it on a new cluster.
# No postcondition: with one, the read is put off to the apply whenever something it
# references has a change pending, and so is the check. The config apply checks the status.
# Not on the config data source: the config must not wait for the cluster
data "http" "kubernetes_version" {
  count = local.bootstrap && !var.skip_kubernetes_version_check ? 1 : 0

  url                = "https://[${local.node_ips[0]}]:${local.kube_apiserver_port}/version"
  ca_cert_pem        = base64decode(talos_cluster_kubeconfig.this[0].kubernetes_client_configuration.ca_certificate)
  client_cert_pem    = base64decode(talos_cluster_kubeconfig.this[0].kubernetes_client_configuration.client_certificate)
  client_key_pem     = base64decode(talos_cluster_kubeconfig.this[0].kubernetes_client_configuration.client_key)
  request_timeout_ms = 5000

  retry {
    attempts     = 60
    min_delay_ms = 5000
    max_delay_ms = 5000
  }
}

resource "talos_machine_configuration_apply" "this" {
  for_each = toset(var.node_keys)

  client_configuration        = var.talos_client_configuration
  machine_configuration_input = data.talos_machine_configuration.this.machine_configuration
  node                        = split("/", netbox_available_ip_address.this[each.key].ip_address)[0]
  apply_mode                  = var.apply_mode

  # What differs per node: the config itself is shared by the pool. The patch adds to the
  # labels Talos generates. Null and not an empty list, so a node without labels plans no change
  config_patches = length(local.node_labels[each.key]) == 0 ? null : [
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeNodeConfig", labels = local.node_labels[each.key] }),
  ]

  # Spelled out: the provider fails on an object that is unknown as a whole, which a
  # variable is during validate
  on_destroy = {
    graceful = var.on_destroy.graceful
    reset    = var.on_destroy.reset
    reboot   = var.on_destroy.reboot
  }

  lifecycle {
    # Ternaries, not ||: OpenTofu 1.8 evaluates both sides of ||
    precondition {
      condition     = local.kubernetes_version_read_status == null ? true : local.kubernetes_version_read_status == 200
      error_message = "Reading the Kubernetes version from ${try(data.http.kubernetes_version[0].url, "-")} returned HTTP ${coalesce(local.kubernetes_version_read_status, 0)}. Set skip_kubernetes_version_check = true to apply without the check."
    }

    precondition {
      condition     = local.running_kubernetes_version == null ? true : trimprefix(local.running_kubernetes_version, "v") == trimprefix(var.kubernetes_version, "v")
      error_message = "kubernetes_version is ${var.kubernetes_version}, but the cluster runs ${coalesce(local.running_kubernetes_version, "-")}. The module does not upgrade Kubernetes: upgrade with `talosctl upgrade-k8s`, one minor version at a time, then set kubernetes_version to the version the cluster runs."
    }
  }

  # Every VM must exist and, for control planes, etcd must be bootstrapped before config is applied
  depends_on = [
    proxmox_virtual_environment_vm.this,
    talos_machine_bootstrap.this
  ]
}

resource "talos_cluster_kubeconfig" "this" {
  count = local.bootstrap ? 1 : 0

  client_configuration = var.talos_client_configuration
  # For unknown reason this is super unstable when using the VIP (I guess that is technically not a node)
  # So using one of the node IPs directly
  node = local.node_ips[0]

  depends_on = [
    talos_machine_bootstrap.this
  ]
}
