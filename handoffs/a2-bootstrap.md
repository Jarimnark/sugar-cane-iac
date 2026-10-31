# A2 — Droplet Bootstrap

## inputs (what the caller must provide)
- Environment: Ubuntu 24.04 x86_64
- Env var `DEPLOY_SSH_KEY` (public key, OpenSSH format)
- cloud-init consumer must substitute `${deploy_ssh_key}` placeholder before passing userData

## outputs (what downstream can rely on)
- /opt/sugarcane/{staging,prod} dirs owned by `deploy:deploy`
- Docker Engine + compose plugin installed and running
- 2GB swap at /swapfile active and in /etc/fstab
- UFW enabled with 22/80/443/tcp open
- fail2ban + unattended-upgrades running
- Netdata on 127.0.0.1:19999 (not public)
- Marker file /var/log/sugarcane-bootstrap.done

## files touched
- iac/scripts/cloud-init.yaml
- iac/scripts/bootstrap.sh
- iac/handoffs/a2-bootstrap.md

## assumptions
- Target OS is Ubuntu 24.04 LTS exactly; bootstrap.sh hard-fails on any other distro/version.
- The `deploy` user has a locked password; access is SSH-key only via the key injected by cloud-init or `DEPLOY_SSH_KEY` env var passed to bootstrap.sh.
- Passwordless `sudo` for `deploy` is scoped to `/usr/bin/docker` and `/bin/systemctl restart docker` only, via `/etc/sudoers.d/deploy`.
- Caddy is run inside the compose stack (A3's responsibility); nothing Caddy-related is installed on the host.
- A1 is responsible for substituting `${deploy_ssh_key}` into cloud-init.yaml at Pulumi render time (e.g. `cloudInit.replace('${deploy_ssh_key}', pulumiConfig.sshPublicKey)`).
- Netdata kickstart script URL `https://get.netdata.cloud/kickstart.sh` with `--non-interactive --disable-telemetry` is the canonical install path; agent listens on 127.0.0.1:19999 and is not exposed through UFW.
- The compose project root `/opt/sugarcane/{staging,prod}` is created empty here; A3 renders `docker-compose.prod.yml` and the stack `.env` into it at deploy time.
- GHA deploy workflow performs `docker login ghcr.io` as `deploy`; no pre-pull is performed in bootstrap.
- Marker file `/var/log/sugarcane-bootstrap.done` is the idempotency fence; `FORCE=1` in bootstrap.sh overrides it.

## blockers for downstream agents
(none)

## manual steps the user must run on the EXISTING droplet
1. Copy `iac/scripts/bootstrap.sh` to the droplet (`scp ... root@152.42.174.244:/root/`).
2. SSH as root: `DEPLOY_SSH_KEY='ssh-ed25519 AAAA... user@host' bash /root/bootstrap.sh`.
3. Verify summary output.
