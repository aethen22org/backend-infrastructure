terraform {
  required_version = ">= 1.10"

  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
  }
}

# Read CLOUDFLARE_API_TOKEN from the environment, including at saved-plan apply.
provider "cloudflare" {}
