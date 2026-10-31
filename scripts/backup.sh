#!/usr/bin/env bash
# backup.sh — pg_dumpall → zstd → S3-compat (Cloudflare R2 / MinIO) with retention.
#
# Required env vars (populated from the compose .env on the droplet):
#   ENVIRONMENT              - e.g. "staging" | "prod"
#   POSTGRES_USER            - DB superuser (for pg_dumpall)
#   POSTGRES_DB              - DB name (informational; pg_dumpall dumps the cluster)
#   S3_ENDPOINT              - e.g. https://<acct>.r2.cloudflarestorage.com
#   S3_BUCKET                - target bucket, e.g. sugarcane-prod-uploads
#   S3_ACCESS_KEY            - R2 / MinIO access key id
#   S3_SECRET_KEY            - R2 / MinIO secret
#
# Optional:
#   POSTGRES_CONTAINER       - default: sugarcane-${ENVIRONMENT}-postgres-1
#                              (docker-compose project prefix convention)
#   BACKUP_RETENTION_DAYS    - default: 14
#
# Tooling preference:
#   The script uses AWS CLI v2 (strongest S3-compat with Cloudflare R2).
#   Install on Ubuntu 24.04:
#     curl -s https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscli.zip \
#       && unzip -q /tmp/awscli.zip -d /tmp && sudo /tmp/aws/install && rm -rf /tmp/aws /tmp/awscli.zip
#   Fallback: MinIO `mc` client. If `aws` is missing but `mc` exists, the script
#   will configure a temporary alias and use `mc cp` / `mc rm`.

set -euo pipefail

trap 'echo "[backup.sh] ERROR on line ${LINENO}: last command exited $?" >&2' ERR

# ── Required env ────────────────────────────────────────────────────────────
: "${ENVIRONMENT:?ENVIRONMENT is required (staging|prod)}"
: "${POSTGRES_USER:?POSTGRES_USER is required}"
: "${POSTGRES_DB:?POSTGRES_DB is required}"
: "${S3_ENDPOINT:?S3_ENDPOINT is required}"
: "${S3_BUCKET:?S3_BUCKET is required}"
: "${S3_ACCESS_KEY:?S3_ACCESS_KEY is required}"
: "${S3_SECRET_KEY:?S3_SECRET_KEY is required}"

# ── Defaults ────────────────────────────────────────────────────────────────
POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-sugarcane-${ENVIRONMENT}-postgres-1}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"

# ── Prerequisite checks ─────────────────────────────────────────────────────
if ! command -v docker >/dev/null 2>&1; then
  echo "[backup.sh] docker is required but not installed" >&2
  exit 1
fi

if ! command -v zstd >/dev/null 2>&1; then
  echo "[backup.sh] zstd is required (apt-get install -y zstd)" >&2
  exit 1
fi

USE_TOOL=""
if command -v aws >/dev/null 2>&1; then
  USE_TOOL="aws"
elif command -v mc >/dev/null 2>&1; then
  USE_TOOL="mc"
else
  echo "[backup.sh] neither 'aws' nor 'mc' is installed; cannot upload" >&2
  echo "[backup.sh] install AWS CLI v2:" >&2
  echo "  curl -s https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscli.zip && unzip -q /tmp/awscli.zip -d /tmp && sudo /tmp/aws/install" >&2
  exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -qx "${POSTGRES_CONTAINER}"; then
  echo "[backup.sh] postgres container '${POSTGRES_CONTAINER}' is not running" >&2
  exit 1
fi

# ── Dump ─────────────────────────────────────────────────────────────────────
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
FILENAME="sugarcane-${ENVIRONMENT}-${TIMESTAMP}.sql.zst"
TMPFILE="/tmp/${FILENAME}"
S3_KEY="db-backups/${FILENAME}"

echo "[backup.sh] dumping ${POSTGRES_CONTAINER} → ${TMPFILE}"
# Pipe pg_dumpall through zstd (compressed stream) and write to tmp.
docker exec -i "${POSTGRES_CONTAINER}" pg_dumpall -U "${POSTGRES_USER}" \
  | zstd -3 -q -o "${TMPFILE}" -

DUMP_SIZE_BYTES="$(stat -c%s "${TMPFILE}" 2>/dev/null || stat -f%z "${TMPFILE}")"
DUMP_SIZE_HUMAN="$(du -h "${TMPFILE}" | awk '{print $1}')"
echo "[backup.sh] dump complete: ${DUMP_SIZE_HUMAN} (${DUMP_SIZE_BYTES} bytes)"

# ── Upload ──────────────────────────────────────────────────────────────────
upload_aws() {
  AWS_ACCESS_KEY_ID="${S3_ACCESS_KEY}" \
  AWS_SECRET_ACCESS_KEY="${S3_SECRET_KEY}" \
  aws --endpoint-url="${S3_ENDPOINT}" s3 cp "${TMPFILE}" "s3://${S3_BUCKET}/${S3_KEY}"
}

MC_ALIAS="sugarcane-backup-$$"
upload_mc() {
  mc alias set "${MC_ALIAS}" "${S3_ENDPOINT}" "${S3_ACCESS_KEY}" "${S3_SECRET_KEY}" >/dev/null
  mc cp "${TMPFILE}" "${MC_ALIAS}/${S3_BUCKET}/${S3_KEY}"
}

echo "[backup.sh] uploading to s3://${S3_BUCKET}/${S3_KEY} (via ${USE_TOOL})"
if [[ "${USE_TOOL}" == "aws" ]]; then
  upload_aws
else
  upload_mc
fi

# ── Retention: delete objects under db-backups/ older than N days ────────────
echo "[backup.sh] pruning objects older than ${BACKUP_RETENTION_DAYS} days under db-backups/"

prune_aws() {
  local cutoff
  cutoff="$(date -u -d "${BACKUP_RETENTION_DAYS} days ago" +%s 2>/dev/null \
            || date -u -v-"${BACKUP_RETENTION_DAYS}"d +%s)"

  AWS_ACCESS_KEY_ID="${S3_ACCESS_KEY}" \
  AWS_SECRET_ACCESS_KEY="${S3_SECRET_KEY}" \
  aws --endpoint-url="${S3_ENDPOINT}" s3api list-objects-v2 \
    --bucket "${S3_BUCKET}" --prefix "db-backups/" \
    --query 'Contents[].[Key,LastModified]' --output text 2>/dev/null \
    | while read -r key last_modified; do
        [[ -z "${key}" || "${key}" == "None" ]] && continue
        # LastModified e.g. 2025-10-27T03:00:12+00:00
        obj_epoch="$(date -u -d "${last_modified}" +%s 2>/dev/null \
                     || date -u -j -f "%Y-%m-%dT%H:%M:%S" "${last_modified%+*}" +%s)"
        if (( obj_epoch < cutoff )); then
          echo "[backup.sh] delete ${key} (last modified ${last_modified})"
          AWS_ACCESS_KEY_ID="${S3_ACCESS_KEY}" \
          AWS_SECRET_ACCESS_KEY="${S3_SECRET_KEY}" \
          aws --endpoint-url="${S3_ENDPOINT}" s3 rm "s3://${S3_BUCKET}/${key}" >/dev/null
        fi
      done
}

prune_mc() {
  # mc rm --recursive --force --older-than NdNhNm supports days directly.
  mc rm --recursive --force --older-than "${BACKUP_RETENTION_DAYS}d" \
    "${MC_ALIAS}/${S3_BUCKET}/db-backups/" >/dev/null || true
}

if [[ "${USE_TOOL}" == "aws" ]]; then
  prune_aws
else
  prune_mc
  mc alias remove "${MC_ALIAS}" >/dev/null 2>&1 || true
fi

# ── Cleanup & summary ───────────────────────────────────────────────────────
rm -f "${TMPFILE}"

echo "[backup.sh] OK size=${DUMP_SIZE_HUMAN} key=s3://${S3_BUCKET}/${S3_KEY}"
