# Cloud SQL PostgreSQL Module

variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
}

variable "instance_name" {
  description = "Name of the Cloud SQL instance"
  type        = string
}

variable "database_version" {
  description = "PostgreSQL version"
  type        = string
  default     = "POSTGRES_15"
}

variable "tier" {
  description = "Machine type tier"
  type        = string
  default     = "db-f1-micro"
}

variable "disk_size" {
  description = "Disk size in GB"
  type        = number
  default     = 10
}

variable "availability_type" {
  description = "Availability type (ZONAL or REGIONAL)"
  type        = string
  default     = "ZONAL"
}

variable "backup_enabled" {
  description = "Enable automated backups"
  type        = bool
  default     = true
}

variable "backup_start_time" {
  description = "Start time for backups (HH:MM format)"
  type        = string
  default     = "03:00"
}

variable "retained_backups" {
  description = "Number of backups to retain"
  type        = number
  default     = 7
}

variable "point_in_time_recovery_enabled" {
  description = "Point-in-time recovery from the transaction logs kept below. Needs backups on."
  type        = bool
  default     = false
}

variable "authorized_networks" {
  description = "List of authorized network CIDRs"
  type        = list(string)
  default     = []
}

variable "database_flags" {
  description = <<-EOT
    Postgres flags as name => value.

    ⚠️ Some flags — `max_connections` among them — RESTART the instance when
    changed. Applying a change here is a brief outage, not a no-op, so plan it
    like one.
  EOT
  type        = map(string)
  default     = {}
}

variable "ssl_mode" {
  description = "Which direct connections are accepted, e.g. ENCRYPTED_ONLY. Null leaves the live setting as it is."
  type        = string
  default     = null

  validation {
    condition     = var.ssl_mode == null ? true : contains(["ALLOW_UNENCRYPTED_AND_ENCRYPTED", "ENCRYPTED_ONLY"], var.ssl_mode)
    error_message = "The ssl_mode must be ALLOW_UNENCRYPTED_AND_ENCRYPTED or ENCRYPTED_ONLY."
  }
}

variable "deletion_protection_enabled" {
  description = "Google refuses to delete the instance from anywhere, the console and gcloud included. Terraform's own deletion_protection only stops Terraform. Unset means off: an apply turns off protection that was switched on in the console."
  type        = bool
  default     = null
}

variable "labels" {
  description = "Labels to apply to the instance"
  type        = map(string)
  default     = {}
}

resource "google_sql_database_instance" "main" {
  name                = var.instance_name
  database_version    = var.database_version
  region              = var.region
  project             = var.project_id
  deletion_protection = true

  settings {
    tier              = var.tier
    availability_type = var.availability_type
    disk_autoresize   = true
    disk_size         = var.disk_size
    disk_type         = "PD_SSD"
    edition           = "ENTERPRISE"
    pricing_plan      = "PER_USE"

    deletion_protection_enabled = var.deletion_protection_enabled

    # Empty map emits no blocks, so existing instances are a plan no-diff.
    dynamic "database_flags" {
      for_each = var.database_flags
      content {
        name  = database_flags.key
        value = database_flags.value
      }
    }

    backup_configuration {
      enabled                        = var.backup_enabled
      start_time                     = var.backup_start_time
      point_in_time_recovery_enabled = var.point_in_time_recovery_enabled
      transaction_log_retention_days = 7

      backup_retention_settings {
        retained_backups = var.retained_backups
        retention_unit   = "COUNT"
      }
    }

    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = var.ssl_mode

      dynamic "authorized_networks" {
        for_each = var.authorized_networks
        content {
          value = authorized_networks.value
        }
      }
    }

    user_labels = var.labels
  }
}

output "instance_name" {
  description = "Name of the Cloud SQL instance"
  value       = google_sql_database_instance.main.name
}

output "connection_name" {
  description = "Connection name for Cloud SQL proxy"
  value       = google_sql_database_instance.main.connection_name
}

output "public_ip_address" {
  description = "Public IP address of the instance"
  value       = google_sql_database_instance.main.public_ip_address
}

output "private_ip_address" {
  description = "Private IP address of the instance"
  value       = google_sql_database_instance.main.private_ip_address
}
