# Add IAM policy binding for Cloud SQL SA
# resource "google_project_iam_member" "cloudsql" {
#   project = var.project_id
#   role    = "roles/cloudsql.client"
#   member  = "serviceAccount:${var.gsa-cloudsql.email}"
# }

# Allow the Kubernetes service account to impersonate the Google
# service account by creating an IAM policy binding between the
# two. This binding allows the Kubernetes Service account to act
# as the Google service account.

# cloudsql
resource "google_service_account_iam_binding" "cloudsql" {
  service_account_id = var.gsa-cloudsql.name
  role               = var.role_iam_workload_identity_user

  members = [
    "serviceAccount:basedosdados-dev.svc.id.goog[cloud-sql-proxy/cloud-sql-access]",
    "serviceAccount:basedosdados-dev.svc.id.goog[cloud-sql-proxy/cloud-sql-proxy]",
    "serviceAccount:basedosdados-dev.svc.id.goog[cloud-sql-proxy-mysql/cloud-sql-access]",
  ]
}

# metabase-backup: permite que o KSA do CronJob personifique a GSA
resource "google_service_account_iam_binding" "metabase_backup" {
  service_account_id = var.gsa-metabase-backup.name
  role               = var.role_iam_workload_identity_user

  members = [
    "serviceAccount:basedosdados-dev.svc.id.goog[metabase/metabase-backup]",
  ]
}

# metabase-backup: permissão de escrita (só criar objeto, não listar/apagar)
# no bucket onde os dumps manuais do Cloud SQL também já ficam.
# Bucket não é gerenciado por este Terraform (criado manualmente antes),
# por isso o nome é literal em vez de referenciar um resource.
resource "google_storage_bucket_iam_member" "metabase_backup_writer" {
  bucket = "basedosdados-database-sql-dumps"
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${var.gsa-metabase-backup.email}"
}
