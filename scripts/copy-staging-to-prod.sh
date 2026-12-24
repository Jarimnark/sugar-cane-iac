#!/usr/bin/env bash
# One-time launch step (SUG-021): copy staging content and images into prod.
# Run on the droplet as the deploy user, after prod's first deploy created its schema. Copy the
# file over first: piped into `bash -s`, the first `docker exec -i` swallows the rest of the script.
#   scp scripts/copy-staging-to-prod.sh deploy@<droplet>:/tmp/ && ssh deploy@<droplet> 'bash /tmp/copy-staging-to-prod.sh'
#
# Copies every table except sessions (everyone signs in again), game_events (staging test
# traffic) and goose_db_version. Image links are moved from the staging bucket to the prod one.
# Prod data is replaced: refuses when prod already has users, unless FORCE=1.
# A dump of prod is taken first; the DB part is one transaction.
set -euo pipefail

STACKS_DIR="${STACKS_DIR:-/opt/sugarcane}"
EDGE_DIR="${EDGE_DIR:-$STACKS_DIR/edge}"
SRC_PG="${SRC_PG:-sugarcane-staging-postgres-1}"
DST_PG="${DST_PG:-sugarcane-prod-postgres-1}"
MINIO="${MINIO_CONTAINER:-hopbu-edge-minio-1}"
MEDIA_BASE="${MEDIA_BASE:-https://media.hopbu.com}"
SKIP_TABLES="goose_db_version sessions game_events"

log() { printf '[copy] %s\n' "$*"; }
die() { printf '[copy] ERROR: %s\n' "$*" >&2; exit 1; }
val() { grep -E "^$1=" "$2" | tail -1 | cut -d= -f2-; }

SRC_ENV="$STACKS_DIR/staging/.env"; DST_ENV="$STACKS_DIR/prod/.env"
for f in "$SRC_ENV" "$DST_ENV" "$EDGE_DIR/.env"; do [ -f "$f" ] || die "$f not found"; done
SRC_USER="$(val POSTGRES_USER "$SRC_ENV")"; SRC_DB="$(val POSTGRES_DB "$SRC_ENV")"
DST_USER="$(val POSTGRES_USER "$DST_ENV")"; DST_DB="$(val POSTGRES_DB "$DST_ENV")"
SRC_BUCKET="$(val S3_BUCKET "$SRC_ENV")"; DST_BUCKET="$(val S3_BUCKET "$DST_ENV")"
[ -n "$SRC_BUCKET" ] && [ -n "$DST_BUCKET" ] && [ "$SRC_BUCKET" != "$DST_BUCKET" ] || die "bad S3_BUCKET values"

src() { docker exec -i "$SRC_PG" psql -U "$SRC_USER" -d "$SRC_DB" -v ON_ERROR_STOP=1 -At "$@"; }
dst() { docker exec -i "$DST_PG" psql -U "$DST_USER" -d "$DST_DB" -v ON_ERROR_STOP=1 -At "$@"; }

# 1. Both databases on the same migration, prod empty (or FORCE=1).
src_v="$(src -c 'SELECT max(version_id) FROM goose_db_version')"
dst_v="$(dst -c 'SELECT max(version_id) FROM goose_db_version')" || die "prod DB not reachable; deploy prod first"
[ "$src_v" = "$dst_v" ] || die "schema differs: staging migration $src_v, prod $dst_v (deploy the same code to both)"
users="$(dst -c 'SELECT count(*) FROM users')"
[ "$users" = 0 ] || [ "${FORCE:-}" = 1 ] || die "prod already has $users users; rerun with FORCE=1 to replace prod data"

# 2. Images first: mirroring is idempotent, so a failed DB step can simply be rerun.
log "images: $SRC_BUCKET -> $DST_BUCKET"
docker exec -i -e U="$(val MINIO_ROOT_USER "$EDGE_DIR/.env")" -e P="$(val MINIO_ROOT_PASSWORD "$EDGE_DIR/.env")" \
  -e SRC="$SRC_BUCKET" -e DST="$DST_BUCKET" "$MINIO" sh -s <<'IN'
set -e
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
mc() { command mc --config-dir "$D" --quiet "$@"; }
mc alias set edge http://127.0.0.1:9000 "$U" "$P" >/dev/null
mc mb --ignore-existing "edge/$DST" >/dev/null
mc anonymous set download "edge/$DST" >/dev/null
mc mirror --overwrite "edge/$SRC" "edge/$DST" >/dev/null
echo "[copy] images: $(mc ls --recursive "edge/$SRC" | wc -l) in staging, $(mc ls --recursive "edge/$DST" | wc -l) in prod"
IN

# 3. Safety dump of prod.
backup="$STACKS_DIR/prod/before-copy-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
docker exec "$DST_PG" pg_dump -U "$DST_USER" -d "$DST_DB" | gzip > "$backup"
log "prod backup: $backup"

# 4. Replace prod rows with staging rows, move image links, refuse to commit if any staging link is left.
tables="$(src -c "SELECT string_agg(format('public.%I', tablename), ', ' ORDER BY tablename)
  FROM pg_tables WHERE schemaname = 'public' AND tablename <> ALL (string_to_array('$SKIP_TABLES', ' '))")"
excludes=(); for t in $SKIP_TABLES; do excludes+=(-T "public.$t"); done
old="$MEDIA_BASE/$SRC_BUCKET/"; new="$MEDIA_BASE/$DST_BUCKET/"
{
  echo "TRUNCATE $tables, public.sessions, public.game_events RESTART IDENTITY CASCADE;"
  docker exec "$SRC_PG" pg_dump -U "$SRC_USER" -d "$SRC_DB" --data-only --disable-triggers "${excludes[@]}"
  cat <<SQL
UPDATE public.games SET banner_url = replace(banner_url, '$old', '$new') WHERE banner_url LIKE '$old%';
UPDATE public.games SET screenshots = ARRAY(SELECT replace(s, '$old', '$new') FROM unnest(screenshots) WITH ORDINALITY t(s, i) ORDER BY i)
  WHERE screenshots::text LIKE '%$old%';
UPDATE public.users SET photo_url = replace(photo_url, '$old', '$new') WHERE photo_url LIKE '$old%';
DO \$\$
DECLARE r record; n bigint;
BEGIN
  FOR r IN SELECT table_name, column_name FROM information_schema.columns
           WHERE table_schema = 'public' AND data_type IN ('text', 'jsonb', 'ARRAY', 'character varying') LOOP
    EXECUTE format('SELECT count(*) FROM public.%I WHERE %I::text LIKE %L OR %I::text LIKE %L',
      r.table_name, r.column_name, '%/$SRC_BUCKET/%', r.column_name, '%sslip.io%') INTO n;
    IF n > 0 THEN RAISE EXCEPTION 'staging link left in %.% (% rows); nothing was changed', r.table_name, r.column_name, n; END IF;
  END LOOP;
END \$\$;
SQL
} | dst -1 -q >/dev/null
log "database copied"

# 5. Row counts side by side.
q="SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tablename <> ALL (string_to_array('$SKIP_TABLES', ' ')) ORDER BY 1"
for t in $(src -c "$q"); do
  printf '[copy] %-18s staging %-6s prod %s\n' "$t" "$(src -c "SELECT count(*) FROM public.\"$t\"")" "$(dst -c "SELECT count(*) FROM public.\"$t\"")"
done
img="$(dst -c "SELECT banner_url FROM games WHERE banner_url LIKE '$new%' LIMIT 1")"
[ -z "$img" ] || log "sample image: $img"
