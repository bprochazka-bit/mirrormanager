#!/usr/bin/env bash
# lib/rpm.sh — RPM repository mirroring backend (reposync + createrepo_c)
# Sourced by common.sh on demand when REPO_TYPE=rpm.
# INSTALL_ROOT, MIRROR_BASE, GPG_KEY_DIR, LOG_DIR, DRY_RUN, VERBOSE
# must already be set by the caller.

# ── Dependency check ──────────────────────────────────────────────────────────

check_rpm_deps() {
  local missing=()
  for cmd in reposync createrepo_c; do
    command -v "${cmd}" &>/dev/null || missing+=("${cmd}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing RPM tools: ${missing[*]}"
    err "See: ${INSTALL_ROOT}/docs/rpm-deps.md"
    die "Cannot sync RPM repos without reposync and createrepo_c"
  fi
}

# ── Temporary dnf config ──────────────────────────────────────────────────────
# reposync on a Debian host needs its own dnf.conf + .repo file since
# /etc/dnf/ won't exist.

make_dnf_conf() {
  local name="$1"
  local work_dir="$2"
  local dnf_conf="${work_dir}/dnf.conf"
  local repo_file="${work_dir}/${name}.repo"

  cat > "${dnf_conf}" << EOF
[main]
cachedir=${work_dir}/cache
logfile=${work_dir}/dnf.log
reposdir=${work_dir}
gpgcheck=0
EOF

  {
    echo "[${name}]"
    echo "name=${REPO_DESC:-${name}}"
    echo "enabled=1"

    if   [[ -n "${REPO_BASEURL:-}" ]];   then echo "baseurl=${REPO_BASEURL}"
    elif [[ -n "${REPO_MIRRORLIST:-}" ]]; then echo "mirrorlist=${REPO_MIRRORLIST}"
    elif [[ -n "${REPO_METALINK:-}" ]];   then echo "metalink=${REPO_METALINK}"
    elif [[ -n "${REPO_URL:-}" ]];        then echo "baseurl=${REPO_URL}"
    else die "[${name}] No URL defined"
    fi

    if [[ "${REPO_GPG_CHECK:-true}" == "true" && -n "${REPO_GPG_KEY:-}" ]]; then
      echo "gpgcheck=1"
      echo "gpgkey=file://${REPO_GPG_KEY}"
    else
      echo "gpgcheck=0"
    fi

    if [[ -n "${REPO_RHEL_CERT:-}" && -n "${REPO_RHEL_KEY:-}" ]]; then
      echo "sslclientcert=${REPO_RHEL_CERT}"
      echo "sslclientkey=${REPO_RHEL_KEY}"
      echo "sslverify=1"
      echo "sslcacert=${INSTALL_ROOT}/keys/rhel-certs/redhat-uep.pem"
    fi
  } > "${repo_file}"

  echo "${dnf_conf}"
}

# ── RPM arch translation ──────────────────────────────────────────────────────

translate_arches() {
  # Accepts Debian-style arch names and emits RPM equivalents
  local -a out=()
  for a in $*; do
    case "${a}" in
      amd64)  out+=(x86_64)  ;;
      arm64)  out+=(aarch64) ;;
      i386)   out+=(i686)    ;;
      *)      out+=("${a}")  ;;
    esac
  done
  echo "${out[@]}"
}

# ── Main RPM sync ─────────────────────────────────────────────────────────────

sync_repo_rpm() {
  local name="$1"
  check_rpm_deps

  local log_file="${LOG_DIR}/${name}.log"
  local work_dir
  work_dir=$(mktemp -d "/tmp/repomirror-${name}-XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '${work_dir}'" RETURN

  local dnf_conf
  dnf_conf=$(make_dnf_conf "${name}" "${work_dir}")

  # Translate arch names
  mapfile -t arch_list < <(translate_arches ${REPO_ARCH:-x86_64} | tr ' ' '\n')

  local repo_id="${REPO_REPOID:-${name}}"

  local -a cmd=(
    reposync
    --config="${dnf_conf}"
    --repoid="${repo_id}"
    --download-path="${REPO_MIRROR_DIR}"
    --norepopath
  )

  for a in "${arch_list[@]}"; do
    cmd+=(--arch="${a}")
  done
  cmd+=(--arch=noarch)

  [[ "${REPO_NEWEST_ONLY:-false}" == "true" ]] && cmd+=(--newest-only)
  [[ "${REPO_DELETE_OLD:-false}"  == "true" ]] && cmd+=(--delete)
  [[ "${VERBOSE:-false}"          == "true" ]] && cmd+=(--verbose)
  [[ -n "${REPO_EXTRA_REPOSYNC_OPTS:-}" ]]     && cmd+=($REPO_EXTRA_REPOSYNC_OPTS)

  if ${DRY_RUN}; then
    log "[dry-run][rpm] Would run: ${cmd[*]}"
    log "[dry-run][rpm] Would run: createrepo_c ${REPO_MIRROR_DIR}"
    return 0
  fi

  mkdir -p "${REPO_MIRROR_DIR}"

  log "[${name}] reposync starting…"
  if ! "${cmd[@]}" >> "${log_file}" 2>&1; then
    err "[${name}] reposync failed — see ${log_file}"
    return 1
  fi

  log "[${name}] Running createrepo_c…"
  if ! createrepo_c --update --workers 2 "${REPO_MIRROR_DIR}" >> "${log_file}" 2>&1; then
    err "[${name}] createrepo_c failed — see ${log_file}"
    return 1
  fi

  [[ -n "${REPO_GPG_KEY:-}" && -f "${REPO_GPG_KEY}" ]] && \
    install_gpg_key "${REPO_GPG_KEY}" "${name}" || true

  info "[${name}] ✓ RPM sync complete"
  return 0
}

# ── Import from .repo file ────────────────────────────────────────────────────

import_repo_file() {
  local repo_file="$1"
  local gpg_key="${2:-}"

  [[ -f "${repo_file}" ]] || die ".repo file not found: ${repo_file}"
  log "Importing RPM repos from ${repo_file}"

  local imported=0
  local current_id=""
  declare -A current=()

  flush_rpm_conf() {
    [[ -z "${current_id}" ]] && return
    local name
    name=$(echo "${current_id}" | tr -cd '[:alnum:]-_' | tr '[:upper:]' '[:lower:]')
    local conf="${CONF_DIR}/${name}.conf"

    if [[ -f "${conf}" ]] && ! ${FORCE}; then
      warn "Config exists for '${name}' — skipping"
      current_id=""
      current=()
      return
    fi

    mkdir -p "${CONF_DIR}"

    local key_line=""
    if [[ -n "${gpg_key}" ]]; then
      install_gpg_key "${gpg_key}" "${name}"
      key_line="REPO_GPG_KEY=\"${GPG_KEY_DIR}/${name}.gpg\""
    elif [[ -n "${current[gpgkey]:-}" ]]; then
      key_line="# Upstream gpgkey: ${current[gpgkey]}"
    fi

    local url_line=""
    if   [[ -n "${current[baseurl]:-}" ]];   then url_line="REPO_URL=\"${current[baseurl]}\""
    elif [[ -n "${current[mirrorlist]:-}" ]]; then url_line="REPO_MIRRORLIST=\"${current[mirrorlist]}\""
    elif [[ -n "${current[metalink]:-}" ]];   then url_line="REPO_METALINK=\"${current[metalink]}\""
    fi

    cat > "${conf}" << CONFEOF
# Auto-imported from ${repo_file} on $(date -Iseconds)
REPO_TYPE="rpm"
REPO_NAME="${name}"
REPO_REPOID="${current_id}"
REPO_DESC="${current[name]:-${name}}"
${url_line}
REPO_ARCH="x86_64 aarch64"
REPO_SUITE="${name}"
REPO_COMPONENTS="Packages"
REPO_ENABLED="${current[enabled]:-true}"
REPO_GPG_CHECK="${current[gpgcheck]:-true}"
REPO_NEWEST_ONLY="false"
REPO_DELETE_OLD="false"
REPO_TAGS=""
${key_line}
# REPO_EXTRA_REPOSYNC_OPTS=""
CONFEOF

    info "Created: ${conf}"
    ((imported++)) || true
    current_id=""
    current=()
  }

  while IFS= read -r line; do
    line="${line%%#*}"
    line="${line//[$'\t' ]}"
    [[ -z "${line}" ]] && continue

    if [[ "${line}" =~ ^\[(.+)\]$ ]]; then
      flush_rpm_conf
      current_id="${BASH_REMATCH[1]}"
      current=()
    elif [[ "${line}" =~ ^([^=]+)=(.*)$ ]]; then
      current["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done < "${repo_file}"
  flush_rpm_conf

  log "Imported ${imported} RPM repo(s). Run 'mirror-sync' to start mirroring."
}
