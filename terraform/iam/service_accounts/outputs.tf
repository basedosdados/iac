output "gsa_cloudsql" {
  value = google_service_account.gsa-cloudsql
}

output "gsa_metabase_backup" {
  value = google_service_account.gsa-metabase-backup
}
