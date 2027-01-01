# Read after creation, never look up an existing bucket for adoption.
data "cloudflare_r2_bucket" "observed" {
  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.backend.id

  lifecycle {
    postcondition {
      condition     = self.storage_class == "Standard"
      error_message = "The backend bucket must report Standard storage."
    }
  }
}
