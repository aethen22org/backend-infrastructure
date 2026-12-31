output "bucket_id" {
  value = cloudflare_r2_bucket.backend.id
}

output "s3_endpoint" {
  value     = "https://${var.account_id}.r2.cloudflarestorage.com"
  sensitive = true
}

output "state_key" {
  value = "backend-infrastructure.tfstate"
}

output "secret_prefixes" {
  value = ["secrets/projects/", "secrets/bootstrap/"]
}

output "storage_class" {
  value = data.cloudflare_r2_bucket.observed.storage_class
}

output "public_access_enabled" {
  description = "Managed r2.dev access. The guard checks custom domains separately."
  value       = cloudflare_r2_managed_domain.backend.enabled
}
