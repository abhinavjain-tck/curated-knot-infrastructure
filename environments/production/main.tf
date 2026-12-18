# Production Environment - Main Configuration
# This environment uses the existing curated-knot-prod GCP project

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
  display_name = "Curated Knot API Service Account"
  roles = [
    "roles/cloudsql.client",
    "roles/secretmanager.secretAccessor",
    "roles/logging.logWriter",
    "roles/cloudtrace.agent",
    "roles/monitoring.metricWriter",
  ]

  depends_on = [google_project_service.apis]
}

# Grant storage.objectAdmin scoped to the uploads bucket only (not project-wide)
resource "google_storage_bucket_iam_member" "api_uploads_admin" {
  bucket = module.user_uploads.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${module.api_service_account.email}"

  depends_on = [module.api_service_account, module.user_uploads]
}

# Allow the API SA to sign its own blobs (required for GCS V4 signed URLs).
# Scoped to the SA itself, NOT project-wide.
resource "google_service_account_iam_member" "api_self_sign" {
  service_account_id = module.api_service_account.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${module.api_service_account.email}"

  depends_on = [module.api_service_account]
}

# Service Account for GitHub Actions
module "github_actions_service_account" {
  source = "../../modules/service-account"

  project_id   = var.project_id
  account_id   = "github-actions"
  display_name = "GitHub Actions Deployer"
  roles = [
    "roles/run.admin",
    "roles/iam.serviceAccountUser",
    "roles/artifactregistry.writer",
    "roles/storage.admin",
    "roles/iam.roleAdmin", # Required for Terraform to manage custom IAM roles
    # C7 needs both: uptime checks, alert policies and notification channels come
    # from monitoring.editor; the log-based metric behind the paralysis alert
    # needs logging.configWriter. Development's apply failed 403 on all three
    # before these were granted by hand, so production declares them up front.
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
  vpc_connector_cidr = "10.8.0.0/28"
  create_nat         = true
  nat_ip_count       = 1

  depends_on = [google_project_service.apis]
}

# Cloud SQL PostgreSQL
module "cloud_sql" {
  source = "../../modules/cloud-sql"

  project_id       = var.project_id
  region           = var.region
  instance_name    = "${local.name_prefix}-db"
  database_version = "POSTGRES_15"
  tier             = "db-f1-micro" # Match existing

  # C6: the default on a shared-core instance is 25, and the budget does not
  # close at 25 — API (max_instances x Prisma pool) + worker (Prisma + pg-boss)
  # + the superuser reserve already exceeds it, before apps/web's own
  # serverless draw. 50 leaves real headroom on 0.6 GB of RAM.
  #
  # ⚠️ Changing this RESTARTS the instance. Apply it deliberately.
  database_flags = {
    max_connections = "50"
    # No restart. Records every sign-in that worked, with its login, address and encryption. Failed ones are always recorded.
    # Read these before requiring encryption: they show whether anything still connects without it.
    log_connections = "on"
  }

  # Google refuses to delete the instance from anywhere, the console and gcloud included. No restart.
  deletion_protection_enabled = true

  disk_size           = 10 # Match existing
  availability_type   = "ZONAL"
  backup_enabled      = true
  retained_backups    = 14            # ≥ 14 days before live payments (D50, TR-REL-050)
  authorized_networks = ["0.0.0.0/0"] # Open for Vercel serverless access (see docs/05-security/database-security.md)
  labels              = {}            # No labels currently

  # PITR from the 7 days of transaction logs the module keeps (D50, TR-REL-050).
  # The tier stays shared-core at launch (D88 refines D50); apply this only after
  # development shows PITR works on db-f1-micro.
  point_in_time_recovery_enabled = true

  depends_on = [google_project_service.apis]
}

# Artifact Registry for Docker images
resource "google_artifact_registry_repository" "images" {
  location      = var.region
  repository_id = "${local.name_prefix}-images"
  description   = "Docker images for The Curated Knot" # Match existing
  format        = "DOCKER"
  project       = var.project_id

  labels = {} # No labels currently (will add in future)

  # Live: the policies below delete what they match. The 2026-11-13 dry run (702 of 766 API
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
      tag_prefixes = ["production-buildcache"]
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

# Cloud Run API Service
# NOTE: This currently manages the live production deployment
# The environment variable is set to "production" to match existing state
module "cloud_run_api" {
  source = "../../modules/cloud-run"

  project_id            = var.project_id
  region                = var.region
  service_name          = "${local.name_prefix}-api"
  image                 = "${var.region}-docker.pkg.dev/${var.project_id}/${local.name_prefix}-images/${local.name_prefix}-api:main"
  service_account_email = module.api_service_account.email
  vpc_connector_id      = module.networking.vpc_connector_id
  cloud_sql_connection  = module.cloud_sql.connection_name
  environment           = "production" # Keep as production to match existing state
  allowed_origins       = "https://thecuratedknot.com,https://admin.thecuratedknot.com"

  cpu = "1"
  # 1 GiB: photo processing (sharp, in confirmUpload) pushed 512 MiB over its
  # limit 9 times in 14 days (Nov 2026); each kill made the next requests wait
  # ~10 s for a new container. Develop stays at 512Mi: only the owner uses it.
  memory = "1Gi"
  # C6 connection budget — TERRAFORM OWNS THESE. The deploy workflow no
  # longer passes --min/--max-instances, so this is the single source of
  # truth. Before that fix TF said 20/1 and the workflow said 10/0, and the
  # live value was whichever ran last.
  #
  # The sum, against max_connections = 50:
  #   API      4 instances x 3 (Prisma default on 1 vCPU) = 12
  #   worker   3 (Prisma) + 5 (pg-boss MAX_POOL_SIZE)     =  8
  #   reserve  superuser                                  =  3
  #                                                    total 23  → 27 spare
  #
  # The spare is deliberate: apps/web opens its own Prisma pools from Vercel
  # serverless with no coordination and nobody has measured that draw yet.
  # Measure it before raising max_instances.
  max_instances = 4
  min_instances = 1 # Keep one warm — production cold starts are user-facing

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
    COMMS_PUBLIC_BASE_URL = "https://thecuratedknot.com"

    # Paid plans: Razorpay in LIVE mode. With this set, boot refuses a missing or
    # malformed Razorpay secret and any test key (ENVIRONMENT=production). Selling
    # stays off until the admin switches (bill_settings) are turned on; this only
    # gives the API a rail and somewhere to keep invoices.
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

    # Razorpay LIVE keys. The app repo's deploy-production.yml must pass the same
    # three (extra_secrets) BEFORE this is applied: a deploy without them drops
    # them, and the API refuses to boot because PAYMENT_RAILS is set above.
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

# Static Assets Bucket
module "static_assets" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-static-assets" # Match existing
  storage_class            = "STANDARD"
  versioning_enabled       = false       # Match existing
  public_access_prevention = "inherited" # Match existing state
  labels                   = {}          # No labels currently

  cors = [] # No CORS currently configured

  depends_on = [google_project_service.apis]
}

# User Uploads Bucket - Wedding images, profile photos, etc.
module "user_uploads" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-uploads"
  storage_class            = "STANDARD"
  versioning_enabled       = false
  public_access_prevention = "inherited" # Must be inherited for public_read
  public_read              = true        # Wedding images must be publicly viewable
  labels                   = local.labels

  cors = [
    {
      origin          = ["https://thecuratedknot.com", "https://www.thecuratedknot.com"]
      method          = ["PUT", "GET", "HEAD"]
      response_header = ["Content-Type", "Content-Length"]
      max_age_seconds = 3600
    }
  ]

  # No auto-delete lifecycle — wedding photos are permanent
  lifecycle_rules = []

  depends_on = [google_project_service.apis]
}

# Invoice and credit-note PDFs. Private: the API hands out short-lived signed
# URLs (the API account can already sign its own, see api_self_sign). No
# lifecycle rule: the app writes each PDF once and never again, and GST records
# must be kept for years, so nothing here deletes them.
module "fiscal_documents" {
  source = "../../modules/storage"

  project_id               = var.project_id
  location                 = upper(var.region)
  name                     = "${local.name_prefix}-fiscal-documents"
  storage_class            = "STANDARD"
  versioning_enabled       = false
  public_access_prevention = "enforced"
  labels                   = local.labels

  depends_on = [google_project_service.apis]
}

# The API and worker share the API service account, which has no project-wide
# storage role here (unlike development): give it this bucket only.
resource "google_storage_bucket_iam_member" "api_fiscal_documents_admin" {
  bucket = module.fiscal_documents.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${module.api_service_account.email}"

  depends_on = [module.api_service_account, module.fiscal_documents]
}

# ─── Cloud Run Comms Worker ────────────────────────────────────────────────
#
# The ONLY process that runs pg-boss (comms 02 §7.3). Same image as the API,
# different container command.
#
# `args` overrides the image's CMD and leaves its ENTRYPOINT (`dumb-init --`)
# in place on purpose: dumb-init forwards SIGTERM to node, and the worker's
# graceful drain — "deploy during an in-flight send: zero stranded rows" —
# depends on receiving it.
#
# TF owns the SHAPE; CI only pushes the image tag (C3). Do NOT add
# --set-secrets or --args to the deploy workflow for this service: unlike the
# API, whose secrets live in the workflow, the worker's live here.
module "cloud_run_worker" {
  source = "../../modules/cloud-run"

  project_id   = var.project_id
  region       = var.region
  service_name = "${local.name_prefix}-comms-worker"
  # Placeholder until the first worker deploy replaces it (C3), exactly as
  # development does. The :main image has no dist/worker.js until the comms
  # trunk reaches main, and a worker started on it crash-loops — with the DOWN
  # alert now working, that pages whoever owns the alert address.
  image                 = "gcr.io/cloudrun/hello"
  service_account_email = module.api_service_account.email
  vpc_connector_id      = module.networking.vpc_connector_id
  cloud_sql_connection  = module.cloud_sql.connection_name
  environment           = var.environment

  args = ["node", "dist/worker.js"]

  # Not an HTTP server beyond /health. Empty rather than making a
  # security-relevant variable optional for the two live API services.
  allowed_origins = ""

  # /health is public so Cloud Monitoring's uptime checkers can reach it.
  # Cloud Run IAM is per-SERVICE, not per-path, so the alternative is a
  # permanently-failing uptime check — an alert everyone learns to ignore,
  # which is the failure C7 exists to prevent.
  allow_unauthenticated = true

  # ⚠️ THE POINT OF A SEPARATE SERVICE. With cpu_idle = true Cloud Run
  # throttles a poller to ~1% CPU between requests, so the queue barely
  # drains (02 §7.3 records this as a known trap). This is the one setting
  # that must not be "optimised" back.
  cpu_idle = false

  # min = max = 1, both load-bearing. min 1 keeps the poller alive with no
  # inbound traffic; max 1 makes a second poller structurally impossible —
  # two would double the connection draw (C6) and split the ESP token bucket.
  min_instances = 1
  max_instances = 1

  cpu    = "1"     # cpu_idle=false requires >= 1 vCPU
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
    COMMS_PUBLIC_BASE_URL = "https://thecuratedknot.com"

    # Paid plans: the worker applies payments, renders invoice PDFs and re-reads
    # Razorpay, so it needs the same rail, keys and bucket as the API.
    PAYMENT_RAILS           = "razorpay-in"
    FISCAL_DOCUMENTS_BUCKET = module.fiscal_documents.name
  }

  # Names only — values live in Secret Manager, created out of band.
  # A referenced secret that does not exist fails the revision at CREATE time.
  # NOTE a malformed one does NOT: the worker boots green and every job fails
  # in a retry loop, so first-deploy verification must be a real send.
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

    # Razorpay LIVE keys, the same three as the API. Terraform alone sets these
    # (the worker's deploy only changes its image), so no workflow change is needed.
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

