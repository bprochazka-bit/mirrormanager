#!/usr/bin/env bash
# lib/common.sh — shared functions for mirror-sync
# Sourced by bin/mirror-sync; not executed directly.
# INSTALL_ROOT, CONF_DIR, MIRROR_BASE, INDEX_DIR, GPG_KEY_DIR, LOG_DIR,
# DRY_RUN, VERBOSE, FORCE must already be set by the caller.

# ── Repo discovery ────────────────────────────────────────────────────────────

find_repos() {
  [[ -d "${CONF_DIR}" ]] || return
  find "${CONF_DIR}" -maxdepth 1 -name '*.conf' -printf '%f\n' \
    | sed 's/\.conf$//' | sort
}

load_repo_conf() {
  local name="$1"
  local conf="${CONF_DIR}/${name}.conf"
  [[ -f "${conf}" ]] || die "No config found for repo '${name}': ${conf}"

  # Reset all variables before sourcing
  REPO_TYPE=""
  REPO_NAME=""
  REPO_DESC=""
  REPO_URL=""
  REPO_SUITE=""
  REPO_COMPONENTS=""
  REPO_ARCH=""
  REPO_GPG_KEY=""
  REPO_MIRROR_DIR=""
  REPO_METHOD=""
  REPO_EXTRA_DEBMIRROR_OPTS=""
  REPO_ENABLED="true"
  REPO_TAGS=""
  # RPM-specific
  REPO_REPOID=""
  REPO_BASEURL=""
  REPO_MIRRORLIST=""
  REPO_METALINK=""
  REPO_GPG_CHECK="true"
  REPO_NEWEST_ONLY="false"
  REPO_DELETE_OLD="false"
  REPO_EXTRA_REPOSYNC_OPTS=""
  REPO_RHEL_CERT=""
  REPO_RHEL_KEY=""

  # shellcheck source=/dev/null
  source "${conf}"

  # Normalise / set defaults
  REPO_NAME="${REPO_NAME:-${name}}"
  REPO_TYPE="${REPO_TYPE:-deb}"
  REPO_MIRROR_DIR="${REPO_MIRROR_DIR:-${MIRROR_BASE}/${name}}"

  if [[ "${REPO_TYPE}" == "deb" ]]; then
    REPO_METHOD="${REPO_METHOD:-http}"
    REPO_ARCH="${REPO_ARCH:-amd64}"
    [[ -n "${REPO_URL}" ]]        || die "[${name}] REPO_URL is required"
    [[ -n "${REPO_SUITE}" ]]      || die "[${name}] REPO_SUITE is required"
    [[ -n "${REPO_COMPONENTS}" ]] || die "[${name}] REPO_COMPONENTS is required"
  elif [[ "${REPO_TYPE}" == "rpm" ]]; then
    REPO_ARCH="${REPO_ARCH:-x86_64}"
    REPO_SUITE="${REPO_SUITE:-${name}}"
    REPO_COMPONENTS="${REPO_COMPONENTS:-Packages}"
    local has_url="${REPO_URL}${REPO_BASEURL}${REPO_MIRRORLIST}${REPO_METALINK}"
    [[ -n "${has_url}" ]] || \
      die "[${name}] One of REPO_URL / REPO_BASEURL / REPO_MIRRORLIST / REPO_METALINK is required"
  else
    die "[${name}] Unknown REPO_TYPE '${REPO_TYPE}'. Must be 'deb' or 'rpm'"
  fi
}

list_repos() {
  mapfile -t repos < <(find_repos)
  if [[ ${#repos[@]} -eq 0 ]]; then
    echo "No repos configured in ${CONF_DIR}"
    return
  fi
  printf "%-25s %-5s %-10s %s\n" "NAME" "TYPE" "ENABLED" "DESCRIPTION"
  printf "%-25s %-5s %-10s %s\n" \
    "─────────────────────────" "─────" "───────" "──────────────────────────────"
  for r in "${repos[@]}"; do
    load_repo_conf "${r}"
    printf "%-25s %-5s %-10s %s\n" \
      "${REPO_NAME}" "${REPO_TYPE}" "${REPO_ENABLED}" "${REPO_DESC:-—}"
  done
}

# ── GPG key management ────────────────────────────────────────────────────────

install_gpg_key() {
  # Install upstream GPG key to canonical location: GPG_KEY_DIR/<name>.gpg
  # Accepts ASCII-armoured (.asc) or binary (.gpg) input.
  local src="$1"
  local repo_name="$2"
  local dest="${GPG_KEY_DIR}/${repo_name}.gpg"

  [[ -f "${src}" ]] || die "GPG key not found: ${src}"

  if ${DRY_RUN}; then
    log "[dry-run] Would install GPG key: ${src} → ${dest}"
    echo "${dest}"
    return
  fi

  if file "${src}" | grep -qE 'PGP|ASCII'; then
    gpg --dearmor < "${src}" > "${dest}"
  else
    install -m 644 "${src}" "${dest}"
  fi
  chmod 644 "${dest}"
  info "Installed GPG key: ${dest}"
  echo "${dest}"
}

# ── Main sync dispatcher ──────────────────────────────────────────────────────

sync_repo() {
  local name="$1"
  load_repo_conf "${name}"

  if [[ "${REPO_ENABLED}" != "true" ]]; then
    warn "[${name}] Disabled — skipping"
    return 0
  fi

  local log_file="${LOG_DIR}/${name}.log"
  local lock_file="/tmp/repomirror-${name}.lock"
  local stamp_file="${REPO_MIRROR_DIR}/.last-sync"

  # Skip if recently synced (< 1 hour) unless --force
  if ! ${FORCE} && [[ -f "${stamp_file}" ]]; then
    local age=$(( $(date +%s) - $(stat -c %Y "${stamp_file}") ))
    if [[ ${age} -lt 3600 ]]; then
      info "[${name}] Skipping — synced ${age}s ago (use --force to override)"
      return 0
    fi
  fi

  # Per-repo exclusive lock
  exec 9>"${lock_file}"
  if ! flock -n 9; then
    warn "[${name}] Already running — skipping"
    return 0
  fi

  log "[${name}] Starting sync [${REPO_TYPE}] → ${REPO_MIRROR_DIR}"
  mkdir -p "${REPO_MIRROR_DIR}"

  local result=0
  case "${REPO_TYPE}" in
    deb) sync_repo_deb "${name}" || result=$? ;;
    rpm)
      # shellcheck source=rpm.sh
      source "${LIB_DIR}/rpm.sh"
      sync_repo_rpm "${name}" || result=$?
      ;;
    *)
      err "[${name}] Unknown REPO_TYPE '${REPO_TYPE}'"
      result=1
      ;;
  esac

  if [[ ${result} -eq 0 ]]; then
    date -Iseconds > "${stamp_file}"
  fi
  return ${result}
}

# ── Deb backend ───────────────────────────────────────────────────────────────

sync_repo_deb() {
  local name="$1"
  local log_file="${LOG_DIR}/${name}.log"

  local -a cmd=(
    debmirror
    --host="${REPO_URL#*://}"
    --method="${REPO_METHOD}"
    --dist="${REPO_SUITE}"
    --section="${REPO_COMPONENTS// /,}"
    --arch="${REPO_ARCH// /,}"
    --no-check-gpg
    --ignore-release-gpg
    --progress
  )

  if [[ -n "${REPO_GPG_KEY:-}" && -f "${REPO_GPG_KEY}" ]]; then
    cmd+=(--keyring="${REPO_GPG_KEY}")
    cmd=("${cmd[@]/--no-check-gpg}")
    cmd=("${cmd[@]/--ignore-release-gpg}")
  fi

  [[ "${VERBOSE:-false}" == "true" ]] && cmd+=(--verbose)
  [[ -n "${REPO_EXTRA_DEBMIRROR_OPTS:-}" ]] && cmd+=($REPO_EXTRA_DEBMIRROR_OPTS)
  cmd+=("${REPO_MIRROR_DIR}")

  if ${DRY_RUN}; then
    log "[dry-run][deb] Would run: ${cmd[*]}"
    return 0
  fi

  if "${cmd[@]}" >> "${log_file}" 2>&1; then
    info "[${name}] ✓ Deb sync complete"
    [[ -n "${REPO_GPG_KEY:-}" ]] && install_gpg_key "${REPO_GPG_KEY}" "${name}" || true
    return 0
  else
    err "[${name}] ✗ Sync failed — see ${log_file}"
    return 1
  fi
}

# ── Index generation ──────────────────────────────────────────────────────────

build_index() {
  log "Building repository index…"
  mkdir -p "${INDEX_DIR}"

  mapfile -t repos < <(find_repos)

  local json_entries=()
  for r in "${repos[@]}"; do
    load_repo_conf "${r}" 2>/dev/null || continue
    [[ "${REPO_ENABLED}" != "true" ]] && continue

    local stamp=""
    local stamp_file="${REPO_MIRROR_DIR}/.last-sync"
    [[ -f "${stamp_file}" ]] && stamp=$(cat "${stamp_file}")

    local key_file="${GPG_KEY_DIR}/${r}.gpg"
    local key_url=""
    [[ -f "${key_file}" ]] && key_url="mirrors/_keys/${r}.gpg"

    local desc_esc="${REPO_DESC//\"/\\\"}"
    local tags_json="[]"
    if [[ -n "${REPO_TAGS:-}" ]]; then
      tags_json="[$(echo "${REPO_TAGS}" | tr ',' '\n' \
        | sed 's/^ *//;s/ *$//' \
        | awk '{print "\"" $0 "\""}' \
        | paste -sd,)]"
    fi

    json_entries+=("{
      \"name\": \"${r}\",
      \"repo_type\": \"${REPO_TYPE}\",
      \"description\": \"${desc_esc}\",
      \"suite\": \"${REPO_SUITE}\",
      \"components\": \"${REPO_COMPONENTS}\",
      \"arch\": \"${REPO_ARCH}\",
      \"mirror_path\": \"${r}\",
      \"gpg_key_url\": \"${key_url}\",
      \"last_sync\": \"${stamp}\",
      \"tags\": ${tags_json}
    }")
  done

  local json_file="${INDEX_DIR}/index.json"
  {
    echo '{'
    echo "  \"generated\": \"$(date -Iseconds)\","
    echo "  \"mirror_base_url\": \"${MIRROR_BASE_URL:-}\","
    echo '  "repositories": ['
    local i=0
    for entry in "${json_entries[@]}"; do
      ((i++)) || true
      if [[ ${i} -lt ${#json_entries[@]} ]]; then
        echo "${entry},"
      else
        echo "${entry}"
      fi
    done
    echo '  ]'
    echo '}'
  } > "${json_file}"

  build_html_index "${json_file}"
  info "Index written → ${INDEX_DIR}/index.json + index.html"
}

build_html_index() {
  local json_file="$1"
  local html_file="${INDEX_DIR}/index.html"

  cat > "${html_file}" << 'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Repository Mirror Index</title>
<style>
  :root {
    --bg:#0f1117;--surface:#1a1d27;--border:#2d3148;
    --text:#e2e8f0;--muted:#8892a4;--accent:#6366f1;
    --green:#22c55e;--yellow:#f59e0b;--red:#ef4444;--code-bg:#12141f;
  }
  *{box-sizing:border-box;margin:0;padding:0}
  body{background:var(--bg);color:var(--text);font-family:'Segoe UI',system-ui,sans-serif;padding:2rem 1rem}
  h1{font-size:1.75rem;font-weight:700;margin-bottom:.25rem}
  .subtitle{color:var(--muted);margin-bottom:2rem;font-size:.95rem}
  .search-bar{width:100%;max-width:500px;padding:.6rem 1rem;background:var(--surface);
    border:1px solid var(--border);border-radius:8px;color:var(--text);font-size:1rem;margin-bottom:1.5rem}
  .search-bar:focus{outline:none;border-color:var(--accent)}
  .tag-filter{display:flex;gap:.5rem;flex-wrap:wrap;margin-bottom:1.5rem}
  .tag-btn{padding:.25rem .75rem;border-radius:999px;border:1px solid var(--border);
    background:var(--surface);color:var(--muted);cursor:pointer;font-size:.8rem}
  .tag-btn.active{background:var(--accent);border-color:var(--accent);color:#fff}
  .grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(340px,1fr));gap:1rem}
  .card{background:var(--surface);border:1px solid var(--border);border-radius:12px;
    padding:1.25rem;transition:border-color .2s}
  .card:hover{border-color:var(--accent)}
  .card-header{display:flex;justify-content:space-between;align-items:flex-start;margin-bottom:.75rem}
  .card-name{font-size:1.1rem;font-weight:600}
  .badge{padding:.2rem .6rem;border-radius:999px;font-size:.72rem;font-weight:600}
  .badge-deb{background:color-mix(in srgb,var(--accent) 15%,transparent);
    color:var(--accent);border:1px solid color-mix(in srgb,var(--accent) 30%,transparent)}
  .badge-rpm{background:color-mix(in srgb,var(--yellow) 15%,transparent);
    color:var(--yellow);border:1px solid color-mix(in srgb,var(--yellow) 30%,transparent)}
  .card-desc{color:var(--muted);font-size:.88rem;margin-bottom:1rem;min-height:2.5rem}
  .meta{display:grid;grid-template-columns:1fr 1fr;gap:.35rem 1rem;font-size:.82rem;margin-bottom:1rem}
  .meta-label{color:var(--muted)}
  .meta-value{color:var(--text);font-family:'Cascadia Code','Fira Code',monospace}
  .tags{display:flex;gap:.35rem;flex-wrap:wrap;margin-bottom:1rem}
  .tag{padding:.15rem .5rem;border-radius:999px;font-size:.72rem;
    background:color-mix(in srgb,var(--green) 12%,transparent);
    color:var(--green);border:1px solid color-mix(in srgb,var(--green) 25%,transparent)}
  .actions{display:flex;gap:.5rem;flex-wrap:wrap}
  .btn{padding:.45rem .9rem;border-radius:7px;border:none;cursor:pointer;
    font-size:.82rem;font-weight:500;transition:opacity .15s}
  .btn:hover{opacity:.85}
  .btn-primary{background:var(--accent);color:#fff}
  .btn-secondary{background:var(--surface);color:var(--text);border:1px solid var(--border)}
  .last-sync{font-size:.75rem;color:var(--muted);margin-top:.75rem}
  .modal-overlay{display:none;position:fixed;inset:0;background:rgba(0,0,0,.7);
    z-index:100;align-items:center;justify-content:center}
  .modal-overlay.open{display:flex}
  .modal{background:var(--surface);border:1px solid var(--border);border-radius:14px;
    padding:1.75rem;max-width:620px;width:90%;max-height:80vh;overflow-y:auto}
  .modal h2{margin-bottom:1rem}
  .modal h3{margin:1rem 0 .5rem;color:var(--muted);font-size:.85rem;
    text-transform:uppercase;letter-spacing:.05em}
  pre{background:var(--code-bg);border:1px solid var(--border);border-radius:8px;
    padding:.85rem 1rem;font-size:.82rem;overflow-x:auto;position:relative}
  .copy-btn{position:absolute;top:.5rem;right:.5rem;padding:.2rem .6rem;
    background:var(--border);border:none;border-radius:5px;color:var(--text);
    cursor:pointer;font-size:.72rem}
  .copy-btn:hover{background:var(--accent)}
  .close-btn{float:right;background:none;border:none;color:var(--muted);
    font-size:1.5rem;cursor:pointer;line-height:1}
  .close-btn:hover{color:var(--text)}
  .no-results{text-align:center;color:var(--muted);padding:3rem;grid-column:1/-1}
  code{font-family:'Cascadia Code','Fira Code',monospace;font-size:.85em}
</style>
</head>
<body>
<h1>🗄 Repository Mirror Index</h1>
<p class="subtitle" id="subtitle">Loading…</p>
<input class="search-bar" type="search" id="search" placeholder="Search repositories…" autocomplete="off">
<div class="tag-filter" id="tagFilter"></div>
<div class="grid" id="repoGrid"></div>
<div class="modal-overlay" id="modal">
  <div class="modal">
    <button class="close-btn" onclick="closeModal()">×</button>
    <div id="modalBody"></div>
  </div>
</div>
<script>
let allRepos=[], activeTag=null, mirrorBase='';

async function loadIndex(){
  const data=await fetch('index.json').then(r=>r.json());
  allRepos=data.repositories;
  mirrorBase=data.mirror_base_url||window.location.origin;
  document.getElementById('subtitle').textContent=
    `${allRepos.length} repositories — generated ${new Date(data.generated).toLocaleString()}`;
  buildTagFilter(); renderGrid(allRepos);
}

function buildTagFilter(){
  const tags=[...new Set(allRepos.flatMap(r=>r.tags||[]))].sort();
  const div=document.getElementById('tagFilter');
  div.innerHTML='';
  if(!tags.length)return;
  const all=btn('All',true); all.onclick=()=>{activeTag=null;setActive(all);renderGrid(filtered());};
  div.appendChild(all);
  tags.forEach(t=>{const b=btn(t);b.onclick=()=>{activeTag=t;setActive(b);renderGrid(filtered());};div.appendChild(b);});
}
function btn(t,active=false){const b=document.createElement('button');b.className='tag-btn'+(active?' active':'');b.textContent=t;return b;}
function setActive(el){document.querySelectorAll('.tag-btn').forEach(b=>b.classList.remove('active'));el.classList.add('active');}
function filtered(){
  const q=document.getElementById('search').value.toLowerCase();
  return allRepos.filter(r=>{
    const mt=!activeTag||(r.tags||[]).includes(activeTag);
    const ms=!q||[r.name,r.description,r.suite].some(f=>f?.toLowerCase().includes(q));
    return mt&&ms;
  });
}
document.getElementById('search').addEventListener('input',()=>renderGrid(filtered()));

function mirrorUrl(r){return`${mirrorBase}/mirrors/${r.mirror_path}`;}
function debLine(r){return`deb [arch=${r.arch} signed-by=/etc/apt/trusted.gpg.d/${r.name}.gpg] ${mirrorUrl(r)} ${r.suite} ${r.components}`;}
function rpmContent(r){
  const g=r.gpg_key_url?`gpgcheck=1\ngpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-${r.name}`:`gpgcheck=0`;
  return`[${r.name}]\nname=${r.description||r.name}\nbaseurl=${mirrorUrl(r)}\nenabled=1\n${g}\nmetadata_expire=21600`;
}

function renderGrid(repos){
  const grid=document.getElementById('repoGrid');
  if(!repos.length){grid.innerHTML='<div class="no-results">No repositories match your search.</div>';return;}
  grid.innerHTML=repos.map(r=>`
    <div class="card">
      <div class="card-header">
        <span class="card-name">${r.name}</span>
        <span class="badge badge-${r.repo_type||'deb'}">${(r.repo_type||'deb').toUpperCase()}</span>
      </div>
      <div class="card-desc">${r.description||'No description'}</div>
      <div class="meta">
        <span class="meta-label">${r.repo_type==='rpm'?'Repo':'Suite'}</span>
        <span class="meta-value">${r.suite}</span>
        <span class="meta-label">Components</span>
        <span class="meta-value">${r.components}</span>
        <span class="meta-label">Arch</span>
        <span class="meta-value">${r.arch}</span>
      </div>
      ${r.tags?.length?'<div class="tags">'+r.tags.map(t=>`<span class="tag">${t}</span>`).join('')+'</div>':''}
      <div class="actions">
        <button class="btn btn-primary" onclick='showInstructions(${JSON.stringify(r.name)})'>Add Repository</button>
        <button class="btn btn-secondary" onclick='copyConfig(${JSON.stringify(r.name)})'>Copy config</button>
      </div>
      ${r.last_sync?`<div class="last-sync">Last sync: ${new Date(r.last_sync).toLocaleString()}</div>`:''}
    </div>`).join('');
}

function getRepo(name){return allRepos.find(r=>r.name===name);}
function copyConfig(name){
  const r=getRepo(name);
  navigator.clipboard.writeText(r.repo_type==='rpm'?rpmContent(r):debLine(r));
}

function showInstructions(name){
  const r=getRepo(name);
  const isRpm=r.repo_type==='rpm';
  const keyUrl=r.gpg_key_url?`${mirrorBase}/${r.gpg_key_url}`:'';
  let body=`<h2>${r.name} <span style="font-size:.8rem;color:var(--muted)">(${(r.repo_type||'deb').toUpperCase()})</span></h2>
    <p style="color:var(--muted);margin-bottom:1rem">${r.description||''}</p>`;

  if(isRpm){
    body+=keyUrl?`<h3>Step 1 — Import GPG Key</h3>
<pre><code>sudo curl -fsSL ${keyUrl} \\
  -o /etc/pki/rpm-gpg/RPM-GPG-KEY-${r.name}
sudo rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-${r.name}</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>`
      :`<p style="color:var(--yellow);margin:.5rem 0">⚠ No GPG key registered for this repo.</p>`;
    body+=`<h3>Step 2 — Create .repo file</h3>
<pre><code>sudo tee /etc/yum.repos.d/${r.name}.repo << 'EOF'
${rpmContent(r)}
EOF</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>
    <h3>Step 3 — Update metadata cache</h3>
<pre><code>sudo dnf makecache</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>`;
  } else {
    body+=keyUrl?`<h3>Step 1 — Install GPG Key</h3>
<pre><code>sudo curl -fsSL ${keyUrl} \\
  -o /etc/apt/trusted.gpg.d/${r.name}.gpg</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>`
      :`<p style="color:var(--yellow);margin:.5rem 0">⚠ No GPG key registered for this repo.</p>`;
    body+=`<h3>Step 2 — Add sources.list entry</h3>
<pre><code>echo '${debLine(r)}' | \\
  sudo tee /etc/apt/sources.list.d/${r.name}.list</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>
    <h3>Step 3 — Update</h3>
<pre><code>sudo apt update</code><button class="copy-btn" onclick="copyCode(this)">Copy</button></pre>`;
  }
  body+=`<p style="color:var(--muted);font-size:.85rem;margin-top:1rem">
    Automate with: <code>repo-add ${r.name}</code></p>`;

  document.getElementById('modalBody').innerHTML=body;
  document.getElementById('modal').classList.add('open');
}

function copyCode(btn){
  const code=btn.closest('pre').querySelector('code').textContent;
  navigator.clipboard.writeText(code.trim());
  btn.textContent='Copied!';setTimeout(()=>btn.textContent='Copy',2000);
}
function closeModal(){document.getElementById('modal').classList.remove('open');}
document.getElementById('modal').addEventListener('click',e=>{if(e.target===document.getElementById('modal'))closeModal();});

loadIndex().catch(e=>{document.getElementById('subtitle').textContent='Failed to load index.json — '+e.message;});
</script>
</body>
</html>
HTMLEOF

  info "HTML index written: ${html_file}"
}

# ── Import from sources.list ──────────────────────────────────────────────────

import_sources_list() {
  local sources_file="$1"
  local gpg_key="${2:-}"

  [[ -f "${sources_file}" ]] || die "sources.list not found: ${sources_file}"
  log "Importing deb repos from ${sources_file}"

  local imported=0
  while IFS= read -r line; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// }"              ]] && continue
    [[ "${line}" =~ ^deb[[:space:]] ]] || continue

    local rest="${line#deb }"
    if [[ "${rest}" == \[* ]]; then
      rest="${rest#*\] }"
    fi

    local url suite components_str
    read -r url suite components_str <<< "${rest}"
    local name
    name=$(url_to_name "${url}" "${suite}")

    local conf="${CONF_DIR}/${name}.conf"
    if [[ -f "${conf}" ]] && ! ${FORCE}; then
      warn "Config exists for '${name}' — skipping (use --force to overwrite)"
      continue
    fi

    mkdir -p "${CONF_DIR}"
    local key_line=""
    if [[ -n "${gpg_key}" ]]; then
      install_gpg_key "${gpg_key}" "${name}"
      key_line="REPO_GPG_KEY=\"${GPG_KEY_DIR}/${name}.gpg\""
    fi

    cat > "${conf}" << CONFEOF
# Auto-imported from ${sources_file} on $(date -Iseconds)
REPO_TYPE="deb"
REPO_NAME="${name}"
REPO_DESC="Imported from $(basename "${sources_file}")"
REPO_URL="${url}"
REPO_SUITE="${suite}"
REPO_COMPONENTS="${components_str}"
REPO_ARCH="amd64"
REPO_METHOD="http"
REPO_ENABLED="true"
REPO_TAGS=""
${key_line}
# REPO_EXTRA_DEBMIRROR_OPTS=""
CONFEOF

    info "Created: ${conf}"
    ((imported++)) || true
  done < "${sources_file}"

  log "Imported ${imported} deb repo(s). Run 'mirror-sync' to start mirroring."
}

url_to_name() {
  local url="$1" suite="$2"
  local host
  host=$(echo "${url}" | sed -E 's|https?://([^/]+).*|\1|' \
    | tr '.' '-' | sed 's/-com$//;s/-org$//;s/-io$//')
  local suite_short="${suite%%/*}"
  echo "${host}-${suite_short}" | tr -cd '[:alnum:]-' | tr '[:upper:]' '[:lower:]'
}
