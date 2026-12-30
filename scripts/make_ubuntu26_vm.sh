#!/bin/bash
# Prepare an Ubuntu 26.04 minimal cloud VM image and NoCloud seed ISO using the
# USTC domestic mirror. Output defaults:
#   ./ubuntu26.qcow2   (10G virtual disk, cloud image + cloud-init seed)
#   ./seed-vm2.iso     (NoCloud seed for vm2, root password from ROOT_PASSWORD env)
# Usage: make_ubuntu26_vm.sh [out.qcow2] [out-seed.iso]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/ubuntu26.qcow2}"
SEED="${2:-$ROOT/seed-vm2.iso}"
CACHE="${CACHE_DIR:-$ROOT/cache}"
BASE="https://mirrors.ustc.edu.cn/ubuntu-cloud-images/minimal/releases/resolute/release"
IMG_NAME="ubuntu-26.04-minimal-cloudimg-amd64.img"
IMG="$CACHE/$IMG_NAME"
SUMS="$CACHE/ubuntu26-SHA256SUMS"
ROOT_PASSWORD="${ROOT_PASSWORD:-}"
if [ -z "$ROOT_PASSWORD" ]; then echo "ROOT_PASSWORD environment variable is required" >&2; exit 2; fi

command -v qemu-img >/dev/null || { echo "missing qemu-img" >&2; exit 1; }
command -v cloud-localds >/dev/null || { echo "missing cloud-localds" >&2; exit 1; }
mkdir -p "$CACHE"

if [ ! -s "$SUMS" ]; then
    curl -fsSL --retry 3 "$BASE/SHA256SUMS" -o "$SUMS"
fi
EXPECT="$(awk -v n="$IMG_NAME" '$2==n || $2=="*"n {print $1; exit}' "$SUMS")"
[ -n "$EXPECT" ] || { echo "cannot find $IMG_NAME in $SUMS" >&2; exit 1; }
if [ ! -s "$IMG" ] || [ "$(sha256sum "$IMG" | awk '{print $1}')" != "$EXPECT" ]; then
    echo "downloading $BASE/$IMG_NAME (USTC mirror)"
    curl -fL --retry 3 -o "$IMG" "$BASE/$IMG_NAME"
    GOT="$(sha256sum "$IMG" | awk '{print $1}')"
    [ "$GOT" = "$EXPECT" ] || { echo "sha256 mismatch: got $GOT expected $EXPECT" >&2; exit 1; }
fi
echo "base sha256 ok: $EXPECT"

if [ "${FORCE:-0}" = 1 ] || [ ! -f "$OUT" ]; then
    echo "creating $OUT (10G virtual disk)"
    rm -f "$OUT"
    cp --sparse=always "$IMG" "$OUT"
    qemu-img resize "$OUT" 10G >/dev/null
    qemu-img info "$OUT" | grep -E 'virtual size|disk size'
else
    echo "using existing $OUT"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/user-data" <<EOF
#cloud-config
hostname: ubuntu-vm2
manage_etc_hosts: true
chpasswd:
  expire: false
  users:
    - name: root
      password: "${ROOT_PASSWORD}"
      type: text
ssh_pwauth: true
disable_root: false
write_files:
  - path: /etc/ssh/sshd_config.d/99-zvmm-root.conf
    permissions: '0644'
    content: |
      PermitRootLogin yes
      PasswordAuthentication yes
  - path: /usr/local/sbin/zvmm-ubuntu-mirror.sh
    permissions: '0755'
    content: |
      #!/bin/sh
      cat > /etc/apt/sources.list.d/ubuntu.sources <<'SRC'
      Types: deb
      URIs: https://mirrors.ustc.edu.cn/ubuntu/
      Suites: resolute resolute-updates resolute-backports resolute-security
      Components: main restricted universe multiverse
      Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
      SRC
  - path: /usr/local/sbin/zvmm-mount-shares.sh
    permissions: '0755'
    content: |
      #!/bin/sh
      modprobe virtiofs 2>/dev/null || true
      mkdir -p /mnt/share /mnt/config
      grep -q '^share /mnt/share virtiofs' /etc/fstab 2>/dev/null || echo 'share /mnt/share virtiofs defaults,nofail 0 0' >> /etc/fstab
      grep -q '^config /mnt/config virtiofs' /etc/fstab 2>/dev/null || echo 'config /mnt/config virtiofs defaults,nofail 0 0' >> /etc/fstab
      i=1; while [ \$i -le 10 ]; do mount -t virtiofs share /mnt/share 2>/dev/null && break; sleep 1; i=\$((i+1)); done
      mount -t virtiofs config /mnt/config 2>/dev/null || true
runcmd:
  - [ sh, -c, "/usr/local/sbin/zvmm-mount-shares.sh" ]
  - [ /usr/local/sbin/zvmm-ubuntu-mirror.sh ]
  - [ sh, -c, "systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null || true" ]
  - [ sh, -c, "DEBIAN_FRONTEND=noninteractive apt-get update -qq >/tmp/apt-update.log 2>&1 || true" ]
  - [ sh, -c, "echo UBUNTU_VM2_CLOUD_INIT_DONE > /dev/ttyS0" ]
EOF
cat > "$TMP/meta-data" <<'EOF'
instance-id: zvmm-ubuntu-vm2-0001
local-hostname: ubuntu-vm2
EOF
cat > "$TMP/network-config" <<'EOF'
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    dhcp4: true
EOF
rm -f "$SEED"
cloud-localds -N "$TMP/network-config" "$SEED" "$TMP/user-data" "$TMP/meta-data"
ls -lh "$OUT" "$SEED"
echo "ready: $OUT + $SEED (root password: $ROOT_PASSWORD)"
