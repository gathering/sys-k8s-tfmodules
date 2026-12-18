terraform {
  required_version = ">= 1.13"

  required_providers {
    fortios = {
      source  = "fortinetdev/fortios"
      version = "~> 1.26"
    }
  }
}
