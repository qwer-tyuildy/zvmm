#!/bin/bash
# Create Alpine cloud VM overlays and NoCloud seed ISOs for zvmm tests/demo.
# Usage: ROOT_PASSWORD=... make_alpine_vms.sh [run_dir] [count] [dhcp|tap]
#   tap = static IPs 10.99.0.11..19 (vm0..vm8), 10.99.0.20 (admin), gw 10.99.0.1
# If <run_dir>/ssh/id_ed25519.pub exists, it is injected as root's
# authorized_keys via cloud-init (useful for SSH tests over user/tap networks).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm}"
COUNT="${2:-9}"
NET_MODE="${3:-dhcp}"
ROOT_PASSWORD="${ROOT_PASSWORD:-}"
if [ -z "$ROOT_PASSWORD" ]; then echo "ROOT_PASSWORD environment variable is required" >&2; exit 2; fi
BASE="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"
[ -f "$BASE" ] || "$ROOT/scripts/prepare_alpine_base.sh"
command -v cloud-localds >/dev/null || { echo "missing cloud-localds (apt install cloud-image-utils)" >&2; exit 1; }
mkdir -p "$RUN_DIR/disks" "$RUN_DIR/seeds" "$RUN_DIR/config-share"

SSHKEY=""
if [ -f "$RUN_DIR/ssh/id_ed25519.pub" ]; then
    SSHKEY="$(cat "$RUN_DIR/ssh/id_ed25519.pub")"
fi

for i in $(seq 0 $((COUNT-1))); do
    rm -f "$RUN_DIR/disks/alpine-vm$i.qcow2" "$RUN_DIR/seeds/seed-vm$i.iso"
    qemu-img create -f qcow2 -F qcow2 -b "$BASE" "$RUN_DIR/disks/alpine-vm$i.qcow2" >/dev/null
    TMP="$(mktemp -d)"
    cat > "$TMP/user-data" <<EOF
#cloud-config
hostname: alpine-vm$i
chpasswd:
  expire: false
  list: |
    root:${ROOT_PASSWORD}
ssh_pwauth: true
disable_root: false
EOF
    if [ -n "$SSHKEY" ]; then
        cat >> "$TMP/user-data" <<EOF
users:
  - name: root
    lock_passwd: false
    shell: /bin/ash
    ssh_authorized_keys:
      - $SSHKEY
EOF
    fi
    cat >> "$TMP/user-data" <<'EOF_SHARE'
write_files:
  - path: /usr/local/sbin/zvmm-mount-shares.sh
    permissions: '0755'
    content: |
      #!/bin/sh
      modprobe virtiofs 2>/dev/null || true
      mkdir -p /mnt/share /mnt/config
      grep -q '^share /mnt/share virtiofs' /etc/fstab 2>/dev/null || echo 'share /mnt/share virtiofs defaults,nofail 0 0' >> /etc/fstab
      grep -q '^config /mnt/config virtiofs' /etc/fstab 2>/dev/null || echo 'config /mnt/config virtiofs defaults,nofail 0 0' >> /etc/fstab
      i=1; while [ $i -le 10 ]; do mount -t virtiofs share /mnt/share 2>/dev/null && break; sleep 1; i=$((i+1)); done
      mount -t virtiofs config /mnt/config 2>/dev/null || true
      echo hello from $(hostname) > /mnt/share/hello-$(hostname).txt 2>/dev/null || true
runcmd:
  - [ sh, -c, "/usr/local/sbin/zvmm-mount-shares.sh" ]
EOF_SHARE
    cat > "$TMP/meta-data" <<EOF
instance-id: zvmm-alpine-vm$i-0001
local-hostname: alpine-vm$i
EOF
    if [ "$NET_MODE" = "tap" ]; then
        IP="10.99.0.$((11 + i))"
        cat > "$TMP/network-config" <<EOF
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    addresses:
      - $IP/24
    routes:
      - to: default
        via: 10.99.0.1
    nameservers:
      addresses: [10.99.0.1]
EOF
    else
        cat > "$TMP/network-config" <<'EOF'
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    dhcp4: true
EOF
    fi
    cloud-localds -N "$TMP/network-config" "$RUN_DIR/seeds/seed-vm$i.iso" "$TMP/user-data" "$TMP/meta-data"
    rm -rf "$TMP"
done

# admin VM
rm -f "$RUN_DIR/disks/alpine-admin.qcow2" "$RUN_DIR/seeds/seed-admin.iso"
qemu-img create -f qcow2 -F qcow2 -b "$BASE" "$RUN_DIR/disks/alpine-admin.qcow2" >/dev/null
TMP="$(mktemp -d)"
cat > "$TMP/user-data" <<EOF
#cloud-config
hostname: alpine-admin
chpasswd:
  expire: false
  list: |
    root:${ROOT_PASSWORD}
ssh_pwauth: true
disable_root: false
EOF
if [ -n "$SSHKEY" ]; then
    cat >> "$TMP/user-data" <<EOF
users:
  - name: root
    lock_passwd: false
    shell: /bin/ash
    ssh_authorized_keys:
      - $SSHKEY
EOF
fi
cat >> "$TMP/user-data" <<'EOF'
write_files:
  - path: /usr/local/bin/zvmm-admin-test.sh
    permissions: '0755'
    content: |
      #!/bin/sh
      LOG=/mnt/config
      sleep 1
      modprobe virtiofs 2>/dev/null || true
      modprobe virtio_console 2>/dev/null || true
      mkdir -p /mnt/config
      ok=0
      i=1
      while [ $i -le 6 ]; do
        if mount -t virtiofs config /mnt/config; then ok=1; break; fi
        sleep 1
        i=$((i+1))
      done
      echo "mount_ok=$ok" > $LOG/admin-mount.txt
      mkdir -p /mnt/share
      j=1
      while [ $j -le 6 ]; do
        if mount -t virtiofs share /mnt/share; then break; fi
        sleep 1
        j=$((j+1))
      done
      echo hello from $(hostname) > /mnt/share/hello-$(hostname).txt
      uname -a > $LOG/admin-uname.txt
      ls -l /dev/vport* /dev/virtio-ports/* > $LOG/admin-dev.txt 2>&1 || true
      P=""
      for p in /dev/virtio-ports/zvmmctl /dev/vport0p1 /dev/vport1p1; do
        [ -e "$p" ] && P="$p" && break
      done
      echo "port=$P" > $LOG/admin-port.txt
      ZC=/tmp/zvmmctl
      if [ -x "$LOG/zvmmctl" ]; then
        cp "$LOG/zvmmctl" "$ZC"
        chmod +x "$ZC"
      fi
      if [ -n "$P" ] && [ -x "$ZC" ]; then
        reply=$("$ZC" --port "$P" ping 2>&1)
        echo "ping_reply=$reply" > $LOG/admin-ping.txt
        "$ZC" --port "$P" list > $LOG/admin-list.txt 2>&1
        echo done > $LOG/admin-ctl-ok.txt
        echo "zvmmctl_version_test ok" > $LOG/admin-zvmmctl-ok.txt
      else
        echo "missing zvmmctl or port (P=$P ZC=$ZC)" > $LOG/admin-error.txt
      fi
      echo ADMIN_TEST_DONE > /dev/ttyS0
runcmd:
  - [ sh, /usr/local/bin/zvmm-admin-test.sh ]
EOF
cat > "$TMP/meta-data" <<'EOF'
instance-id: zvmm-alpine-admin-0001
local-hostname: alpine-admin
EOF
if [ "$NET_MODE" = "tap" ]; then
    cat > "$TMP/network-config" <<'EOF'
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    addresses:
      - 10.99.0.20/24
    routes:
      - to: default
        via: 10.99.0.1
    nameservers:
      addresses: [10.99.0.1]
EOF
else
    cat > "$TMP/network-config" <<'EOF'
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    dhcp4: true
EOF
fi
cloud-localds -N "$TMP/network-config" "$RUN_DIR/seeds/seed-admin.iso" "$TMP/user-data" "$TMP/meta-data"
rm -rf "$TMP"
echo "created $COUNT Alpine VM overlays/seeds + admin in $RUN_DIR"
