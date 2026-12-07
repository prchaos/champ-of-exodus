# CLAUDE.md

Website for an Old School RuneScape clan. There are two independent Next.js apps backed by one Postgres instance and deployed to GCP Cloud Run. `guidelines.md` holds the original product brief and coding standards (TSDoc on exported functions, Zod at boundaries, no `any`, mocked Prisma and fetch in tests). `development/*.md` holds planning notes for upcoming features (admin main menu, polls, boss randomiser) and is not yet committed.

## Layout

| Path | What it is |
|---|---|
| `frontend/` | Public clan site (port 3000). Pages: `/` (upcoming events), `/events`, `/members` (roster from the Wise Old Man API). **Read-only** for events. |
| `events-admin/` | Separately authenticated admin app (port 3001 locally, served on 3000 inside its container). Creates, edits and deletes events. |
| `infra/terraform/` | One Terraform state for both services: Cloud SQL, Secret Manager, Cloud Run, GCS bucket. |
| `.github/workflows/` | `deploy.yml` runs on push to `main` (build, plan, a manual `production` approval, then apply, migrate and deploy). `terraform-plan-preview.yml` runs on PRs and only plans. |
| `scripts/` | KMS encrypt/decrypt of secrets, `generate-tfvars-json.sh`, `run-local.sh`, and `init-db/` (creates the `events_admin` DB in local Postgres). |

The two apps have separate `package.json` files and `node_modules`. There is no workspace, so run npm commands inside each app directory. Stack in both apps: Next 14.2 App Router, React 18, TypeScript, Tailwind with shadcn/ui (`components/ui`), Prisma 5, Zod and Vitest. Both use the import alias `@/` for the app root.

## Commands

```bash
# Full local stack (Postgres, migrations for both apps, both apps)
bash scripts/run-local.sh            # or: make docker-up / make events-admin-up
make db-up                           # Postgres only (localhost:5432, postgres/postgres)
make events-admin-migrate            # runs events-admin/scripts/migrate.sh in a container
make events-admin-seed-admin         # interactive: creates an admin login (there is no signup UI)
make prisma-studio                   # browse the frontend DB

# Per app (cd frontend or cd events-admin)
npm run dev | build | lint
npm test                             # vitest run, node env, matches **/*.test.ts
npx vitest run path/to/file.test.ts  # run a single test file
```

There are very few tests so far: only `frontend/lib/wiseoldman/group.test.ts`.

## Architecture: the details that matter

### Databases and who owns the `Event` table
- Postgres holds two databases. `champ_of_exodus` stores clan data, including `Event`. `events_admin` stores admin users, login attempts and the audit log.
- `events-admin` has **two Prisma schemas and two generated clients**:
  - `prisma/admin/schema.prisma` uses `ADMIN_DATABASE_URL` and is exposed as `adminPrisma`.
  - `prisma/events/schema.prisma` uses `EVENTS_DATABASE_URL` and is exposed as `eventsPrisma`.
  - Both clients are generated into `lib/generated/`, which is gitignored and rebuilt by `postinstall` (`npm run prisma:generate`).
- **`events-admin/prisma/events/` is the source of truth for `Event` migrations.** `frontend/prisma/schema.prisma` keeps a read-only mirror of `Event`/`EventType`:
  - To change `Event`, edit both schemas.
  - Create the migration only under `events-admin/prisma/events/migrations`.
  - Never run `prisma migrate dev` for `Event` in `frontend/`.
- In production, events-admin connects to `champ_of_exodus` as `events_admin_events_writer`. That user has hand-granted `SELECT/INSERT/UPDATE/DELETE` on `"Event"` **only**, because Terraform can't model per-table grants (see README "events-admin extras"). Any new table events-admin must write in `champ_of_exodus` (for example polls) needs a manual `GRANT` in production. Migrations run in CI as `champ_app`, the table owner, not as the writer user.
- There are no cross-database foreign keys. `AdminAuditLog.eventId` and the event name are denormalized.
- `Event.createdBy` holds the admin's username. It is set on create and deliberately never updated, and the frontend homepage shows it as "Posted by".

### events-admin authentication
- Login is password → TOTP:
  - `lib/actions/auth.ts` checks the password (bcrypt), rate-limits attempts by username and IP (`AdminLoginAttempt`), and sets a short-lived **pending** iron-session cookie.
  - The admin then either enrolls a TOTP secret (QR code) or verifies a code.
  - Only `establishSession()` creates the real `events_admin_session` cookie.
- TOTP secrets are AES-256-GCM encrypted at rest with `TOTP_ENCRYPTION_KEY` (`lib/auth/crypto.ts`).
- The 15-minute idle timeout is **enforced in `middleware.ts`** (matcher `/dashboard/:path*`), which is the only place `lastActivityAt` gets refreshed. `IdleTimeoutProvider` on the client exists only for UX.
- Every mutating Server Action must call `requireSession()` (built on `getValidSession()`) and `writeAuditLog(...)`. Follow the pattern in `lib/actions/events.ts`.
- Secrets are read lazily inside functions (see `getSessionOptions`), so `next build` works without env vars. Keep it that way.
- `next.config.mjs` allows `localhost:8080`/`127.0.0.1:8080` as Server Actions origins so the app works through `gcloud run services proxy`.

### frontend
- Pages that query the DB export `dynamic = "force-dynamic"`, because Docker builds have no reachable DB.
- Wise Old Man calls go through `lib/wiseoldman/` with Zod-validated responses and a fetch timeout. `WOM_GROUP_ID` defaults to 15387 in docker-compose.
- NextAuth/Discord sign-in is *not* implemented. `next-auth` isn't a dependency, and auth was removed in "Decouple events code from auth". The NextAuth models in the frontend schema, the Discord secrets in Terraform (still required variables, so placeholders are needed), and the "Discord" button (a TODO in `events-manager.tsx`) are groundwork for later. README "Not Yet Implemented" tracks these.

### Secrets and infrastructure
- Production secrets live in `secrets/prod.env`, which is gitignored. Only `secrets/prod.env.enc`, the KMS ciphertext, is committed.
- To add a new secret, update every link in the chain:
  1. `secrets/prod.env`, then re-encrypt with `make kms-encrypt-secrets`
  2. the `case` mapping in `scripts/generate-tfvars-json.sh`
  3. `infra/terraform/variables.tf`
  4. `infra/terraform/secrets.tf`, including the per-secret IAM for `champ-events-admin-run-sa`
  5. the env wiring in `infra/terraform/cloudrun.tf`
- Generate secrets with `openssl rand -hex 32`. Use hex because the values end up inside DB connection URLs.
- `champ-events-admin` is **not** public. Access comes only from `events_admin_authorized_members` in `terraform.tfvars`.
- GCP project `ashendeng-dev`, region `us-central1`.
- `events-admin/scripts/migrate.sh` must stay POSIX `sh`, because the `node:20-alpine` image has no bash.

## Conventions
- Branch names use `feat/…`, `fix/…` or `chore/…`, and changes go to `main` through PRs (merging deploys after approval).
- Keep comments explaining *why*. The codebase relies on them heavily, especially around security and infrastructure decisions.
- Never commit `.env`, `secrets/prod.env`, `token.txt`, or the local tooling listed in `.gitignore` (`cloud-sql-proxy`, `gcloud_proxy.sh`, etc.).
