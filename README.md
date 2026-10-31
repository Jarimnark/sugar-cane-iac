# sugar-cane-iac

Pulumi project (TypeScript) that manages SugarCane infrastructure on DigitalOcean.

Stacks:
- `dev`  — adopts the existing droplet `152.42.174.244` (sgp1, s-1vcpu-2gb). No domain → access via IP over HTTP. MinIO for uploads.
- `prod` — gated by `sugarcane:createDroplet` (default `false`). When flipped, creates a fresh droplet + reserved IP + optional DO Spaces bucket + DO DNS records.

## Full step-by-step: see [`RUNBOOK.md`](./RUNBOOK.md)

The runbook is designed to be copy-paste from top to bottom. Start there.

## Project layout

```
iac/
├── index.ts                   # entrypoint
├── components/
│   ├── droplet.ts             # DO droplet + firewall + reserved IP (prod)
│   ├── dns.ts                 # DO DNS zone + A records (no-op if domain is empty)
│   └── spaces.ts              # DO Spaces bucket (gated by useObjectStorage)
├── scripts/
│   ├── cloud-init.yaml        # server-side bootstrap for freshly created droplets
│   ├── bootstrap.sh           # idempotent bootstrap for the EXISTING dev droplet
│   ├── backup.sh              # pg_dumpall → S3 (R2 / Spaces / MinIO) with retention
│   └── install-backup-cron.sh # installs a systemd timer that runs backup.sh daily
├── handoffs/                  # per-sub-agent handoff notes (historical, informational)
├── Pulumi.dev.yaml            # dev stack config
├── Pulumi.prod.yaml           # prod stack config (createDroplet=false by default)
└── RUNBOOK.md                 # the executable guide — start here
```

## Required Pulumi config

Per stack:

```bash
pulumi config set sugarcane:sshPublicKey "$(cat ~/.ssh/id_ed25519_do.pub)"
pulumi config set --secret digitalocean:token <paste-DO-API-token>
# Optional (both default to blank/false, DNS + Spaces become no-ops):
pulumi config set sugarcane:domain <your-domain.tld>
pulumi config set sugarcane:useObjectStorage true
```

Everything else is baked into `Pulumi.{dev,prod}.yaml`.

## Stack outputs

- `dropletIp` — public IPv4 (reserved IP on prod when the stack is active)
- `dropletId` — DO droplet numeric ID
- `reservedIp` — prod only
- `spacesEndpoint` — DO Spaces endpoint (empty string when `useObjectStorage=false`)
- `spacesBucket` — bucket name
- `dnsRecords` — FQDNs created in DO DNS (empty when `domain=""`)
