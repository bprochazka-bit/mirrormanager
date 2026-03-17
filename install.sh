#!/usr/bin/env bash
# install.sh — Bootstrap /opt/repomirror on the mirror server or a client machine.
#
# This script handles OS-level integration only. The tools themselves are
# already in place under /opt/repomirror — just extract the tarball first:
#
#   sudo tar xzf repomirror.tar.gz -C /
#   sudo /opt/repomirror/install.sh [server|client]
#
# Usage:
#   sudo ./install.sh server    # Mirror server: user, perms, deps, systemd
#   sudo ./install.sh client    # Client machine: symlinks + mirror URL config
set -euo pipefail

INSTALL_TYPE="${1:-server}"
OPT_DIR="/opt/repomirror"
MIRROR_USER="${MIRROR_USER:-mirror}"
INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
info() { echo -e "${GREEN}[install]${RESET} $*"; }
log()  { echo -e "${CYAN}[install]${RESET} $*"; }
warn() { echo -e "${YELLOW}[warn]${RESET} $*" >&2; }
die()  { echo -e "${RED}[error]${RESET} $*" >&2; exit 1; }

[[ ${EUID} -eq 0 ]] || die "Please run as root: sudo ${BASH_SOURCE[0]} [server|client]"
[[ -d "${OPT_DIR}" ]] || die "${OPT_DIR} not found. Extract the tarball first:\n  sudo tar xzf repomirror.tar.gz -C /"

# ── Symlink a binary into /usr/local/bin ──────────────────────────────────────
link_bin() {
  local name="$1"
  local target="${OPT_DIR}/bin/${name}"
  local link="${INSTALL_PREFIX}/bin/${name}"
  [[ -x "${target}" ]] || die "Binary not found or not executable: ${target}"
  ln -sf "${target}" "${link}"
  info "Symlinked: ${link} → ${target}"
}

# ── Server install ────────────────────────────────────────────────────────────
install_server() {
  log "Setting up repomirror server in ${OPT_DIR}…"
  echo ""

  # ── 1. System dependencies ──────────────────────────────────────────────────
  log "Installing apt dependencies…"
  apt-get install -y --quiet debmirror curl jq gpg file util-linux 2>/dev/null || \
    warn "apt-get failed — install debmirror, curl, jq, gpg manually if needed"

  log "Installing RPM mirroring tools…"
  if apt-get install -y --quiet createrepo-c python3-dnf 2>/dev/null; then
    info "createrepo_c + python3-dnf installed"
    # Ensure reposync is on PATH
    if ! command -v reposync &>/dev/null; then
      cat > /usr/local/bin/reposync << 'WRAPPER'
#!/bin/bash
exec python3 -m dnf reposync "$@"
WRAPPER
      chmod +x /usr/local/bin/reposync
      info "Created reposync wrapper at /usr/local/bin/reposync"
    fi
  else
    warn "python3-dnf not available via apt."
    warn "RPM mirroring needs reposync + createrepo_c."
    warn "See: ${OPT_DIR}/docs/rpm-deps.md for installation options."
  fi

  # ── 2. mirror system user ───────────────────────────────────────────────────
  if ! id "${MIRROR_USER}" &>/dev/null; then
    useradd --system \
            --shell /bin/bash \
            --home-dir "${OPT_DIR}" \
            --no-create-home \
            "${MIRROR_USER}"
    info "Created system user: ${MIRROR_USER}"
  else
    info "System user already exists: ${MIRROR_USER}"
  fi

  # ── 3. Directory permissions ────────────────────────────────────────────────
  # Everything under /opt/repomirror is owned by mirror, world-readable
  # except keys/ which is restricted.
  chown -R "${MIRROR_USER}:${MIRROR_USER}" "${OPT_DIR}"
  chmod 755 "${OPT_DIR}"
  chmod 755 "${OPT_DIR}/bin"
  chmod 755 "${OPT_DIR}/lib"
  chmod 755 "${OPT_DIR}/mirrors"
  chmod 755 "${OPT_DIR}/mirrors/_index"
  chmod 755 "${OPT_DIR}/mirrors/_keys"
  chmod 755 "${OPT_DIR}/conf.d"
  chmod 755 "${OPT_DIR}/logs"
  chmod 755 "${OPT_DIR}/docs"
  chmod 700 "${OPT_DIR}/keys"                   # keys are not world-readable
  chmod 700 "${OPT_DIR}/keys/rhel-certs" 2>/dev/null || true
  chmod 644 "${OPT_DIR}/mirror-sync.conf"
  chmod +x  "${OPT_DIR}/bin/"*
  info "Permissions set"

  # ── 4. Symlink binaries ─────────────────────────────────────────────────────
  link_bin mirror-sync
  link_bin repo-add
  link_bin rhel-cert-install

  # ── 5. Systemd ──────────────────────────────────────────────────────────────
  log "Installing systemd units…"
  install -m 644 "${OPT_DIR}/systemd/mirror-sync.service" /etc/systemd/system/
  install -m 644 "${OPT_DIR}/systemd/mirror-sync.timer"   /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable --now mirror-sync.timer
  info "Systemd timer enabled (runs every 6h)"

  # ── 6. Edit the global config ───────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}Server installation complete!${RESET}"
  echo ""
  echo -e "  ${BOLD}Next steps:${RESET}"
  echo ""
  echo -e "  1. Set your mirror's public URL in:"
  echo -e "     ${CYAN}${OPT_DIR}/mirror-sync.conf${RESET}  (uncomment MIRROR_BASE_URL)"
  echo ""
  echo -e "  2. Add repos — either import or write .conf files manually:"
  echo -e "     ${CYAN}mirror-sync --import-sources /etc/apt/sources.list --gpg-key /path/to/key.gpg${RESET}"
  echo -e "     ${CYAN}mirror-sync --import-repo /etc/yum.repos.d/myrepo.repo${RESET}"
  echo -e "     Example configs: ${CYAN}${OPT_DIR}/conf.d/*.conf.example${RESET}"
  echo ""
  echo -e "  3. For RHEL repos, install subscription certs first:"
  echo -e "     ${CYAN}rhel-cert-install --import /path/to/rhel-certs.tar.gz${RESET}"
  echo ""
  echo -e "  4. Run your first sync:"
  echo -e "     ${CYAN}sudo -u ${MIRROR_USER} mirror-sync${RESET}"
  echo ""
  echo -e "  5. Serve ${CYAN}${OPT_DIR}/mirrors/${RESET} via nginx or Apache."
  echo -e "     The browsable index will be at:"
  echo -e "     ${CYAN}${OPT_DIR}/mirrors/_index/index.html${RESET}"
  echo ""
  echo -e "  6. On each client machine:"
  echo -e "     ${CYAN}sudo /opt/repomirror/install.sh client${RESET}"
  echo -e "     or just run ${CYAN}repo-add${RESET} directly and enter the mirror URL when prompted."
}

# ── Client install ────────────────────────────────────────────────────────────
install_client() {
  log "Setting up repomirror client tools…"
  echo ""

  # Dependencies
  if command -v apt-get &>/dev/null; then
    apt-get install -y --quiet curl jq whiptail 2>/dev/null || \
      warn "apt-get failed — install curl, jq, whiptail manually"
  elif command -v dnf &>/dev/null; then
    dnf install -y --quiet curl jq newt 2>/dev/null || \
      warn "dnf failed — install curl, jq manually"
  fi

  link_bin repo-add

  # Save mirror URL
  mkdir -p /etc/repomirror
  if [[ ! -f /etc/repomirror/mirror-url ]]; then
    read -rp "Enter mirror server base URL (e.g. http://mirror.internal): " mirror_url
    echo "${mirror_url%/}" > /etc/repomirror/mirror-url
    info "Mirror URL saved to /etc/repomirror/mirror-url"
  else
    info "Mirror URL already configured: $(cat /etc/repomirror/mirror-url)"
  fi

  echo ""
  echo -e "${BOLD}Client installation complete!${RESET}"
  echo -e "  Run ${CYAN}repo-add${RESET} to browse and add repositories."
  echo -e "  Run ${CYAN}repo-add --list${RESET} to see all available repos."
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "${INSTALL_TYPE}" in
  server) install_server ;;
  client) install_client ;;
  *) die "Usage: $0 [server|client]" ;;
esac
