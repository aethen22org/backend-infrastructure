resource "cloudflare_r2_bucket" "backend" {
  account_id    = var.account_id
  name          = var.bucket_name
  storage_class = "Standard"
  force_destroy = false
}

resource "cloudflare_r2_managed_domain" "backend" {
  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.backend.name
  enabled     = false
}
