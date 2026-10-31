# A3 — Compose + Caddy

## inputs
- Env file keys the user must set at deploy time (new ones; the existing ones from .env.staging.example and .env.production.example still apply):
  - DOMAIN (required)
  - ENVIRONMENT (staging|prod)
  - ACME_EMAIL (required for Let's Encrypt)
  - ACME_CA (optional — set to `acme_ca https://acme-staging-v02.api.letsencrypt.org/directory` during first bring-up)
  - APP_PORT (default 8080 staging, 8081 prod on same box — unused when prod is on its own droplet)
  - WEB_PORT (default 3000 staging, 3001 prod — same note)

## outputs
- `docker-compose.prod.yml` is now reverse-proxy-fronted; app/web no longer face the internet directly (host ports bound to `127.0.0.1` only, plus `expose:` so Caddy reaches them over the internal docker network).
- Caddy service terminates TLS and routes by Host header for both staging (`staging.$DOMAIN`, `api.staging.$DOMAIN`) and prod (`$DOMAIN`, `api.$DOMAIN`).
- MinIO is gated behind the `staging` compose profile; prod uses R2 and the S3_* env vars from `.env.production`.
- `app` service has an explicit `environment:` passthrough for every variable name A5 is wiring into `.env.*.example` (S3_ENDPOINT/BUCKET/ACCESS_KEY/SECRET_KEY, COOKIE_DOMAIN, COOKIE_SECURE, CORS_ORIGIN, OAUTH_REDIRECT_BASE, FRONTEND_URL, GOOGLE/FACEBOOK OAuth creds).
- Per-service `mem_limit` caps prevent single-service OOM: app 384M, web 384M, postgres 512M, minio 256M, caddy 128M.
- `app` has a container healthcheck hitting `/healthz` (confirmed to exist at `internal/handler/router.go` — `r.Get("/healthz", handleHealthz)`), 30s/10s/5 retries.

## files touched
- sugar-cane-service/docker-compose.prod.yml (edited — now 111 lines)
- sugar-cane-service/caddy/Caddyfile (new — 38 lines)
- iac/handoffs/a3-compose.md (new)

## assumptions
- Backend `/healthz` endpoint returns 200 and does not require auth — confirmed present in `internal/handler/router.go`.
- `caddy:2-alpine` image is acceptable; Caddy will auto-provision Let's Encrypt certs when ports 80/443 are reachable from the public internet (A2 already opened 22/80/443 via UFW).
- Caddy resolves `app` and `web` upstream hostnames via Docker's embedded DNS on the `internal` network. Default upstream values are `app:8080` and `web:3000`, overridable via `APP_SERVICE_HOST`/`APP_PORT_INTERNAL`/`WEB_SERVICE_HOST`/`WEB_PORT_INTERNAL` env vars.
- Compose project naming via `-p sugarcane-staging` vs `-p sugarcane-prod` keeps container DNS names stable within each project — the Caddyfile's `{$CADDY_INGRESS_API}` → `app:8080` resolves correctly because `app` is the service name regardless of project name prefix.
- Staging and prod will not both run on the same droplet simultaneously under the current design (per A1, prod gets its own droplet when `createDroplet: true`). The Caddyfile serves both host blocks unconditionally — Caddy will attempt ACME for whichever DNS names actually resolve to the droplet IP; the other block is harmless but will fail cert issuance silently until DNS points at it. If both ever co-locate, prod would need its own compose project with a different `APP_PORT`/`WEB_PORT` to avoid 127.0.0.1 port collisions (hence the APP_PORT 8081 / WEB_PORT 3001 defaults documented above).
- `environment:` entries with no value (e.g. `S3_ENDPOINT:`) pass the variable through from `env_file` / shell — this is standard compose behavior and documented.
- `mem_limit:` works under plain Docker Engine (non-swarm) and is what we want; `deploy.resources.limits` is swarm-only and would be ignored by `docker compose up`.
- `app.depends_on.minio` uses `required: false` so that when the `staging` profile is NOT activated (prod case), compose does not error on the missing-but-referenced minio service. Verified: `docker compose config` parses cleanly in both profile-on and profile-off modes.

## blockers for downstream agents
- **A5 (env templates)** must add the following keys to both `.env.staging.example` and `.env.production.example`:
  - `DOMAIN=`
  - `ENVIRONMENT=` (staging or prod)
  - `ACME_EMAIL=`
  - `ACME_CA=` (commented out by default; uncomment during first bring-up with `acme_ca https://acme-staging-v02.api.letsencrypt.org/directory`)
  - `APP_PORT=` (defaults to 8080; set 8081 for prod-on-same-box edge case)
  - `WEB_PORT=` (defaults to 3000; set 3001 for prod-on-same-box edge case)
  - Optional overrides (only if changing from defaults): `APP_SERVICE_HOST`, `APP_PORT_INTERNAL`, `WEB_SERVICE_HOST`, `WEB_PORT_INTERNAL`
  - For prod only: replace MinIO vars with `S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY`, `S3_SECRET_KEY` populated from Pulumi outputs (`r2Endpoint`, `sugarcane-prod-uploads`, `r2AccessKeyId`, `r2SecretAccessKey`).
- **A4 (CI/CD unify)** must update `sugar-cane-service/.github/workflows/deploy.yml:112` so that the staging deploy passes `--profile staging` to the compose invocation. Prod should NOT pass a profile flag. See notes section below.

## manual steps the user must run on the droplet
- First-time staging bring-up (set `ACME_CA=acme_ca https://acme-staging-v02.api.letsencrypt.org/directory` in `.env.staging` to avoid Let's Encrypt production rate limits during setup):
  ```
  cd /opt/sugarcane/staging
  docker compose -f docker-compose.prod.yml --profile staging --env-file .env.staging -p sugarcane-staging up -d
  ```
- Once TLS is confirmed working against the staging ACME directory, comment out `ACME_CA` in `.env.staging` and `docker compose ... up -d` again to pull real certs. You may need to `docker compose exec caddy rm -rf /data/caddy/certificates/acme-staging-v02* /config/caddy/certificates/acme-staging-v02*` or just delete the `caddy_data` volume to force re-issuance.
- Prod bring-up (on prod droplet, when ready):
  ```
  cd /opt/sugarcane/prod
  docker compose -f docker-compose.prod.yml --env-file .env.production -p sugarcane-prod up -d
  ```
  (No `--profile` flag → MinIO is not started → app uses R2.)
- Verify Caddy is routing correctly:
  ```
  curl -I https://staging.$DOMAIN
  curl -I https://api.staging.$DOMAIN/healthz
  ```

## notes for A4 (CI/CD unify)
- The compose invocation for staging deploy needs `--profile staging` so MinIO comes up alongside app/web/postgres/caddy.
- Prod has no profile flag — MinIO stays off and the app connects to R2 via `S3_*` env vars.
- The deploy script in `sugar-cane-service/.github/workflows/deploy.yml:112` currently uses:
  ```
  docker compose -f docker-compose.prod.yml --env-file $ENV_FILE -p $PROJECT_NAME
  ```
  Change to something like:
  ```
  PROFILE_FLAG=""
  if [ "$ENVIRONMENT" = "staging" ]; then PROFILE_FLAG="--profile staging"; fi
  COMPOSE="docker compose -f docker-compose.prod.yml $PROFILE_FLAG --env-file $ENV_FILE -p $PROJECT_NAME"
  ```
- The existing `$COMPOSE pull app && $COMPOSE up -d --no-deps app` app-only restart pattern still works unchanged — `--no-deps app` skips profile-gated services anyway, and `app` itself isn't profile-gated.
- Caddy will auto-reload if the Caddyfile is edited on disk and the container is sent SIGUSR1, but normal `docker compose up -d` after a Caddyfile change will recreate the container, which is fine.
