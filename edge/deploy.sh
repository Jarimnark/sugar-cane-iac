#!/usr/bin/env bash
# Deploy the edge stack (Caddy + MinIO) on the droplet. Run by .github/workflows/edge-deploy.yml
# as the deploy user from /opt/sugarcane/edge after it uploads docker-compose.yml, caddy/Caddyfile and
# this script. Safe to re-run.
#
# First run = switch-over from the old single-stack layout, where staging ran its own Caddy and
# MinIO: it copies the MinIO root credentials from the staging .env, removes the old Caddy and
# MinIO containers (volumes are kept; MinIO reuses sugarcane-staging_miniodata) and starts the
# shared ones. Staging is unreachable for a few seconds in between.
set -euo pipefail

EDGE_DIR=/opt/sugarcane/edge
STAGING_ENV=/opt/sugarcane/staging/.env
NETWORK=hopbu-edge
PROJECT=hopbu-edge
LEGACY=(sugarcane-staging-caddy-1 sugarcane-staging-minio-1)

log() { printf '[edge] %s\n' "$*"; }
die() { printf '[edge] ERROR: %s\n' "$*" >&2; exit 1; }

cd "$EDGE_DIR"
COMPOSE=(docker compose -f docker-compose.yml --env-file .env -p "$PROJECT")

# 1. Edge env: MinIO keeps the root credentials its data was created with. Only this file
#    keeps the root key; the stacks get their own users (stack-s3-user.sh).
if [ ! -f .env ]; then
  [ -f "$STAGING_ENV" ] || die "no $EDGE_DIR/.env and no $STAGING_ENV to copy MinIO credentials from"
  grep -E '^MINIO_ROOT_(USER|PASSWORD)=' "$STAGING_ENV" > .env.tmp
  [ "$(wc -l < .env.tmp)" -eq 2 ] || { rm -f .env.tmp; die "MINIO_ROOT_USER/PASSWORD missing in $STAGING_ENV"; }
  chmod 600 .env.tmp && mv .env.tmp .env
  log "created .env from the staging MinIO credentials"
fi

# 2. Shared network (the app stacks' deploys also create it if they run first).
docker network inspect "$NETWORK" >/dev/null 2>&1 || { docker network create "$NETWORK" >/dev/null; log "created network $NETWORK"; }

# 3. Check config before touching anything that serves traffic.
"${COMPOSE[@]}" config -q
docker run --rm -v "$EDGE_DIR/caddy:/etc/caddy:ro" caddy:2-alpine \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
log "compose file and Caddyfile are valid"

# 4. One-time switch-over from the old per-stack Caddy + MinIO.
legacy_running=()
for c in "${LEGACY[@]}"; do
  docker inspect "$c" >/dev/null 2>&1 && legacy_running+=("$c")
done
if [ "${#legacy_running[@]}" -gt 0 ]; then
  # The new Caddy reaches staging only by its edge alias; make sure staging was redeployed first.
  docker network inspect "$NETWORK" -f '{{range .Containers}}{{.Name}} {{end}}' | grep -q 'sugarcane-staging-app' \
    || die "staging is not on $NETWORK yet: merge the sugar-cane-service edge-split change to develop and let it deploy, then re-run"
  log "switch-over: removing ${legacy_running[*]} (volumes kept)"
  docker rm -f "${legacy_running[@]}" >/dev/null
fi

# 5. Start or update. A bind-mounted Caddyfile change needs an explicit reload.
"${COMPOSE[@]}" up -d --remove-orphans
want=$(sha256sum caddy/Caddyfile | cut -d' ' -f1)
got=$("${COMPOSE[@]}" exec -T caddy sha256sum /etc/caddy/Caddyfile | cut -d' ' -f1)
[ "$want" = "$got" ] || die "caddy sees a different Caddyfile than the one uploaded ($got vs $want)"
"${COMPOSE[@]}" exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
log "caddy reloaded with Caddyfile $want"

# 6. Each existing stack gets its own MinIO user (not the root key) and restarts its app with it.
for i in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' hopbu-edge-minio-1 2>/dev/null)" = healthy ] && break
  [ "$i" -eq 30 ] && die "minio did not become healthy"
  sleep 2
done
for stack in staging prod; do
  dir=/opt/sugarcane/$stack
  [ -f "$dir/.env" ] && [ -f "$dir/docker-compose.prod.yml" ] || continue
  bash "$EDGE_DIR/stack-s3-user.sh" "$stack"
  (cd "$dir" && docker compose -f docker-compose.prod.yml --env-file .env -p "sugarcane-$stack" up -d app web)
done

# 7. Smoke test over the legacy staging address (works without DNS or certificates).
for i in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: 152-42-174-244.sslip.io' http://127.0.0.1/ || true)
  case "$code" in 2*|3*) log "staging answers through the edge Caddy ($code)"; break ;; esac
  [ "$i" -eq 30 ] && die "staging did not answer through Caddy (last status $code)"
  sleep 2
done
docker image prune -f >/dev/null
log "done"
