#!/usr/bin/env bash
# Copies the production data of KNX from Supabase into forge-pg (database knx).
# Run on forge as root, the app stopped or not yet announced:
#
#   bash migrate.sh            dump Supabase, load it into knx, bring the logos, compare
#   bash migrate.sh --compare  only compare the two databases (row counts and md5 per table)
#
# Reads /root/.knx-supabase-url (Supabase session pooler URI, port 5432) and
# /root/.knx-database-url (knx_app on forge-pg); never prints them. The schema
# of knx comes from the app's migrations (the container applies them at start):
# only rows travel. Dumps are kept under /root/knx-dumps/<date>/.
#
# What changes on the way:
# - auth.users: only the ids the data references survive (the operator's
#   account); the ADMIN_DREADCAST_ID character takes it, so their first
#   sign-in through dc-auth finds their history (created_by, settled_by...).
# - Logos leave the Storage bucket for public.company_logos; logo_url becomes
#   /api/logos/<profile>/<sha256>.
set -euo pipefail
shopt -s inherit_errexit

ADMIN_DREADCAST_ID=${ADMIN_DREADCAST_ID:-76113}
PG_CONTAINER=d4jjmp4le1wnqrxbcmwazvbr
IMAGE=postgres:18-alpine
SUPABASE_URL=$(cat /root/.knx-supabase-url)
DUMPS=/root/knx-dumps/$(date -u +%Y-%m-%dT%H%M%SZ)

log() { printf '[supabase-to-forge] %s\n' "$*"; }

# psql against Supabase, from a throwaway client container (forge has no client).
supabase() {
  docker run --rm -i -e PGTZ=UTC "$IMAGE" psql "$SUPABASE_URL" -v ON_ERROR_STOP=1 -X -tA "$@"
}
# psql on knx as the forge-pg superuser: loading needs session_replication_role.
forge() {
  docker exec -i -e PGTZ=UTC "$PG_CONTAINER" psql -U postgres -d knx -v ON_ERROR_STOP=1 -X -tA "$@"
}

TABLES_SQL="select table_name from information_schema.tables
            where table_schema = 'public' and table_type = 'BASE TABLE' order by table_name"

# Row count and md5 of every public table of Supabase, as "<table> <count> <md5>".
# logo_url is left out: it changes on purpose. company_logos only exists on forge.
fingerprint() { # <supabase|forge>
  local side=$1 tables query
  tables=$("$side" -c "$TABLES_SQL" </dev/null | grep -vx 'company_logos')
  query=$(for t in $tables; do
    printf "select '%s', count(*), coalesce(md5(string_agg((to_jsonb(x) - 'logo_url')::text, '|' order by (to_jsonb(x) - 'logo_url')::text)), '-') from public.%s x;\n" "$t" "$t"
  done)
  "$side" -F ' ' <<<"$query"
}

compare() {
  log "comparing row counts and md5 per table"
  local left right
  left=$(fingerprint supabase)
  right=$(fingerprint forge)
  if diff <(printf '%s\n' "$left") <(printf '%s\n' "$right"); then
    log "identical: $(printf '%s\n' "$left" | wc -l) tables, $(printf '%s\n' "$left" | awk '{s += $2} END {print s}') rows"
  else
    log "DIFFERENCES above (< Supabase, > forge)"
    return 1
  fi
}

if [ "${1:-}" = --compare ]; then
  compare
  exit 0
fi

mkdir -p "$DUMPS"
chmod 700 /root/knx-dumps "$DUMPS"

log "dumping the rows of Supabase's public schema"
docker run --rm -e PGTZ=UTC "$IMAGE" pg_dump "$SUPABASE_URL" \
  --data-only --schema=public --no-owner --no-privileges --quote-all-identifiers \
  > "$DUMPS/public-data.sql"
supabase -c "select id from auth.users order by created_at" </dev/null > "$DUMPS/auth-user-ids.txt"
supabase -F $'\t' -c "select id, logo_url from public.company_profiles where logo_url is not null order by id" \
  </dev/null > "$DUMPS/logos.tsv"
log "dump: $(du -h "$DUMPS/public-data.sql" | cut -f1), $(wc -l < "$DUMPS/auth-user-ids.txt") auth user(s), $(wc -l < "$DUMPS/logos.tsv") logo(s)"

if [ "$(wc -l < "$DUMPS/auth-user-ids.txt")" -ne 1 ]; then
  log "expected exactly one auth user (the operator): stop, the mapping of accounts needs a decision"
  exit 1
fi
admin_id=$(cat "$DUMPS/auth-user-ids.txt")

log "loading into knx (one transaction)"
tables=$(forge -c "$TABLES_SQL" </dev/null | paste -sd, -)
{
  echo "BEGIN;"
  echo "SET session_replication_role = replica;"
  echo "TRUNCATE $(printf '%s' "$tables" | sed 's/[^,]*/public."&"/g') RESTART IDENTITY CASCADE;"
  echo "DELETE FROM private.session;"
  echo "DELETE FROM auth.users WHERE id <> '$admin_id';"
  echo "INSERT INTO auth.users (id, dreadcast_id) VALUES ('$admin_id', '$ADMIN_DREADCAST_ID')"
  echo "  ON CONFLICT (id) DO UPDATE SET dreadcast_id = excluded.dreadcast_id;"
  cat "$DUMPS/public-data.sql"
  echo "SET session_replication_role = DEFAULT;"
  echo "COMMIT;"
} | forge -q >/dev/null
log "rows loaded"

log "bringing the logos into Postgres"
while IFS=$'\t' read -r profile_id url; do
  file="$DUMPS/logo-$profile_id"
  type=$(curl -fsS -o "$file" -w '%{content_type}' "$url")
  case "$type" in image/webp|image/png|image/jpeg) ;; *) type=image/webp ;; esac
  sha=$(sha256sum "$file" | cut -d' ' -f1)
  hex=$(od -An -v -tx1 "$file" | tr -d ' \n')
  forge -q -c "INSERT INTO public.company_logos (profile_id, content, content_type, sha256)
               VALUES ($profile_id, decode('$hex', 'hex'), '$type', '$sha')
               ON CONFLICT (profile_id) DO UPDATE SET content = excluded.content,
                 content_type = excluded.content_type, sha256 = excluded.sha256, updated_at = now();
               UPDATE public.company_profiles SET logo_url = '/api/logos/$profile_id/$sha'
               WHERE id = $profile_id;" </dev/null >/dev/null
done < "$DUMPS/logos.tsv"
log "logos: $(forge -c "select count(*) from public.company_logos" </dev/null) in Postgres"

compare
log "done; dumps kept in $DUMPS"
