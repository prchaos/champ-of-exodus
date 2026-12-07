#!/usr/bin/env bash
#
# Starts the full local stack: Postgres, the champ-of-exodus frontend and the
# events-admin service. Both apps use the same local database, so events
# created in events-admin show up on the frontend homepage straight away.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${REPO_ROOT}"

echo "Starting Postgres..."
docker compose up -d db

echo "Building frontend and events-admin images..."
docker compose build frontend events-admin

echo "Applying frontend database migrations..."
docker compose run --rm frontend npx prisma migrate deploy

echo "Applying events-admin database migrations..."
docker compose run --rm events-admin sh scripts/migrate.sh

admin_count="$(docker compose exec -T db psql -U "${POSTGRES_USER:-postgres}" -d events_admin -Atc 'SELECT count(*) FROM "AdminUser";' 2>/dev/null || echo 0)"
if [[ "${admin_count}" == "0" ]]; then
  echo
  echo "No events-admin account exists yet. In another terminal, run:"
  echo "  make events-admin-seed-admin"
  echo
fi

echo "Starting frontend on http://localhost:3000 and events-admin on http://localhost:3001 ..."
docker compose up frontend events-admin
