# A4 — CI/CD Unify

## inputs (GitHub Encrypted Secrets the user must set on BOTH repos)
Repo-level:
- DROPLET_HOST (dev droplet IP: 152.42.174.244)
- DROPLET_USER (should be `deploy`, created by A2 bootstrap)
- DROPLET_SSH_KEY (private key for the deploy user — public key goes into bootstrap `DEPLOY_SSH_KEY`)
- PROD_DROPLET_HOST (prod droplet IP, set later when prod stack is up)
- STAGING_ENV_B64 (base64-encoded `.env.staging` contents — backend repo only, used to render env file on the droplet)
- PROD_ENV_B64 (base64-encoded `.env.production` contents — backend repo only, set later)
- NEXT_PUBLIC_API_URL (frontend repo only — public API URL baked into the Next build)

Note on env-file ownership: only the backend workflow renders the env file to the droplet. The web workflow reuses the same `.env.<env>` file already on disk at `/opt/sugarcane/<subdir>/` (it ships web via compose, which reads the same file). This keeps a single source of truth per droplet and avoids a race where two workflows overwrite each other.

Repo-level variables:
- PROD_READY: set to `"true"` only when prod droplet exists and env has been seeded. Default unset → prod deploy job is skipped and the `prod-skipped` job logs an explanatory message instead.

## outputs
- `sugar-cane-service/.github/workflows/deploy.yml` — branch-aware (main → prod, develop → staging), profile-aware (`--profile staging` on develop only), per-env project subdir `/opt/sugarcane/{staging,prod}`, env file rendered from base64 GH secret via scp before the SSH deploy step, deploy host swapped per branch, `PROD_READY` gate on the main-branch deploy with a sibling `prod-skipped` informational job.
- `sugar-cane-web/.github/workflows/deploy.yml` — fully rewritten. Jobs: `test` (pnpm lint/typecheck/build with `NODE_ENV=production`), `build` (GHCR push via docker/build-push-action@v6, `NEXT_PUBLIC_API_URL` build-arg, GHA cache, linux/amd64), `deploy` (SSH into droplet, `$COMPOSE pull web && $COMPOSE up -d --no-deps web`). Same `PROD_READY` gate and `prod-skipped` sibling as backend. No goose/migration step.
- `sugar-cane-web/.do/` — deleted (both `app.yaml` and the empty parent directory).
- `sugar-cane-web/.github/workflows/ci.yml` — unchanged. Verified it has zero references to `doctl`, `digitalocean`, App Platform, or `DIGITALOCEAN_*` secrets; it is PR-only lint/typecheck/build.

## files touched
- `/Users/jarimbln/personal/sugarcane-proj/sugar-cane-service/.github/workflows/deploy.yml` (171 lines, edited)
- `/Users/jarimbln/personal/sugarcane-proj/sugar-cane-web/.github/workflows/deploy.yml` (138 lines, replaced wholesale)
- `/Users/jarimbln/personal/sugarcane-proj/sugar-cane-web/.do/app.yaml` (deleted)
- `/Users/jarimbln/personal/sugarcane-proj/sugar-cane-web/.do/` (deleted — empty)
- `/Users/jarimbln/personal/sugarcane-proj/iac/handoffs/a4-cicd.md` (this file, new)

## assumptions
- Single base64 secret per env (STAGING_ENV_B64 / PROD_ENV_B64) is simpler, auditable, and lets A5 ship a single `.env.staging.example` the user base64-encodes with `base64 -w0 .env.staging | pbcopy` (macOS: `base64 -i .env.staging | pbcopy`). Rejected per-key secret rendering because it would create ~15 individual GH secrets per env and drift from the example file.
- Env-file rendering lives only in the backend repo. The web workflow does NOT touch `.env.<env>`; it only pulls the `web` image and restarts the compose service. The compose file already references the shared env file.
- `PROD_READY` gate is implemented via a job-level `if:` on `deploy` plus a sibling `prod-skipped` job. On `develop` the gate is a no-op (condition is true). On `main` without the var set, `deploy` is skipped and `prod-skipped` runs instead so the Actions UI shows a clear reason rather than a silent skip.
- Deploy host selection uses a `Resolve deploy host` step emitting a `GITHUB_OUTPUT` value, then subsequent `appleboy/ssh-action` / `scp-action` steps read `${{ steps.host.outputs.deploy_host }}`. Avoids juggling two SSH actions per branch.
- `appleboy/scp-action@v0.1.7` is pinned per the task spec. The scp step uses `strip_components: 2` because the local source is `/tmp/envdir/<file>` and we want it to land as `/opt/sugarcane/<subdir>/<file>` (not nested under `/tmp/envdir/` on the droplet).
- `docker image prune -f` is kept from the original workflow — it only removes dangling images and is safe to run after every deploy.
- Web build passes `NEXT_PUBLIC_API_URL` as a `build-arg`, matching how `NEXT_PUBLIC_*` env vars must be baked into the Next.js build at image-build time (not available at container-run time).
- Platform pinned to `linux/amd64` because the droplets are AMD64; multi-arch builds would double CI time for no benefit.

## blockers for downstream agents
- A5 produces the sample `.env.staging.example` / `.env.production.example` the user will base64-encode into GH secrets. Until that lands, the backend deploy to staging will succeed uploading the env file but the compose stack will fail if required vars are missing.

## manual steps the user must run before first push to `develop`
1. On the dev droplet, as root: run `bootstrap.sh` with the deploy user's public key (A2 step).
2. Generate a dedicated keypair for GHA → `deploy` user. Add the public key to `/home/deploy/.ssh/authorized_keys` (bootstrap.sh accepts `DEPLOY_SSH_KEY`). Put the matching private key into both repos as `DROPLET_SSH_KEY`.
3. Populate GH repo secrets listed above on BOTH repos (backend and web). Note the per-repo scope: `STAGING_ENV_B64` / `PROD_ENV_B64` only need to live on the backend repo; `NEXT_PUBLIC_API_URL` only needs to live on the web repo. `DROPLET_HOST`, `DROPLET_USER`, `DROPLET_SSH_KEY`, `PROD_DROPLET_HOST` are needed on both.
4. Branch-protect `main` on both repos: PR required + status checks `test` + `build` (and `ci` → `verify` on the web repo).
5. Create a `develop` branch from current `main` on each repo and push.
6. First push to `develop` triggers staging deploy; `test` and `build` must be green before the SSH step runs.

## how to flip prod on
1. On the IaC side: `pulumi config set --stack prod sugarcane:createDroplet true && pulumi up`.
2. Add `PROD_DROPLET_HOST` secret on both repos; add `PROD_ENV_B64` secret on the backend repo.
3. Set repo variable `PROD_READY=true` on both repos.
4. Merge `develop` → `main`. The deploy job will now run (instead of `prod-skipped`).
