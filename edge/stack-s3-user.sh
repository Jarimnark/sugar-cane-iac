#!/usr/bin/env bash
# Give one app stack its own MinIO user, limited to its own bucket, and put that key in the
# stack's .env in place of whatever the GitHub secret had (often the MinIO root key).
# Without this, staging and prod share the root key and staging can delete prod's images.
#
# Usage (as the deploy user on the droplet): stack-s3-user.sh staging|prod
# Called by edge/deploy.sh and by sugar-cane-service's deploy workflow before `compose up`.
# The secret is generated once and kept only on the droplet (s3/<stack>.env, mode 600).
set -euo pipefail

STACK="${1:?usage: $0 staging|prod}"
case "$STACK" in staging|prod) ;; *) echo "stack must be staging or prod" >&2; exit 2 ;; esac

EDGE_DIR="${EDGE_DIR:-/opt/sugarcane/edge}"
STACK_ENV="${STACKS_DIR:-/opt/sugarcane}/$STACK/.env"
MINIO="${MINIO_CONTAINER:-hopbu-edge-minio-1}"
CREDS="$EDGE_DIR/s3/$STACK.env"

log() { printf '[s3-user:%s] %s\n' "$STACK" "$*"; }
die() { printf '[s3-user:%s] ERROR: %s\n' "$STACK" "$*" >&2; exit 1; }
val() { grep -E "^$1=" "$2" | tail -1 | cut -d= -f2-; }

[ -f "$STACK_ENV" ] || die "$STACK_ENV not found"
[ -f "$EDGE_DIR/.env" ] || die "$EDGE_DIR/.env not found (edge stack not deployed yet)"
docker inspect -f '{{.State.Running}}' "$MINIO" 2>/dev/null | grep -q true || die "$MINIO is not running"

BUCKET="$(val S3_BUCKET "$STACK_ENV")"
[ -n "$BUCKET" ] || die "S3_BUCKET missing in $STACK_ENV"
export MINIO_U MINIO_P
MINIO_U="$(val MINIO_ROOT_USER "$EDGE_DIR/.env")"
MINIO_P="$(val MINIO_ROOT_PASSWORD "$EDGE_DIR/.env")"

# 1. Credentials for this stack, created once.
if [ ! -f "$CREDS" ]; then
  mkdir -p "$(dirname "$CREDS")" && chmod 700 "$(dirname "$CREDS")"
  umask 077
  printf 'S3_ACCESS_KEY=hopbu-%s\nS3_SECRET_KEY=%s\n' "$STACK" "$(openssl rand -hex 24)" > "$CREDS"
  log "generated credentials in $CREDS"
fi
export KEY SECRET BUCKET
KEY="$(val S3_ACCESS_KEY "$CREDS")"
SECRET="$(val S3_SECRET_KEY "$CREDS")"

# 2. Bucket (public read, like the app sets it), policy limited to it, user with that policy.
# Every step is idempotent, so it is retried: Bitnami MinIO passes its healthcheck during a
# temporary setup run, then stops and restarts, and a call in that gap gets "connection refused".
provision() {
docker exec -i -e MINIO_U -e MINIO_P -e KEY -e SECRET -e BUCKET "$MINIO" sh -s <<'IN'
set -e
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
mc() { command mc --config-dir "$D" --quiet "$@"; }
mc alias set edge http://127.0.0.1:9000 "$MINIO_U" "$MINIO_P" >/dev/null
mc mb --ignore-existing "edge/$BUCKET" >/dev/null
mc anonymous set download "edge/$BUCKET" >/dev/null
cat > "$D/policy.json" <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:*"],"Resource":["arn:aws:s3:::$BUCKET","arn:aws:s3:::$BUCKET/*"]}]}
JSON
mc admin policy create edge "bucket-$BUCKET" "$D/policy.json" >/dev/null
mc admin user add edge "$KEY" "$SECRET" >/dev/null
mc admin policy attach edge "bucket-$BUCKET" --user "$KEY" >/dev/null 2>&1 \
  || mc admin user info edge "$KEY" | grep -q "bucket-$BUCKET"
IN
}
for i in $(seq 1 10); do
  provision && break
  [ "$i" -eq 10 ] && die "MinIO setup failed 10 times"
  log "MinIO not ready, retrying ($i/10)"
  sleep 3
done
log "user $KEY can use bucket $BUCKET only"

# 3. The stack gets its own key; the MinIO root key does not stay in its env.
tmp="$(mktemp "$STACK_ENV.XXXX")"
grep -vE '^(S3_ACCESS_KEY|S3_SECRET_KEY|MINIO_ROOT_USER|MINIO_ROOT_PASSWORD)=' "$STACK_ENV" > "$tmp" || true
cat "$CREDS" >> "$tmp"
chmod --reference="$STACK_ENV" "$tmp" 2>/dev/null || chmod 644 "$tmp"
mv "$tmp" "$STACK_ENV"
log "$STACK_ENV now uses $KEY"
