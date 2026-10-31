# SugarCane IaC — Runbook

Commands you (the user) run to bring up the dev stack and later promote to prod.
Everything below is designed so you can copy-paste from top to bottom.

---

## 0. One-time prerequisites (local machine)

```bash
# Install Pulumi (already present on your Mac)
pulumi version   # should print something

# Install doctl
brew install doctl

# Make a DigitalOcean API token (dashboard):
#   https://cloud.digitalocean.com/account/api/tokens
#   Scopes: read + write
#   Save it somewhere safe (1Password, etc.)

# Authenticate doctl so you can look up the existing droplet ID
doctl auth init          # paste the token when prompted
doctl compute droplet list
#   Note the numeric ID of ubuntu-s-1vcpu-2gb-sgp1 (IP 152.42.174.244).
#   You'll need it in step 3.
```

---

## 1. Install IaC dependencies

```bash
cd /Users/jarimbln/personal/sugarcane-proj/iac
pnpm install          # or `npm install` / `yarn install`
pnpm typecheck        # confirms the Pulumi program compiles
```

---

## 2. Pulumi login + dev stack init

```bash
pulumi login                                   # free Pulumi Cloud account
pulumi stack init sugarcane-iac/dev            # creates the dev stack
pulumi stack select sugarcane-iac/dev
```

---

## 3. Set required config

```bash
# Your SSH public key (used to create a DO SSH key resource + authorize the deploy user later)
pulumi config set sugarcane:sshPublicKey "$(cat ~/.ssh/id_ed25519_do.pub)"

# DO API token (encrypted in state)
pulumi config set --secret digitalocean:token <paste-the-do-token>

# Domain stays blank for dev — IP access only. If you want to try DO DNS later:
# pulumi config set sugarcane:domain yourdomain.com
```

---

## 4. Import the existing droplet (so Pulumi adopts it instead of trying to create a duplicate)

```bash
# Replace <DROPLET_ID> with the numeric ID from `doctl compute droplet list` above.
pulumi import digitalocean:index/droplet:Droplet dev-droplet <DROPLET_ID>
```

Pulumi will drop an auto-generated resource into `index.ts` for the import; **IGNORE** that auto-insertion — our `components/droplet.ts` already defines the resource with `protect: true` and `ignoreChanges` on `image`/`size`/`userData`. The import just records that the physical droplet (by ID) is now backing our logical resource.

---

## 5. Preview + apply

```bash
pulumi preview
```

Expected changes:

- **create** DO Project `sugarcane-dev`
- **create** DO SshKey `sugarcane-dev`
- **create** DO Firewall `sugarcane-dev-fw` (ports 22/80/443 inbound)
- **create** ProjectResources (groups the droplet under the project)
- **no change** on the droplet (it was imported)
- **no change** on DNS (domain is blank — DNS component is a no-op)
- **no change** on Spaces (useObjectStorage=false — Spaces component is a no-op)

If you see anything trying to **replace** or **delete** the droplet, STOP and share the preview output.

```bash
pulumi up        # confirm "yes" after reviewing
```

---

## 6. Bootstrap the droplet (one-time server config)

```bash
# From the iac/ directory:
scp -i ~/.ssh/id_ed25519_do scripts/bootstrap.sh root@152.42.174.244:/root/

ssh -i ~/.ssh/id_ed25519_do root@152.42.174.244 '
  DEPLOY_SSH_KEY="'"$(cat ~/.ssh/id_ed25519_do.pub)"'" bash /root/bootstrap.sh
'
```

This installs Docker + compose plugin, creates a 2 GB swapfile, adds a `deploy` user with your SSH key, enables UFW (22/80/443), installs fail2ban + unattended-upgrades, and installs Netdata (bound to 127.0.0.1:19999).

---

## 7. Generate a GHA deploy keypair (so GitHub Actions can SSH as `deploy`)

```bash
# On your Mac:
ssh-keygen -t ed25519 -N '' -f ~/.ssh/sugarcane_gha_deploy -C "gha-deploy@sugarcane"

# Add the public key to the deploy user's authorized_keys on the droplet:
ssh -i ~/.ssh/id_ed25519_do root@152.42.174.244 \
  "mkdir -p /home/deploy/.ssh && \
   echo '$(cat ~/.ssh/sugarcane_gha_deploy.pub)' >> /home/deploy/.ssh/authorized_keys && \
   chown -R deploy:deploy /home/deploy/.ssh && \
   chmod 600 /home/deploy/.ssh/authorized_keys"
```

The **private** key (`~/.ssh/sugarcane_gha_deploy`) goes into GitHub repo secrets next.

---

## 8. Seed GitHub repo secrets

In **both** repos (`sugar-cane-service` and `sugar-cane-web`), under
Settings → Secrets and variables → Actions, create these repo secrets:

| Secret name | Value |
|---|---|
| `DROPLET_HOST` | `152.42.174.244` |
| `DROPLET_USER` | `deploy` |
| `DROPLET_SSH_KEY` | the **private** key `cat ~/.ssh/sugarcane_gha_deploy` (whole file) |

Backend repo only:

| Secret name | Value |
|---|---|
| `STAGING_ENV_B64` | `base64 -i .env.staging | pbcopy` (see step 9) |

Frontend repo only:

| Secret name | Value |
|---|---|
| `NEXT_PUBLIC_API_URL` | `http://152.42.174.244/api` |

(Prod-side secrets — `PROD_DROPLET_HOST`, `PROD_ENV_B64`, plus the `PROD_READY=true` repo variable — are added later when prod goes live.)

---

## 9. Build the staging env file

```bash
cd /Users/jarimbln/personal/sugarcane-proj/sugar-cane-service
cp .env.staging.example .env.staging
# Edit .env.staging — fill in the password placeholders. The hint lines like
# `# generate: openssl rand -base64 32` tell you what to run.

# Base64-encode and copy to clipboard, then paste into GH repo secret STAGING_ENV_B64:
base64 -i .env.staging | pbcopy
```

---

## 10. Create develop branches + push

```bash
cd /Users/jarimbln/personal/sugarcane-proj/sugar-cane-service
git checkout -b develop
git add -A
git commit -m "chore(infra): add Caddy, env rendering, develop branch"
git push -u origin develop

cd /Users/jarimbln/personal/sugarcane-proj/sugar-cane-web
git checkout -b develop
git add -A
git commit -m "chore(infra): switch deploy to GHCR + droplet"
git push -u origin develop
```

Pushing `develop` triggers the staging deploy pipeline. Watch GitHub Actions:
test → build → upload env → `goose up` → `docker compose up -d`.

---

## 11. Verify

```bash
# From anywhere:
curl -i http://152.42.174.244/
curl -i http://152.42.174.244/api/healthz

# On the droplet, as deploy:
ssh -i ~/.ssh/sugarcane_gha_deploy deploy@152.42.174.244
cd /opt/sugarcane/staging
docker compose -f docker-compose.prod.yml -p sugarcane-staging ps
docker compose -f docker-compose.prod.yml -p sugarcane-staging logs --tail 50 app
```

---

## 12. When you're ready to flip prod on (later)

1. Buy the domain. Point its nameservers at DigitalOcean (`ns1/2/3.digitalocean.com`) — or use any DNS provider; the Pulumi program will only touch DO DNS if `sugarcane:domain` is set.
2. In this repo:
   ```bash
   pulumi stack init sugarcane-iac/prod
   pulumi stack select sugarcane-iac/prod
   pulumi config set sugarcane:sshPublicKey "$(cat ~/.ssh/id_ed25519_do.pub)"
   pulumi config set --secret digitalocean:token <paste>
   pulumi config set sugarcane:domain <your-domain.tld>
   pulumi config set sugarcane:useObjectStorage true     # creates a DO Spaces bucket (+$5/mo)
   pulumi config set sugarcane:createDroplet true        # creates the prod droplet (+$12/mo)
   pulumi preview && pulumi up
   ```
3. Also update `.env.production.example` → `.env.production` on your Mac, fill it in, base64, paste into `PROD_ENV_B64` GH secret on backend repo. Set `NEXT_PUBLIC_API_URL` repo secret on web repo to `https://api.yourdomain.com`. Set `PROD_DROPLET_HOST` on both repos.
4. Set repo variable `PROD_READY=true` on both repos.
5. Uncomment the DOMAIN BLOCK in `sugar-cane-service/caddy/Caddyfile` (and delete `auto_https off`).
6. Merge `develop` → `main` on each repo. Prod deploys fire.

Total monthly cost after step 12: **~$24/mo** (two droplets + Spaces). Down from the current ~$17/mo during Phase 1 (which is already a $5 saving vs today's App Platform setup).

---

## Troubleshooting

- **`pulumi preview` wants to recreate the droplet** → you forgot step 4 (`pulumi import`), or the droplet IDs don't match. Run `doctl compute droplet list` again.
- **GHA deploy fails at `scp`** → check `DROPLET_SSH_KEY` secret is the raw private key file content (including BEGIN/END lines), not base64-encoded.
- **GHA deploy fails at compose up** → the env file is probably missing a key. SSH in, `cat /opt/sugarcane/staging/.env.staging` and diff against `.env.staging.example`.
- **`http://152.42.174.244` returns Caddy's default page** → the compose stack isn't running or Caddy can't resolve `app`/`web` service names. SSH in and `docker compose ... logs caddy`.
