terraform {
  required_version = ">= 1.13"

  required_providers {
    talos = {
      source  = "siderolabs/talos"
      version = "~> 0.12.0"
    }
    netbox = {
      source  = "e-breuninger/netbox"
      version = "~> 5.8"
    }
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.116.0"
    }
    fortios = {
      source  = "fortinetdev/fortios"
      version = "~> 1.26"
    }
    keycloak = {
      source  = "keycloak/keycloak"
      version = "~> 5.10"
    }
    poweradmin = {
      source  = "poweradmin/poweradmin"
      version = "~> 0.6.3"
    }
  }
}
