#!/usr/bin/env bash
# SugarCane droplet bootstrap (Ubuntu 24.04 LTS).
# Idempotent companion to cloud-init.yaml for the existing dev droplet
# that never ran cloud-init. Re-run safe. Set FORCE=1 to re-run after
# the completion marker exists.
#
# Usage:
#   DEPLOY_SSH_KEY='ssh-ed25519 AAAA... user@host' bash /root/bootstrap.sh
#   FORCE=1 DEPLOY_SSH_KEY='...' bash /root/bootstrap.sh

set -euo pipefail

trap 'echo "[bootstrap] ERROR on line ${LINENO}" >&2' ERR

MARKER="/var/log/sugarcane-bootstrap.done"
DEPLOY_USER="deploy"
DEPLOY_HOME="/home/${DEPLOY_USER}"
SUGARCANE_ROOT="/opt/sugarcane"

log() { printf '[bootstrap] %s\n' "$*"; }

require_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo "[bootstrap] must run as root" >&2
    exit 1
  fi
}

check_ubuntu_2404() {
  if [ ! -r /etc/os-release ]; then
    echo "[bootstrap] /etc/os-release missing; refusing to run" >&2
    exit 1
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "${ID:-}" != "ubuntu" ] || [ "${VERSION_ID:-}" != "24.04" ]; then
    echo "[bootstrap] expected Ubuntu 24.04 (got ID=${ID:-?} VERSION_ID=${VERSION_ID:-?})" >&2
    exit 1
  fi
}

short_circuit_if_done() {
  if [ -f "${MARKER}" ] && [ -z "${FORCE:-}" ]; then
    log "marker ${MARKER} present and FORCE unset; nothing to do"
    print_summary
    exit 0
  fi
}

install_packages() {
  log "installing base packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y \
    ca-certificates \
    curl \
    gnupg \
    lsb-release \
    ufw \
    fail2ban \
    unattended-upgrades \
    zstd \
    jq \
    wget
}

write_sysctl() {
  log "writing /etc/sysctl.d/10-sugarcane.conf"
  cat > /etc/sysctl.d/10-sugarcane.conf <<'EOF'
# SugarCane kernel tuning
vm.swappiness=10
net.core.somaxconn=4096
EOF
  sysctl --system >/dev/null || true
}

write_fail2ban() {
  log "writing /etc/fail2ban/jail.local"
  mkdir -p /etc/fail2ban
  cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5
backend  = systemd

[sshd]
enabled  = true
port     = ssh
maxretry = 5
bantime  = 1h
EOF
}

write_auto_upgrades() {
  log "writing /etc/apt/apt.conf.d/20auto-upgrades"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Download-Upgradeable-Packages "1";
EOF
}

ensure_deploy_user() {
  log "ensuring deploy user"
  if ! id -u "${DEPLOY_USER}" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "${DEPLOY_USER}"
    passwd -l "${DEPLOY_USER}" >/dev/null
  fi
  # sudo scope (passwordless for just docker + docker service restart)
  cat > "/etc/sudoers.d/${DEPLOY_USER}" <<EOF
${DEPLOY_USER} ALL=(ALL) NOPASSWD:/usr/bin/docker, /bin/systemctl restart docker
EOF
  chmod 0440 "/etc/sudoers.d/${DEPLOY_USER}"
  visudo -cf "/etc/sudoers.d/${DEPLOY_USER}" >/dev/null

  # docker group may not exist until Docker is installed; create it now so
  # we can enroll the user, then re-add after Docker install just in case.
  getent group docker >/dev/null || groupadd docker
  usermod -aG docker,sudo "${DEPLOY_USER}"
}

write_deploy_ssh_key() {
  if [ -z "${DEPLOY_SSH_KEY:-}" ]; then
    log "DEPLOY_SSH_KEY not provided; skipping authorized_keys write"
    return 0
  fi
  log "writing deploy authorized_keys"
  install -d -m 0700 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "${DEPLOY_HOME}/.ssh"
  local ak="${DEPLOY_HOME}/.ssh/authorized_keys"
  if [ -f "${ak}" ] && grep -qF "${DEPLOY_SSH_KEY}" "${ak}"; then
    log "deploy ssh key already present"
  else
    printf '%s\n' "${DEPLOY_SSH_KEY}" >> "${ak}"
  fi
  chmod 600 "${ak}"
  chown "${DEPLOY_USER}:${DEPLOY_USER}" "${ak}"
}

# Step 1
setup_swap() {
  log "step 1: swap"
  if swapon --show 2>/dev/null | grep -q '^/swapfile'; then
    log "swapfile already active"
  else
    if [ ! -f /swapfile ]; then
      fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
  fi
  if ! grep -qE '^/swapfile\s' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
}

# Step 2
install_docker() {
  log "step 2: docker engine"
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    log "docker already installed"
    return 0
  fi
  install -m 0755 -d /etc/apt/keyrings
  if [ ! -s /etc/apt/keyrings/docker.gpg ]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
  fi
  local ubuntu_codename arch
  ubuntu_codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
  arch="$(dpkg --print-architecture)"
  echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${ubuntu_codename} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  # Re-apply docker group membership for deploy (group now exists for real).
  if id -u "${DEPLOY_USER}" >/dev/null 2>&1; then
    usermod -aG docker "${DEPLOY_USER}"
  fi
}

# Step 3
enable_docker() {
  log "step 3: enable docker"
  systemctl enable --now docker
}

# Step 4
setup_ufw() {
  log "step 4: ufw"
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow 22/tcp
  ufw allow 80/tcp
  ufw allow 443/tcp
  ufw --force enable
}

# Step 5
enable_security_services() {
  log "step 5: fail2ban + unattended-upgrades"
  systemctl enable --now fail2ban
  systemctl enable --now unattended-upgrades
}

# Step 6
make_sugarcane_dirs() {
  log "step 6: /opt/sugarcane"
  mkdir -p "${SUGARCANE_ROOT}/staging" "${SUGARCANE_ROOT}/prod"
  chown -R "${DEPLOY_USER}:${DEPLOY_USER}" "${SUGARCANE_ROOT}"
}

# Step 7
install_netdata() {
  log "step 7: netdata"
  if ! command -v netdata >/dev/null 2>&1; then
    wget -O /tmp/netdata-kickstart.sh https://get.netdata.cloud/kickstart.sh
    sh /tmp/netdata-kickstart.sh --non-interactive --disable-telemetry
  else
    log "netdata already installed"
  fi
  local conf="/etc/netdata/netdata.conf"
  mkdir -p /etc/netdata
  if [ -f "${conf}" ]; then
    if grep -qE '^\s*bind to\s*=' "${conf}"; then
      sed -i 's|^\s*bind to\s*=.*|    bind to = 127.0.0.1|' "${conf}"
    else
      printf '\n[web]\n    bind to = 127.0.0.1\n' >> "${conf}"
    fi
  else
    printf '[web]\n    bind to = 127.0.0.1\n' > "${conf}"
  fi
  systemctl restart netdata || true
}

# Step 8
write_marker() {
  log "step 8: marker"
  echo "bootstrap.sh done at $(date -u +%FT%TZ)" > "${MARKER}"
}

print_summary() {
  echo
  echo "===== bootstrap summary ====="
  if command -v docker >/dev/null 2>&1; then
    docker --version || true
    docker compose version || true
  else
    echo "docker: not installed"
  fi
  if command -v ufw >/dev/null 2>&1; then
    ufw status | head -3 || true
  fi
  swapon --show || true
  if command -v systemctl >/dev/null 2>&1; then
    printf 'netdata active: %s\n' "$(systemctl is-active netdata 2>/dev/null || echo unknown)"
  fi
  echo "============================="
}

main() {
  require_root
  check_ubuntu_2404
  short_circuit_if_done

  install_packages
  write_sysctl
  write_fail2ban
  write_auto_upgrades
  ensure_deploy_user
  write_deploy_ssh_key

  setup_swap                 # 1
  install_docker             # 2
  enable_docker              # 3
  setup_ufw                  # 4
  enable_security_services   # 5
  make_sugarcane_dirs        # 6
  install_netdata            # 7
  write_marker               # 8

  print_summary
}

main "$@"
