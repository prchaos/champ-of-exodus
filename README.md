# Champ of Exodus

An Old School Runescape clan site built with:
- Next.js (App Router), React, TypeScript, Tailwind CSS, shadcn/ui
- Prisma + PostgreSQL
- Docker Compose for local development
- Terraform + GitHub Actions for GCP deployment

The public site (`frontend/`) has no sign-in. Event management lives in the
separate `events-admin/` service, which uses its own username + password +
TOTP (authenticator app) login. Discord OAuth sign-in and Discord event
announcements are planned but not implemented — see "Not Yet Implemented"
below.

## Repository Structure

- `frontend/` Next.js app — the public clan site: homepage (upcoming events),
  `/events`, and `/members` (roster from the Wise Old Man API). Reads events
  only; never creates or edits them.
- `events-admin/` Next.js app — separately-authenticated service for creating,
  editing and deleting events; writes to the same `Event` table `frontend/`
  reads. It owns that table's schema and migrations (`events-admin/prisma/events/`);
  `frontend/prisma/schema.prisma` only keeps a read-only mirror of it.
- `infra/terraform/` GCP infrastructure (Cloud SQL, Secret Manager, Cloud Run, GCS) for
  both services, in one Terraform state
- `.github/workflows/` CI/CD pipelines
- `scripts/` KMS secret encrypt/decrypt scripts, local dev helpers

## Local Prerequisites

- Docker Desktop
- Node.js 20 + npm (only needed to run tests or `npm run dev` outside Docker)

## Local Setup

No env file is required — `docker-compose.yml` supplies local defaults for
every variable (Postgres `postgres`/`postgres`, database `champ_of_exodus`,
`WOM_GROUP_ID=15387`, and dev-only events-admin session/TOTP keys). To
override any of them, put `POSTGRES_USER`, `POSTGRES_PASSWORD`,
`POSTGRES_DB`, `WOM_GROUP_ID`, `SESSION_SECRET` or `TOTP_ENCRYPTION_KEY` in a
gitignored `.env` at the repo root.

The quickest way to run everything (Postgres, both apps' migrations, both
apps):

```bash
bash scripts/run-local.sh
```

It tells you if no events-admin account exists yet; create one with
`make events-admin-seed-admin` in another terminal.

### Running only the frontend

```bash
make docker-up   # starts Postgres, applies migrations, runs the frontend
```

Visit `http://localhost:3000`. The homepage shows upcoming events, which are
created in events-admin (below).

### Running events-admin locally

1. Apply its migrations (both its own `events_admin` database and the
   shared `Event` table) and seed a first admin account:
   ```bash
   make events-admin-migrate
   make events-admin-seed-admin
   ```
2. Start it:
   ```bash
   make events-admin-up
   ```
3. Visit `http://localhost:3001`, sign in with the username/password you
   just seeded, and scan the QR code with Google Authenticator or Microsoft
   Authenticator to finish MFA enrollment.

## Local Testing

- Run unit tests (Vitest) inside either app: `cd frontend && npm install && npm test`
  (same for `events-admin/`).
- Browse the database with Prisma Studio. `make prisma-studio` runs on your
  host, so point it at the Docker Postgres explicitly:
  ```bash
  DATABASE_URL="postgresql://postgres:postgres@localhost:5432/champ_of_exodus?schema=public" make prisma-studio
  ```

### Database migrations

- `Event` table changes: edit `events-admin/prisma/events/schema.prisma`,
  create the migration there, and mirror the model change (no migration) in
  `frontend/prisma/schema.prisma`. Apply with `make events-admin-migrate`.
- Never run `prisma migrate dev` (or `make prisma-migrate`) for the `Event`
  model from `frontend/` — that would fork the migration history.

## Environment Variables

**frontend/**
- `DATABASE_URL` — Postgres connection string (Prisma)
- `WOM_GROUP_ID` — Wise Old Man group id the `/members` page pulls its roster from
- `NEXTAUTH_URL`, `NEXTAUTH_SECRET`, `AUTH_DISCORD_ID`, `AUTH_DISCORD_SECRET` —
  **not read by the app today.** Reserved for the planned Discord sign-in;
  Terraform still creates and injects them into Cloud Run, so they remain
  required in `secrets/prod.env` (see "Managing Secrets").

**events-admin/**
- `ADMIN_DATABASE_URL` — Postgres connection string for its own `events_admin` database
  (login credentials, MFA, audit log)
- `EVENTS_DATABASE_URL` — Postgres connection string into `champ_of_exodus`, scoped to
  just the `Event` table, used for create/edit/list
- `SESSION_SECRET` — random 32+ byte string used to encrypt the `iron-session` login cookie
- `TOTP_ENCRYPTION_KEY` — random 32+ byte string used to encrypt each admin's TOTP secret at rest

In production, all of the above flow through the KMS → Terraform → Secret
Manager pipeline described below, not a `.env` file — Cloud Run reads them
from Secret Manager at container start.

## One-Time Infrastructure Setup

Everything below is run **once**, by hand, before the first GitHub Actions
deploy — none of it is repeated by CI. All commands target the GCP project
`ashendeng-dev` unless noted.

1. **Enable required APIs**:
   ```bash
   gcloud services enable \
     run.googleapis.com artifactregistry.googleapis.com secretmanager.googleapis.com \
     storage.googleapis.com sqladmin.googleapis.com cloudkms.googleapis.com \
     iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
     cloudresourcemanager.googleapis.com --project=ashendeng-dev
   ```

2. **Terraform state bucket** (Terraform can't create the bucket it also
   uses as its own backend):
   ```bash
   gcloud storage buckets create gs://ashendeng-dev-tfstate \
     --project=ashendeng-dev --location=us-central1 --uniform-bucket-level-access
   gcloud storage buckets update gs://ashendeng-dev-tfstate --versioning
   ```

3. **Artifact Registry repository** (created manually, not by Terraform —
   the pipeline pushes to it *before* `terraform apply` runs, so it must
   already exist):
   ```bash
   gcloud artifacts repositories create champ-of-exodus \
     --project=ashendeng-dev --location=us-central1 --repository-format=docker
   ```

4. **KMS keyring + key** for encrypting production secrets:
   ```bash
   gcloud kms keyrings create champ-of-exodus --project=ashendeng-dev --location=us-central1
   gcloud kms keys create env-secrets \
     --project=ashendeng-dev --location=us-central1 --keyring=champ-of-exodus --purpose=encryption
   ```

5. **Workload Identity Federation** — lets GitHub Actions authenticate to
   GCP with no long-lived keys. Creates four service accounts:
   `champ-deploy` (the main pipeline: build/plan/apply/deploy),
   `champ-plan-readonly` (PR preview: plan only), `champ-run-sa` (the
   `champ-frontend` Cloud Run service's own minimal runtime identity), and
   `champ-events-admin-run-sa` (same, for `champ-events-admin` — kept
   separate so a compromised runtime identity on one service can't read the
   other's secrets).
   ```bash
   gcloud iam workload-identity-pools create github-pool \
     --project=ashendeng-dev --location=global --display-name="GitHub Actions Pool"

   gcloud iam workload-identity-pools providers create-oidc github-provider \
     --project=ashendeng-dev --location=global --workload-identity-pool=github-pool \
     --display-name="GitHub OIDC Provider" \
     --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
     --attribute-condition="assertion.repository=='prchaos/champ-of-exodus'" \
     --issuer-uri="https://token.actions.githubusercontent.com"

   gcloud iam service-accounts create champ-deploy --project=ashendeng-dev \
     --display-name="CI/CD deploy service account"
   gcloud iam service-accounts create champ-plan-readonly --project=ashendeng-dev \
     --display-name="CI/CD read-only plan service account"
   gcloud iam service-accounts create champ-run-sa --project=ashendeng-dev \
     --display-name="Cloud Run runtime service account"
   gcloud iam service-accounts create champ-events-admin-run-sa --project=ashendeng-dev \
     --display-name="events-admin Cloud Run runtime service account"

   # Note the project number printed here — you'll need it below and in
   # both .github/workflows/*.yml files (replace PROJECT_NUMBER).
   gcloud projects describe ashendeng-dev --format='value(projectNumber)'

   gcloud iam service-accounts add-iam-policy-binding \
     champ-deploy@ashendeng-dev.iam.gserviceaccount.com --project=ashendeng-dev \
     --role="roles/iam.workloadIdentityUser" \
     --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github-pool/attribute.repository/prchaos/champ-of-exodus"

   gcloud iam service-accounts add-iam-policy-binding \
     champ-plan-readonly@ashendeng-dev.iam.gserviceaccount.com --project=ashendeng-dev \
     --role="roles/iam.workloadIdentityUser" \
     --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github-pool/attribute.repository/prchaos/champ-of-exodus"
   ```
   (Requires `export PROJECT_NUMBER=<the number printed above>` in your shell first — the commands interpolate it via `$PROJECT_NUMBER`.)

6. **Grant IAM roles**:
   ```bash
   # champ-deploy
   for role in roles/run.admin roles/artifactregistry.writer roles/cloudsql.admin \
               roles/secretmanager.admin roles/storage.admin roles/iam.serviceAccountUser \
               roles/serviceusage.serviceUsageConsumer; do
     gcloud projects add-iam-policy-binding ashendeng-dev \
       --member="serviceAccount:champ-deploy@ashendeng-dev.iam.gserviceaccount.com" --role="$role"
   done

   # champ-plan-readonly
   # secretAccessor is required because `terraform plan` refreshes existing
   # google_secret_manager_secret_version resources before diffing, which
   # reads the live secret payload (secretmanager.versions.access) even
   # though plan never writes anything. This repo is public, and the PR
   # preview workflow's Workload Identity Federation binding matches on the
   # base repo name (not the fork), so a malicious PR can run as this SA —
   # treat champ-plan-readonly as having read access to all secrets in this
   # project, not as a purely metadata-only viewer.
   for role in roles/viewer roles/storage.objectViewer roles/secretmanager.secretAccessor; do
     gcloud projects add-iam-policy-binding ashendeng-dev \
       --member="serviceAccount:champ-plan-readonly@ashendeng-dev.iam.gserviceaccount.com" --role="$role"
   done

   # champ-run-sa
   for role in roles/cloudsql.client roles/secretmanager.secretAccessor; do
     gcloud projects add-iam-policy-binding ashendeng-dev \
       --member="serviceAccount:champ-run-sa@ashendeng-dev.iam.gserviceaccount.com" --role="$role"
   done

   # champ-events-admin-run-sa — only cloudsql.client (not modeled in
   # Terraform); its Secret Manager access is granted per-secret by
   # infra/terraform/secrets.tf's google_secret_manager_secret_iam_member.events_admin_runtime_access,
   # scoped to just its own four secrets rather than every secret in the project.
   gcloud projects add-iam-policy-binding ashendeng-dev \
     --member="serviceAccount:champ-events-admin-run-sa@ashendeng-dev.iam.gserviceaccount.com" \
     --role="roles/cloudsql.client"

   # Key-scoped KMS decrypt access (both deploy and plan-readonly need this)
   for sa in champ-deploy champ-plan-readonly; do
     gcloud kms keys add-iam-policy-binding env-secrets \
       --keyring=champ-of-exodus --location=us-central1 --project=ashendeng-dev \
       --member="serviceAccount:${sa}@ashendeng-dev.iam.gserviceaccount.com" \
       --role="roles/cloudkms.cryptoKeyDecrypter"
   done
   ```

7. **GitHub Environment (the "Deploy to Production?" gate)** — can't be
   created via YAML:
   - Repo → **Settings → Environments → New environment**, name it exactly
     `production`.
   - Under **Deployment protection rules**, enable **Required reviewers**
     and add yourself (and anyone else who should approve deploys).
   - Every deploy from now on pauses with a "Review deployments" button in
     the Actions run UI until approved.

8. **Fill in `PROJECT_NUMBER`** in both `.github/workflows/deploy.yml` and
   `.github/workflows/terraform-plan-preview.yml` with the value from step 5.

9. **events-admin extras**:
   - Set `events_admin_authorized_members` in `infra/terraform/terraform.tfvars`
     to the list of IAM members who should be able to reach the service (it is
     deliberately **not** public, unlike `champ-frontend`) — e.g.
     `["user:you@example.com"]`. Reach it locally via
     `gcloud run services proxy champ-events-admin --region=us-central1`, or
     grant your own account and open the Cloud Run URL directly.
   - After the first `terraform apply` creates `events_admin_events_writer`
     (see `infra/terraform/cloudsql.tf`), grant it exactly `Event` table
     access — Cloud SQL's Terraform provider doesn't model per-table GRANTs,
     so this is a one-time manual step against `champ_of_exodus`:
     ```sql
     REVOKE ALL ON SCHEMA public FROM events_admin_events_writer;
     GRANT CONNECT ON DATABASE champ_of_exodus TO events_admin_events_writer;
     GRANT USAGE ON SCHEMA public TO events_admin_events_writer;
     GRANT SELECT, INSERT, UPDATE, DELETE ON "Event" TO events_admin_events_writer;
     ```
   - Provision the first admin account by running
     `ADMIN_DATABASE_URL=<events-admin-database-url secret value> npx tsx events-admin/scripts/seed-admin.ts`
     against the deployed database (via `gcloud sql connect champ-postgres`
     or the Cloud SQL Auth Proxy) — there is no self-signup UI.

10. **Encrypt your production secrets** — see "Managing Secrets" below.

## Managing Secrets

Production secret values (`NEXTAUTH_SECRET`, `AUTH_DISCORD_ID`,
`AUTH_DISCORD_SECRET`, `DB_PASSWORD`, and the four `events-admin` secrets
below) never touch git in plaintext. They're KMS-encrypted locally and
decrypted only inside the GitHub Actions runner (after it authenticates via
Workload Identity Federation) or on your own machine.

1. Create `secrets/prod.env` (gitignored, **never commit this file**):
   ```
   NEXTAUTH_SECRET=...
   AUTH_DISCORD_ID=...
   AUTH_DISCORD_SECRET=...
   DB_PASSWORD=...
   EVENTS_ADMIN_DB_PASSWORD=...
   EVENTS_ADMIN_EVENTS_WRITER_PASSWORD=...
   EVENTS_ADMIN_SESSION_SECRET=...
   EVENTS_ADMIN_TOTP_ENCRYPTION_KEY=...
   ```
   Generate each `EVENTS_ADMIN_*` value with `openssl rand -hex 32` — hex, not
   base64, since the database passwords go inside connection strings.

   `NEXTAUTH_SECRET`, `AUTH_DISCORD_ID` and `AUTH_DISCORD_SECRET` aren't used
   by the app yet (Discord sign-in isn't built), but Terraform declares them
   as required variables, so they must be present. Until the Discord app
   exists, any non-empty placeholder works.
2. Encrypt it:
   ```bash
   make kms-encrypt-secrets
   ```
   This produces `secrets/prod.env.enc` (base64-encoded ciphertext) — commit
   *this* file.
3. To read the current values back (e.g. to update one):
   ```bash
   make kms-decrypt-secrets
   ```
   Reconstitutes `secrets/prod.env` locally. Re-encrypt and commit after
   editing.

`WOM_GROUP_ID` and `NEXTAUTH_URL` are **not** secret and are set directly
as plain Terraform variables in `infra/terraform/terraform.tfvars` instead
(see that file's comments — `nextauth_url` specifically can only be filled
in after your first successful deploy, once the Cloud Run URL is known).

## Production Deployment

Push to `main` and GitHub Actions takes it from there:

1. **Build, plan, push** (`build-plan` job, runs immediately) — builds
   **both** Docker images (`frontend/` and `events-admin/`), runs
   `terraform plan` (covering both services' resources, since they share one
   Terraform state) and posts it to the workflow run's summary, then pushes
   both images to Artifact Registry. Nothing production-facing changes yet.
2. **Deploy to Production?** — the pipeline pauses. Review the plan in the
   run summary, then approve in the Actions UI (`production` environment).
3. **Apply and deploy** (`approve-and-deploy` job) — applies exactly the
   reviewed Terraform plan, applies `events-admin`'s pending database
   migrations, then deploys `champ-frontend` followed by
   `champ-events-admin`. Both live URLs are printed in the run summary
   (`champ-events-admin`'s isn't publicly reachable — see "events-admin
   extras" above).

A second, read-only workflow (`terraform-plan-preview.yml`) runs on every
PR targeting `main` — shows what Terraform *would* do, never applies or
deploys, requires no approval.

Prerequisite: complete "One-Time Infrastructure Setup" above first — none
of this works against a project with no Terraform state bucket, Artifact
Registry repo, KMS key, or Workload Identity Federation set up yet.

## Not Yet Implemented

These appear in the schema, infrastructure or UI but aren't wired up:

- **Discord sign-in (NextAuth / Auth.js)** — the `Account`, `Session`,
  `User`, `VerificationToken` and `Rank` models in
  `frontend/prisma/schema.prisma` and the NextAuth/Discord secrets in
  Terraform are groundwork; `next-auth` isn't installed and the site has no
  login.
- **Posting events to Discord** — the "Discord" button on the events list is
  a placeholder (`handleDiscordPost` in
  `frontend/components/events/events-manager.tsx`), and
  `discord_webhook_secret_name` in `infra/terraform/variables.tf` is unused.
