# Development Environment - Main Configuration
# This environment uses the curated-knot-develop GCP project
# Lean configuration for development, demos, and testing

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

locals {
  name_prefix = "curated-knot"
  labels = {
    environment = var.environment
    managed-by  = "terraform"
    tested-at   = "2026-01-29" # Test change for /plan and /apply comment triggers
  }
}

# Enable required APIs
resource "google_project_service" "apis" {
  for_each = toset([
    "run.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "vpcaccess.googleapis.com",
    "artifactregistry.googleapis.com",
    "cloudbuild.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "storage.googleapis.com",
    # C7: the worker uptime check + log-based paralysis alert.
    "monitoring.googleapis.com",
  ])

  project = var.project_id
  service = each.value

  disable_on_destroy = false
}

# Service Account for API
module "api_service_account" {
  source = "../../modules/service-account"

  project_id   = var.project_id
  account_id   = "${local.name_prefix}-api"
  display_name = "Curated Knot API Service Account (Dev)"
  roles = [
    "roles/cloudsql.client",
    "roles/secretmanager.secretAccessor",
    "roles/logging.logWriter",
    "roles/cloudtrace.agent",
    "roles/monitoring.metricWriter",
    "roles/storage.objectAdmin", # GCS signed URL generation + object management
  ]

  depends_on = [google_project_service.apis]
}

# Allow the API SA to sign its own blobs (required for GCS V4 signed URLs).
# Scoped to the SA itself, NOT project-wide — prevents impersonation of other SAs.
resource "google_service_account_iam_member" "api_self_sign" {
  service_account_id = module.api_service_account.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${module.api_service_account.email}"

  depends_on = [module.api_service_account]
}

# Workload Identity Federation for GitHub Actions
# This enables GitHub Actions to authenticate to GCP without long-lived credentials
module "github_actions_workload_identity" {
  source = "../../modules/workload-identity"

  project_id        = var.project_id
  github_repository = "abhinavjain-tck/the-curated-knot"

  service_account_id           = "github-actions-dev"
  service_account_display_name = "GitHub Actions (Development)"
  service_account_roles = [
    "roles/run.admin",
    "roles/storage.admin",
    "roles/secretmanager.secretAccessor",
    "roles/iam.serviceAccountUser",
    "roles/iam.workloadIdentityPoolAdmin", # Required for Terraform to manage workload identity
    "roles/iam.roleAdmin",                 # Required for Terraform to manage custom IAM roles
    "roles/cloudsql.client",
    "roles/artifactregistry.writer",
    # C7 needs both: uptime checks, alert policies and notification channels come
    # from monitoring.editor; the log-based metric behind the paralysis alert
    # needs logging.configWriter. Granted by hand in development on 2026-09-17
    # after the apply failed 403 on all three — declared here so production does
    # not hit the same wall, and so the next person can see why they exist.
    "roles/monitoring.editor",
    "roles/logging.configWriter",
  ]

  depends_on = [google_project_service.apis]
}

# Networking (VPC Connector, NAT, Router)
module "networking" {
  source = "../../modules/networking"

  project_id         = var.project_id
  region             = var.region
  name_prefix        = local.name_prefix
  network            = "default"
  vpc_connector_cidr = "10.9.0.0/28" # Different CIDR from production
  # Development is used by one person to test before production. Its database accepts public
  # connections, so the connector (two always-on VMs) and the NAT gateway + static IP buy nothing.
  create_vpc_connector = false
  create_nat           = false

  depends_on = [google_project_service.apis]
}

# Cloud SQL PostgreSQL - LEAN DEVELOPMENT SPECS
module "cloud_sql" {
  source = "../../modules/cloud-sql"

  project_id       = var.project_id
  region           = var.region
  instance_name    = "${local.name_prefix}-db"
  database_version = "POSTGRES_15"
  tier             = "db-f1-micro" # Smallest tier (~$7/month) for development

  # C6: the default on a shared-core instance is 25, and the budget does not
  # close at 25 — API (max_instances x Prisma pool) + worker (Prisma + pg-boss)
  # + the superuser reserve already exceeds it, before apps/web's own
  # serverless draw. 50 leaves real headroom on 0.6 GB of RAM.
  #
  # ⚠️ Changing max_connections RESTARTS the instance. Apply it deliberately.
  database_flags = {
    max_connections = "50"
    # No restart. Records every sign-in that worked, with its login, address and encryption. Failed ones are always recorded.
    log_connections = "on"
  }

  # The instance is open to any address (see authorized_networks), so plain-text connections are refused.
  ssl_mode                    = "ENCRYPTED_ONLY"
  deletion_protection_enabled = true

  disk_size           = 10      # Minimal disk for dev
  availability_type   = "ZONAL" # No HA needed for dev
  backup_enabled      = true
  retained_backups    = 3             # Fewer backups for dev
  authorized_networks = ["0.0.0.0/0"] # Open for Vercel serverless access (see docs/05-security/database-security.md)
  labels              = local.labels

  # Tried here first: point-in-time recovery on a shared-core tier, before
  # production turns it on (monetization D88).
  point_in_time_recovery_enabled = true

  depends_on = [google_project_service.apis]
}

# Artifact Registry for Docker images
resource "google_artifact_registry_repository" "images" {
  location      = var.region
  repository_id = "${local.name_prefix}-images"
  description   = "Docker images for Curated Knot API (Development)"
  format        = "DOCKER"
  project       = var.project_id

  labels = local.labels

  # Live: the policies below delete what they match. The 2026-11-12 dry run (393 of 458 API
  # versions, all older than 30 days) left the deployed image, the buildx cache and the
  # children of kept multi-arch images alone.
  cleanup_policy_dry_run = false

  # A KEEP match always beats a DELETE match, so the deployed image and the buildx cache stay.
  cleanup_policies {
    id     = "keep-recent-versions"
    action = "KEEP"
    most_recent_versions {
      keep_count = 30
    }
  }

  cleanup_policies {
    id     = "keep-buildcache"
    action = "KEEP"
    condition {
      tag_state    = "TAGGED"
      tag_prefixes = ["development-buildcache"]
    }
  }

  # 30 days is our rollback window; images older than that are dead weight.
  cleanup_policies {
    id     = "delete-older-than-30-days"
    action = "DELETE"
    condition {
      older_than = "2592000s"
    }
  }

  depends_on = [google_project_service.apis]
}

# Cloud Run API Service - LEAN DEVELOPMENT SPECS
module "cloud_run_api" {
  source = "../../modules/cloud-run"

  project_id            = var.project_id
  region                = var.region
  service_name          = "${local.name_prefix}-api"
  image                 = "gcr.io/cloudrun/hello" # Placeholder until API is built
  service_account_email = module.api_service_account.email
  vpc_connector_id      = module.networking.vpc_connector_id
  cloud_sql_connection  = module.cloud_sql.connection_name
  environment           = var.environment
  allowed_origins       = "https://develop.thecuratedknot.com,https://develop-admin.thecuratedknot.com"
  allow_unauthenticated = true # Public access; app-level JWT auth handles authorization

  cpu    = "1"
  memory = "512Mi"
  # C6 connection budget — TERRAFORM OWNS THESE (see the production comment).
  #   API 3 x 3 = 9 + worker 8 + reserve 3 = 20, against max_connections = 50.
  max_instances = 3
  min_instances = 0 # Scale to zero when idle (SAVES MONEY!)

  env_vars = {
    # Without this the email module binds the STUB provider, which logs a send
    # and returns SENT without ever calling Resend. The API makes the SYNC
    # sends — password resets among them — so a staging reset reported success,
    # logged status SENT in 328 ms, and no mail existed at the provider.
    # The worker has carried these since it was created; the API never did.
    EMAIL_PROVIDER     = "resend"
    EMAIL_FROM_ADDRESS = "hello@send.thecuratedknot.com"
    EMAIL_FROM_NAME    = "The Curated Knot"
    GCS_BUCKET_NAME    = module.user_uploads.name
    GCS_PROJECT_ID     = var.project_id

    # Origin the unsubscribe links in marketing email point at. Boot fails
    # without it (assertCommsEnv).
    COMMS_PUBLIC_BASE_URL = "https://develop.thecuratedknot.com"

    # Paid plans: Razorpay in TEST mode. With this set, boot refuses a missing or
    # malformed Razorpay secret and any live key. The app's deploy keeps both
    # values (it merges env vars), so they are set only here.
    PAYMENT_RAILS           = "razorpay-in"
    FISCAL_DOCUMENTS_BUCKET = module.fiscal_documents.name
  }

  # ⚠️ This map and the app repo's `--set-secrets` list in
  # .github/workflows/_deploy-cloud-run.yml must hold the SAME set. Each one
  # REPLACES the whole set on the service, so anything missing from either is
  # deleted from the running revision by whichever ran last. The four entries
  # that used to be here left the other seven out, and a plan on production
  # showed terraform removing them — INTERNAL_API_SECRET (the web -> API
  # internal endpoint, which fails closed), SITE_ACCESS_SECRET (password
  # protected wedding sites, also fails closed) and the Slack webhooks.
  #
  secrets = {
    DATABASE_URL            = "database-url"
    PRISMA_DATABASE_URL     = "prisma-database-url"
    SENTRY_DSN              = "sentry-dsn"
    SLACK_WEBHOOK_COMMS_OPS = "slack-webhook-comms-ops"
    # The API's own comms code needs these: every send hashes the address with
    # the pepper (fails closed without it), the sync send path calls Resend, and
    # the webhook controller verifies signatures. They arrive with the comms
    # trunk; the secrets already exist in both projects.
    RESEND_API_KEY                    = "resend-api-key"
    RESEND_WEBHOOK_SECRET             = "resend-webhook-secret"
    COMMS_RECIPIENT_HASH_PEPPERS      = "comms-recipient-hash-peppers"
    API_JWT_SECRET                    = "api-jwt-secret"
    INTERNAL_API_SECRET               = "internal-api-secret"
    SITE_ACCESS_SECRET                = "site-access-secret"
    SLACK_WEBHOOK_USER_SIGNUP         = "slack-webhook-user-signup"
    SLACK_WEBHOOK_ONBOARDING_COMPLETE = "slack-webhook-onboarding-complete"
    SLACK_WEBHOOK_WEBSITE_PUBLISHED   = "slack-webhook-website-published"
    SLACK_WEBHOOK_RSVP_SUBMISSION     = "slack-webhook-rsvp-submitted"
    # develop's deploy workflow sets this; the comms trunk's copy does not, so
    # deploying that trunk would drop it. Tracked for the app repo, not here.
    SLACK_WEBHOOK_SUPPORT_TICKET = "slack-webhook-support-ticket"

    # Signs one-click unsubscribe links; boot fails without it. Keep in step with
    # the app repo's --set-secrets list, like every entry above.
    COMMS_UNSUBSCRIBE_SIGNING_KEYS = "comms-unsubscribe-signing-keys"

    # Razorpay test keys. The app repo's deploy-develop.yml passes the same three
    # (extra_secrets); without them there, the next deploy drops them and the API
    # refuses to boot because PAYMENT_RAILS is set above.
    RAZORPAY_KEY_ID          = "razorpay-key-id"
    RAZORPAY_KEY_SECRET      = "razorpay-key-secret"
    RAZORPAY_WEBHOOK_SECRETS = "razorpay-webhook-secrets"
  }

  depends_on = [
    google_project_service.apis,
    module.api_service_account,
    module.networking,
    module.cloud_sql,
    google_artifact_registry_repository.images,
  ]
}

# Static Assets Bucket - LEAN DEVELOPMENT SPECS
module "static_assets" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-dev-static-assets"
  storage_class            = "STANDARD"
  versioning_enabled       = false # No versioning needed for dev
  public_access_prevention = "enforced"
  labels                   = local.labels

  cors = [
    {
      origin          = ["https://develop.thecuratedknot.com", "https://develop-admin.thecuratedknot.com"]
      method          = ["GET", "HEAD"]
      response_header = ["Content-Type"]
      max_age_seconds = 3600
    }
  ]

  lifecycle_rules = [
    {
      action = {
        type = "Delete"
      }
      condition = {
        age = 90 # Auto-delete old dev assets after 90 days
      }
    }
  ]

  depends_on = [google_project_service.apis]
}

# User Uploads Bucket - Wedding images, profile photos, etc.
module "user_uploads" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-dev-uploads"
  storage_class            = "STANDARD"
  versioning_enabled       = false
  public_access_prevention = "inherited" # Must be inherited for public_read
  public_read              = true        # Wedding images must be publicly viewable
  labels                   = local.labels

  cors = [
    {
      origin          = ["http://localhost:3001", "https://develop.thecuratedknot.com"]
      method          = ["PUT", "GET", "HEAD"]
      response_header = ["Content-Type", "Content-Length"]
      max_age_seconds = 3600
    }
  ]

  lifecycle_rules = [
    {
      action = {
        type = "Delete"
      }
      condition = {
        age = 90 # Auto-delete old dev uploads after 90 days
      }
    }
  ]

  depends_on = [google_project_service.apis]
}

# Invoice and credit-note PDFs. Private: the API hands out short-lived signed
# URLs. No lifecycle rule, because the app writes each PDF once and never again,
# so deleting one would leave its invoice without a download.
module "fiscal_documents" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-dev-fiscal-documents"
  storage_class            = "STANDARD"
  versioning_enabled       = false
  public_access_prevention = "enforced"
  labels                   = local.labels

  depends_on = [google_project_service.apis]
}

# ─── Cloud Run Comms Worker ────────────────────────────────────────────────
#
# The ONLY process that runs pg-boss (comms 02 §7.3). Same image as the API,
# different container command.
#
# `args` overrides the image's CMD and leaves its ENTRYPOINT (`dumb-init --`)
# in place on purpose: dumb-init is what forwards SIGTERM to node, and the
# worker's graceful drain — "deploy during an in-flight send: zero stranded
# rows" — depends on receiving it.
#
# TF owns the SHAPE of this service; CI only pushes the image tag (C3). Do not
# add --set-secrets or --args to the deploy workflow for the worker: unlike the
# API, whose secrets live in the workflow, this service's secrets live here.
module "cloud_run_worker" {
  source = "../../modules/cloud-run"

  project_id            = var.project_id
  region                = var.region
  service_name          = "${local.name_prefix}-comms-worker"
  image                 = "gcr.io/cloudrun/hello" # CI replaces this (C3)
  service_account_email = module.api_service_account.email
  vpc_connector_id      = module.networking.vpc_connector_id
  cloud_sql_connection  = module.cloud_sql.connection_name
  environment           = var.environment

  args = ["node", "dist/worker.js"]

  # Not an HTTP server beyond /health. Empty rather than making a
  # security-relevant variable optional for the two live API services;
  # nothing the worker runs reads ALLOWED_ORIGINS.
  allowed_origins = ""

  # /health is public so Cloud Monitoring's uptime checkers can reach it.
  # Cloud Run IAM is per-SERVICE, not per-path, so the alternative is a
  # permanently-failing uptime check — an alert everyone learns to ignore,
  # which is the failure C7 exists to prevent. The route returns
  # {"status","role"} and nothing else; worker.ts 404s every other path.
  allow_unauthenticated = true

  # One instance, always. Two would mean two pg-boss pollers: double the
  # connection draw (C6) and two independent ESP token buckets instead of one.
  max_instances = 1

  # DEV ONLY: scale to zero and let the CPU throttle. Saves the standing cost,
  # and dev accepts late drains.
  #
  # ⚠️ This means dev exhibits the very throttling the worker exists to avoid,
  # so A7's "zero stranded rows on deploy" criterion is NOT verifiable here.
  # Verify that one locally against real Postgres, or flip these two values
  # temporarily for the verification window.
  min_instances = 0
  cpu_idle      = true

  cpu    = "1"
  memory = "512Mi" # Boots the full Nest DI container, same as the API

  # Serves only /health; 80 is meaningless for a non-server.
  max_request_concurrency = 1

  env_vars = {
    # Without this the email module binds the STUB provider: the worker would
    # drain the queue and send nothing while reporting success.
    EMAIL_PROVIDER     = "resend"
    EMAIL_FROM_ADDRESS = "hello@send.thecuratedknot.com"
    EMAIL_FROM_NAME    = "The Curated Knot"
    # StorageModule boots as part of AppModule.
    GCS_BUCKET_NAME = module.user_uploads.name
    GCS_PROJECT_ID  = var.project_id

    # Origin the unsubscribe links in marketing email point at. Boot fails
    # without it (assertCommsEnv).
    COMMS_PUBLIC_BASE_URL = "https://develop.thecuratedknot.com"

    # Paid plans: the worker applies payments, renders invoice PDFs and re-reads
    # Razorpay, so it needs the same rail, keys and bucket as the API.
    PAYMENT_RAILS           = "razorpay-in"
    FISCAL_DOCUMENTS_BUCKET = module.fiscal_documents.name
  }

  # Names only — values live in Secret Manager, created out of band.
  # A referenced secret that does not exist fails the revision at CREATE time,
  # which is the loud failure you want.
  secrets = {
    DATABASE_URL                 = "database-url"
    PRISMA_DATABASE_URL          = "prisma-database-url"
    SENTRY_DSN                   = "sentry-dsn"
    API_JWT_SECRET               = "api-jwt-secret"
    RESEND_API_KEY               = "resend-api-key"
    RESEND_WEBHOOK_SECRET        = "resend-webhook-secret"
    COMMS_RECIPIENT_HASH_PEPPERS = "comms-recipient-hash-peppers"
    SLACK_WEBHOOK_COMMS_OPS      = "slack-webhook-comms-ops"

    # Signs the one-click unsubscribe links the worker puts in marketing email;
    # boot fails without it.
    COMMS_UNSUBSCRIBE_SIGNING_KEYS = "comms-unsubscribe-signing-keys"

    # Razorpay test keys, the same three as the API.
    RAZORPAY_KEY_ID          = "razorpay-key-id"
    RAZORPAY_KEY_SECRET      = "razorpay-key-secret"
    RAZORPAY_WEBHOOK_SECRETS = "razorpay-webhook-secrets"
  }

  depends_on = [
    google_project_service.apis,
    module.api_service_account,
    module.networking,
    module.cloud_sql,
    google_artifact_registry_repository.images,
    module.user_uploads,
  ]
}

# ─── Worker Liveness Monitoring (comms C7) ─────────────────────────────────
#
# The one detection path that survives worker death: the reconciler and the
# FAILED-spike alert both run INSIDE the worker, so nothing in-process can
# report that the worker is gone.
module "worker_monitoring" {
  source = "../../modules/monitoring"

  project_id          = var.project_id
  environment         = var.environment
  worker_service_name = "${local.name_prefix}-comms-worker"
  # The uptime check's monitored_resource wants a bare host, no scheme.
  worker_host = replace(module.cloud_run_worker.service_url, "https://", "")
  alert_email = var.alert_email

  depends_on = [
    google_project_service.apis,
    module.cloud_run_worker,
  ]
}

