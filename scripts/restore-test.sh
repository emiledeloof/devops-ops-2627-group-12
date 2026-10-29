#!/bin/bash
set -euo pipefail

DIR=/srv/backups/postgresql
PG_VERSION="${PG_VERSION:-17}"

# Is er een back-up jonger dan 26 uur? (.tmp-bestanden vallen buiten het patroon)
find "$DIR" -maxdepth 1 -name '*.dump.age' -mmin -1560 | grep -q . \
  || { echo "Geen back-up van de laatste 26 uur!"; exit 1; }

# De bestandsnaam bevat de UTC-tijd, dus sorteren op naam geeft de nieuwste
LATEST=$(ls -1 "$DIR"/*.dump.age | sort | tail -n1)
echo "Test met: $LATEST"

# Altijd opruimen, ook bij een fout
KEYFILE=$(mktemp)
CID=""
cleanup() {
  rm -f "$KEYFILE"
  if [ -n "$CID" ]; then docker rm -f "$CID" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

printf '%s\n' "$AGE_KEY" > "$KEYFILE"

# Wegwerp-PostgreSQL met dezelfde versie als de bron
CID=$(docker run -d -e POSTGRES_PASSWORD=test "postgres:${PG_VERSION}")
until docker exec "$CID" pg_isready -U postgres >/dev/null 2>&1; do sleep 1; done
sleep 3

# Ontsleutelen en herstellen, met tijdmeting (dit is de RTO)
START=$(date +%s)
age -d -i "$KEYFILE" "$LATEST" \
  | docker exec -i "$CID" pg_restore -U postgres -d postgres --create --no-owner --no-acl
DUUR=$(( $(date +%s) - START ))

# Controleren dat er echt data in zit
COUNT=$(docker exec "$CID" psql -U postgres -d "$DB_NAME" -tAc 'SELECT count(*) FROM "__EFMigrationsHistory"')

echo "Hersteld: $LATEST | rijen in migratietabel: $COUNT | duur: ${DUUR}s"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "Restore-test OK: $(basename "$LATEST"), $COUNT migraties, hersteld in ${DUUR}s" >> "$GITHUB_STEP_SUMMARY"
fi
[ "$COUNT" -gt 0 ]