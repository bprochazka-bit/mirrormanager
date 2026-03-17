# repomirror

Self-contained Debian/Ubuntu + RPM repository mirror toolkit.
Everything lives under `/opt/repomirror`.

---

## Directory layout

```
/opt/repomirror/
├── bin/
│   ├── mirror-sync          Server: sync repos, manage keys, build index
│   ├── repo-add             Client: browse and add repos interactively
│   └── rhel-cert-install    Server: manage RHEL subscription certs
├── lib/
│   ├── common.sh            Shared functions (sourced by mirror-sync)
│   └── rpm.sh               RPM backend (sourced on demand)
├── conf.d/                  One .conf file per mirrored repo
│   └── *.conf.example       Example configs — copy and remove .example
├── mirrors/                 All mirrored content lives here
│   ├── _index/              index.json + index.html (serve this directory)
│   ├── _keys/               GPG keys served to clients: <repo>.gpg
│   └── <repo-name>/         Mirrored repo content (dists/, pool/, Packages…)
├── keys/                    Upstream GPG key sources + RHEL certs (not served)
│   └── rhel-certs/          entitlement.pem, entitlement-key.pem, redhat-uep.pem
├── logs/                    Per-repo sync logs: <repo>.log
├── docs/
│   ├── README.md            This file
│   └── rpm-deps.md          How to install reposync on Debian/Ubuntu
├── systemd/                 Unit files installed to /etc/systemd/system/
│   ├── mirror-sync.service
│   └── mirror-sync.timer
├── mirror-sync.conf         Global config — set MIRROR_BASE_URL here
└── install.sh               OS integration (user, perms, symlinks, systemd)
```

---

## Quick start — Mirror server

### 1. Extract and install

```bash
sudo tar xzf repomirror.tar.gz -C /
sudo /opt/repomirror/install.sh server
```

### 2. Set your mirror URL

```bash
sudo nano /opt/repomirror/mirror-sync.conf
# Uncomment and set: MIRROR_BASE_URL="http://mirror.internal"
```

### 3. Configure repos

**Import from an existing sources.list (deb):**
```bash
mirror-sync --import-sources /etc/apt/sources.list --gpg-key /path/to/key.gpg
```

**Import from a .repo file (RPM):**
```bash
mirror-sync --import-repo /etc/yum.repos.d/myrepo.repo --gpg-key /path/to/key.asc
```

**Write a config manually:**
```bash
cp /opt/repomirror/conf.d/nginx.conf.example /opt/repomirror/conf.d/nginx.conf
$EDITOR /opt/repomirror/conf.d/nginx.conf
```

### 4. RHEL repos (if needed)

On a registered RHEL system, export the subscription certs:
```bash
rhel-cert-install --export /tmp/rhel-certs.tar.gz
scp /tmp/rhel-certs.tar.gz mirror-server:/tmp/
```

On the mirror server, import them:
```bash
sudo rhel-cert-install --import /tmp/rhel-certs.tar.gz
rhel-cert-install --status
rhel-cert-install --validate
```

Then activate a RHEL config:
```bash
cp /opt/repomirror/conf.d/rhel-baseos.conf.example /opt/repomirror/conf.d/rhel-baseos.conf
```

### 5. Run your first sync

```bash
sudo -u mirror mirror-sync
# Or dry-run first:
mirror-sync --dry-run
```

### 6. Serve the mirrors

Point nginx or Apache at `/opt/repomirror/mirrors/`:

```nginx
server {
    listen 80;
    server_name mirror.internal;
    root /opt/repomirror/mirrors;
    autoindex on;
    location = / { return 301 /_index/; }
}
```

The browsable HTML index will be at `http://mirror.internal/_index/`.

---

## Quick start — Client machines

### Install

```bash
# Debian/Ubuntu client:
sudo apt install curl jq whiptail
sudo ln -sf /opt/repomirror/bin/repo-add /usr/local/bin/repo-add
# Then set mirror URL when prompted, or:
echo "http://mirror.internal" | sudo tee /etc/repomirror/mirror-url

# Or run the installer directly:
sudo /opt/repomirror/install.sh client
```

### Add repositories

**Interactive TUI:**
```bash
sudo repo-add
```

**Non-interactive / scriptable:**
```bash
sudo repo-add nginx docker          # add specific repos
sudo repo-add --list                # list all available
sudo repo-add --remove nginx        # remove a repo
sudo repo-add --dry-run nginx       # preview
```

---

## Repo config reference

```bash
# /opt/repomirror/conf.d/myrepo.conf

# Common fields (deb and rpm):
REPO_TYPE="deb"            # "deb" or "rpm"
REPO_NAME="myrepo"         # canonical name — must match filename stem
REPO_DESC="My repo"        # shown in index and TUI
REPO_ARCH="amd64 arm64"    # space-separated; amd64/arm64 auto-translated for rpm
REPO_GPG_KEY="/opt/repomirror/keys/myrepo.asc"  # .asc or .gpg, auto-dearmoured
REPO_ENABLED="true"        # set to "false" to skip without deleting config
REPO_TAGS="web,security"   # comma-separated; used for filtering in HTML index

# Deb-specific:
REPO_URL="http://repo.example.com/ubuntu"
REPO_SUITE="jammy"
REPO_COMPONENTS="main contrib"
REPO_METHOD="http"              # http | https | ftp | rsync
REPO_EXTRA_DEBMIRROR_OPTS=""

# RPM-specific (use one of URL/BASEURL/MIRRORLIST/METALINK):
REPO_URL="https://repo.example.com/centos/9/x86_64/"
REPO_MIRRORLIST="https://mirrorlist.example.com/?repo=9&arch=x86_64"
REPO_METALINK="https://mirrors.fedoraproject.org/metalink?repo=fedora-41&arch=x86_64"
REPO_REPOID="my-repo-id"        # dnf repo ID (defaults to REPO_NAME)
REPO_GPG_CHECK="true"
REPO_NEWEST_ONLY="false"        # true = only latest package versions
REPO_DELETE_OLD="false"         # true = remove packages no longer upstream
REPO_EXTRA_REPOSYNC_OPTS=""
# RHEL subscription certs (if required):
REPO_RHEL_CERT="/opt/repomirror/keys/rhel-certs/entitlement.pem"
REPO_RHEL_KEY="/opt/repomirror/keys/rhel-certs/entitlement-key.pem"
```

---

## Systemd

```bash
systemctl status mirror-sync.timer     # Check timer
systemctl list-timers mirror-sync      # Next scheduled run
journalctl -u mirror-sync -f           # Live logs
mirror-sync --force nginx              # Force sync a repo now
```

The timer runs every 6 hours with a random delay up to 15 minutes.

---

## GPG key naming convention

All keys served to clients are stored as:
```
/opt/repomirror/mirrors/_keys/<repo-name>.gpg
```

- ASCII-armoured `.asc` files are automatically de-armoured to binary `.gpg`
- On deb clients: installed to `/etc/apt/trusted.gpg.d/<repo-name>.gpg`
- On rpm clients: installed to `/etc/pki/rpm-gpg/RPM-GPG-KEY-<repo-name>`
- The `signed-by=` / `gpgkey=` fields in generated config always reference these paths

---

## Troubleshooting

| Problem | Fix |
|---------|-----|
| `debmirror: command not found` | `sudo apt install debmirror` |
| `reposync: command not found` | See `docs/rpm-deps.md` |
| GPG verify errors | Check `REPO_GPG_KEY` path; run `mirror-sync --verbose <repo>` |
| RHEL CDN 401 errors | Run `rhel-cert-install --status` and `--validate` |
| Client can't fetch index | `repo-add --no-cache --url http://your-server` |
| Sync running too long | Reduce `REPO_ARCH`, enable `REPO_NEWEST_ONLY="true"` |
| Force re-sync | `mirror-sync --force <repo>` |
