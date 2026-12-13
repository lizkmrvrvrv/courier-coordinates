terraform {
  required_version = ">= 1.6.3"

  backend "s3" {}

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
  }
}
