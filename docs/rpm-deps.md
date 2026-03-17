# RPM Mirroring Dependencies on Debian/Ubuntu

The mirror server runs Debian/Ubuntu but needs to sync RPM repositories.
This requires `reposync` (from dnf-utils) and `createrepo_c`.

---

## Option A — python3-dnf via apt (Ubuntu 22.04+, recommended)

```bash
sudo apt install createrepo-c python3-dnf
```

If `reposync` is not on PATH after this, create a wrapper:

```bash
sudo tee /usr/local/bin/reposync << 'EOF'
#!/bin/bash
exec python3 -m dnf reposync "$@"
EOF
sudo chmod +x /usr/local/bin/reposync
```

Verify:
```bash
reposync --version
createrepo_c --version
```

---

## Option B — Podman/Docker container (most reliable)

Run reposync inside an AlmaLinux container where dnf is native:

```bash
sudo apt install podman createrepo-c

sudo tee /usr/local/bin/reposync << 'WRAPPER'
#!/bin/bash
exec podman run --rm \
  -v /opt/repomirror:/opt/repomirror \
  docker.io/almalinux:9 \
  dnf reposync "$@"
WRAPPER
sudo chmod +x /usr/local/bin/reposync
```

---

## Option C — pip3

```bash
sudo apt install python3-pip createrepo-c
sudo pip3 install dnf-utils
```

May fail on newer Ubuntu/Debian due to PEP 668. Use Option A or B if so.

---

## Verifying

```bash
command -v reposync     && reposync --version
command -v createrepo_c && createrepo_c --version
mirror-sync --dry-run almalinux9-baseos
```
