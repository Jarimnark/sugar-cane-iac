# A1 — Pulumi/IaC

## inputs (Pulumi config keys the user must set)
- sugarcane:domain (string, required)
- sugarcane:sshPublicKey (string, required — paste public key)
- digitalocean:token (secret, required)
- cloudflare:apiToken (secret, required)
- cloudflare:accountId (string, required)
- sugarcane:createDroplet (bool, prod only; default false)

## outputs (stack outputs; downstream agents may read)
- dropletIp (string)
- dropletId (string)
- reservedIp (string | undefined)
- r2Endpoint (string)
- r2AccessKeyId (secret)
- r2SecretAccessKey (secret)
- dnsRecords (string[])

## files touched
- iac/Pulumi.yaml
- iac/Pulumi.dev.yaml
- iac/Pulumi.prod.yaml
- iac/package.json
- iac/tsconfig.json
- iac/.gitignore
- iac/index.ts
- iac/components/droplet.ts
- iac/components/dns.ts
- iac/components/r2.ts
- iac/scripts/cloud-init.yaml
- iac/README.md
- iac/handoffs/a1-pulumi.md

## assumptions
- Existing dev droplet ID is obtained manually by the user via `doctl compute droplet list` (ID is numeric, resource adopts via `pulumi import digitalocean:index/droplet:Droplet dev-droplet <ID>`).
- Cloudflare zone for `sugarcane:domain` already exists (we use `cloudflare.getZone` data source, we do NOT create the zone).
- `sugarcane:region = sgp1`, `sugarcane:dropletSize = s-1vcpu-2gb` for both stacks (matches existing dev droplet).
- Caddy on the droplet terminates TLS. All DNS records are `proxied: false` (grey cloud).
- Dev DNS always targets `sugarcane:existingDropletIp` (152.42.174.244), independent of whether the Pulumi-managed droplet resource is adopted yet — so DNS can be created without the import being done first.
- Prod DNS/reserved-IP are only materialized when `sugarcane:createDroplet = true`.
- R2 buckets are named `sugarcane-dev-uploads` and `sugarcane-prod-uploads`, located `APAC`.
- R2 S3 creds derivation: `access_key_id = token.id`, `secret_access_key = sha256(token.value)` per Cloudflare's R2 S3 compat scheme. If the final permission-group IDs for "Workers R2 Storage Bucket Item Read/Write" don't match in your account, the token resource will error — easy fix is to look them up in `cloudflare.getApiTokenPermissionGroups` once account is confirmed.
- `cloud-init.yaml` was updated by another agent to the richer template with a `${deploy_ssh_key}` placeholder; `components/droplet.ts` substitutes the configured `sugarcane:sshPublicKey` into that placeholder at read time.
- No lockfile committed — downstream agent / user runs `pnpm i` (or npm/yarn) themselves.

## blockers for downstream agents
(none)

## manual steps the user must run before `pulumi up` on dev stack
1. `cd iac && pnpm i` (or npm/yarn)
2. `pulumi login`
3. `pulumi stack init organization/sugarcane-iac/dev`
4. Set required config:
   - `pulumi config set sugarcane:domain <your-domain.tld>`
   - `pulumi config set sugarcane:sshPublicKey "$(cat ~/.ssh/id_ed25519_do.pub)"`
   - `pulumi config set cloudflare:accountId <cf-account-id>`
   - `pulumi config set --secret digitalocean:token <do-pat>`
   - `pulumi config set --secret cloudflare:apiToken <cf-api-token>`
5. `doctl compute droplet list` — copy the numeric ID of `ubuntu-s-1vcpu-2gb-sgp1` (152.42.174.244)
6. `pulumi import digitalocean:index/droplet:Droplet dev-droplet <DROPLET_ID>`
7. `pulumi preview` — should show only additive changes (DO project, ssh key, firewall, DNS, R2 bucket, R2 token). The droplet itself should be a no-op (adopted).
8. `pulumi up`
