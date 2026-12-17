variable "project_id" {
  description = "Project ID for Cloud SQL."
}

variable "role_iam_workload_identity_user" {
  description = "IAM workload identity user role."
}

variable "gsa-cloudsql" {
  description = "GSA Cloud SQL"
}

variable "gsa-metabase-backup" {
  description = "GSA Metabase Postgres backup"
}
