# Runs `talosctl validate` on a machine config that a run of config.tftest.hcl rendered.
# The talos provider renders a config without validating it: a patch that Talos rejects
# on the node renders fine. Needs talosctl on the PATH.
terraform {
  required_version = ">= 1.13"

  # Not used here. Without them the mock_provider blocks of the test file resolve to
  # hashicorp/netbox and hashicorp/proxmox for this module
  required_providers {
    netbox = {
      source  = "e-breuninger/netbox"
      version = "~> 5.8"
    }
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.116.0"
    }
  }
}

variable "machine_configuration" {
  description = "Rendered machine config, the machine_configuration output of a run"
  type        = string
  sensitive   = true
}

variable "config_patches" {
  description = "Patches of one node's config apply, applied before the validation"
  type        = list(string)
  default     = []
  nullable    = false
}

variable "expected_labels" {
  description = "Every label the KubeNodeConfig of the patched config must have, and no others. Null checks none"
  type        = map(string)
  default     = null
}

locals {
  check_labels = var.expected_labels == null ? "" : join("\n", sort([for k, v in var.expected_labels : trimspace("${k}: ${v}")]))
}

# talosctl patches with the same library as Talos and the provider
resource "terraform_data" "patched" {
  count = length(var.config_patches) > 0 ? 1 : 0

  input            = { config = nonsensitive(var.machine_configuration), patches = join("\n---\n", var.config_patches), labels = local.check_labels, check = var.expected_labels == null ? "no" : "yes" }
  triggers_replace = [nonsensitive(var.machine_configuration), var.config_patches, local.check_labels, var.expected_labels == null]

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]
    command     = <<-EOT
      set -eu
      dir=$(mktemp -d)
      trap 'rm -f "$dir/config" "$dir/patch" "$dir/out"; rmdir "$dir"' EXIT
      printf '%s' "$MACHINE_CONFIGURATION" > "$dir/config"
      printf '%s\n' "$PATCHES" > "$dir/patch"
      talosctl machineconfig patch "$dir/config" --patch "@$dir/patch" --output "$dir/out"
      talosctl validate --mode metal --strict --config "$dir/out"
      [ "$CHECK_LABELS" = yes ] || exit 0
      labels=$(awk '/^---/ { node = 0; in_labels = 0 } /^kind: KubeNodeConfig$/ { node = 1 } /^[^ ]/ { in_labels = 0 } node && in_labels { sub(/^ +/, ""); gsub(/"/, ""); sub(/ +$/, ""); print } node && /^labels:/ { in_labels = 1 }' "$dir/out" | LC_ALL=C sort)
      [ "$labels" = "$LABELS" ] || { printf 'labels:\n%s\nexpected:\n%s\n' "$labels" "$LABELS"; exit 1; }
    EOT

    environment = {
      MACHINE_CONFIGURATION = self.input.config
      PATCHES               = self.input.patches
      LABELS                = self.input.labels
      CHECK_LABELS          = self.input.check
    }
  }
}

resource "terraform_data" "validate" {
  # The config holds the test secrets of the setup module only. Left sensitive, it would
  # hide what talosctl prints, which is the reason the validation failed
  input = nonsensitive(var.machine_configuration)

  # The validate runs share one state. A provisioner only runs on create, so a new config
  # has to replace the resource, or the second run would validate nothing
  triggers_replace = nonsensitive(var.machine_configuration)

  provisioner "local-exec" {
    interpreter = ["/bin/sh", "-c"]
    command     = "file=$(mktemp) && printf '%s' \"$MACHINE_CONFIGURATION\" > \"$file\" && talosctl validate --mode metal --strict --config \"$file\"; status=$?; rm -f \"$file\"; exit $status"

    environment = {
      MACHINE_CONFIGURATION = self.input
    }
  }
}
