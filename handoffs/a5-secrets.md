# A5 — Secrets + Backups

## inputs
- Pulumi outputs required at env-rendering time: `r2Endpoint`, `r2AccessKeyId`, `r2SecretAccessKey`, `dnsRecords`.
- Env vars the user must set in local `.env.staging` / `.env.production` (base64-encoded for GH secrets):
  - All keys from the respective `.env.<env>.example` templates after your edits.

## outputs
- Updated `.env.staging.example` with `# ── Infra` section (DOMAIN/ENVIRONMENT/ACME_EMAIL/ACME_CA).
- Updated `.env.production.example` with Infra section, MinIO removed, R2 section added, placeholders drained of `CHANGE_ME`.
- `iac/scripts/backup.sh` — pg_dump → R2 with retention.
- `iac/scripts/install-backup-cron.sh` — systemd timer installer.

## files touched
- `sugar-cane-service/.env.staging.example`
- `sugar-cane-service/.env.production.example`
- `iac/scripts/backup.sh`
- `iac/scripts/install-backup-cron.sh`
- `iac/handoffs/a5-secrets.md`

## assumptions
- Deploy user `deploy` can `docker exec` (passwordless sudo for docker per A2's bootstrap).
- Postgres container name follows compose default (`<project>-postgres-1`); if the user names it manually, they set `POSTGRES_CONTAINER` env explicitly.
- AWS CLI v2 is the backup tool of choice because Cloudflare R2's S3 compat is strongest there; `mc` is noted as a fallback in the script comments.
- Backup script runs daily at 03:00 UTC via systemd timer (not cron) for easier monitoring via journalctl.
- Backup retention is 14 days by default; adjust via `BACKUP_RETENTION_DAYS`.

## blockers for downstream agents
(none — A5 is a leaf)

## manual steps the user must run
1. **On local machine**:
   - Copy `.env.staging.example` to `.env.staging`, fill in secret values (generate passwords with `openssl rand -base64 32`).
   - `base64 -i .env.staging | pbcopy` and paste into GH repo secret `STAGING_ENV_B64` on BOTH repos.
   - Same for `.env.production` → `PROD_ENV_B64` (only when prod is being spun up).
2. **On the dev droplet, as root**, after bootstrap.sh has run:
   - Copy `iac/scripts/backup.sh` to `/opt/sugarcane/bin/backup.sh` and `chmod +x`.
   - Install AWS CLI v2: `curl ... && unzip && ./aws/install`.
   - Copy `iac/scripts/install-backup-cron.sh`, run `bash install-backup-cron.sh staging` (and `prod` later).
3. Verify backup first run: `systemctl start sugarcane-backup@staging && journalctl -u sugarcane-backup@staging -b --no-pager`.
