#!/bin/bash
# Build the Alpine data disk image for the UKI appliance:
#  - ext4 image with base qcow2, one preinstalled VM (vm1, root password from ROOT_PASSWORD env),
#    cloud-init seed, config-share (zvmmctl), empty share dir, config/zvmm.toml
#  - other slots (2..9) are intentionally left empty for the user to install.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMG="${1:-/tmp/zvmm-uki/appdata.img}"
STAGE="$(mktemp -d)"
SEEDGEN="$(mktemp -d)"
trap 'rm -rf "$STAGE" "$SEEDGEN"' EXIT

if [ "${NO_VMS:-0}" = "1" ]; then
    # Clean appliance data image: no VM disks, seeds or [[vm]] entries.
    command -v mke2fs >/dev/null || { echo "missing mke2fs" >&2; exit 1; }
    mkdir -p "$STAGE"/{disks,seeds,config-share,share,config/etc,plugins,logs/plugins}
    cp "$ROOT/zig-out/bin/zvmmctl" "$STAGE/config-share/zvmmctl"
    "$ROOT/scripts/build_plugins.sh" "$STAGE/plugins" >/dev/null
    chmod +x "$STAGE/config-share/zvmmctl"
    cat > "$STAGE/config/zvmm.toml" <<'TOML'
[system]
bridge = "br0"
run_dir = "/run/zvmm"
memory_budget = "16G"
accel = "auto"
qemu = "/usr/bin/qemu-system-x86_64"
dbus_daemon = "/usr/bin/dbus-daemon"
virtiofsd = "/usr/libexec/virtiofsd"
share_dir = "/mnt/appdata/share"
share_tag = "share"
TOML
    cat > "$STAGE/config/README.txt" <<'TXT'
ZVMM_DATA/config layout:
  zvmm.toml   - VMM VM config (read by /sbin/init)
  etc/        - files overlaid onto rootfs /etc at boot (tmpfs overlay)
  plugins/    - dynamic plugins
No VMs are preinstalled. Add [[vm]] sections to zvmm.toml and place qcow2
disks / seed ISOs under disks/ and seeds/ as needed.
TXT
    rm -f "$IMG"
    truncate -s 512M "$IMG"
    mke2fs -q -t ext4 -L ZVMM_DATA -d "$STAGE" -F "$IMG"
    echo "created empty appdata disk $IMG ($(du -h "$IMG" | awk '{print $1}'))"
    exit 0
fi

BASE="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"
[ -f "$BASE" ] || "$ROOT/scripts/prepare_alpine_base.sh"
command -v qemu-img >/dev/null && command -v mke2fs >/dev/null || { echo "missing qemu-img/mke2fs" >&2; exit 1; }
mkdir -p "$STAGE"/{disks,seeds,config-share,share,config/etc,plugins,logs/plugins}
cp "$BASE" "$STAGE/disks/alpine-base.qcow2"
"$ROOT/scripts/build_plugins.sh" "$STAGE/plugins" >/dev/null
qemu-img create -f qcow2 -F qcow2 -b alpine-base.qcow2 "$STAGE/disks/alpine-vm1.qcow2" >/dev/null
if [ -z "${ROOT_PASSWORD:-}" ]; then echo "ROOT_PASSWORD environment variable is required" >&2; exit 2; fi
ROOT_PASSWORD="$ROOT_PASSWORD" "$ROOT/scripts/make_alpine_vms.sh" "$SEEDGEN" 2 >/dev/null
cp "$SEEDGEN/seeds/seed-vm1.iso" "$STAGE/seeds/seed-vm1.iso"
cp "$ROOT/zig-out/bin/zvmmctl" "$STAGE/config-share/zvmmctl"

cat > "$STAGE/config/zvmm.toml" <<'TOML'
[system]
run_dir = "/run/zvmm"
memory_budget = "3G"
accel = "auto"
qemu = "/usr/bin/qemu-system-x86_64"
dbus_daemon = "/usr/bin/dbus-daemon"
virtiofsd = "/usr/libexec/virtiofsd"
share_dir = "/mnt/appdata/share"
share_tag = "share"
bridge = "br0"
TOML
cat >> "$STAGE/config/zvmm.toml" <<'TOML'

[[vm]]
name = "vm1"
memory = "320M"
vcpus = 1
video = "virtio-2d"
disk = "/mnt/appdata/disks/alpine-vm1.qcow2"
disk_if = "virtio"
cdrom = "/mnt/appdata/seeds/seed-vm1.iso"
serial = true
network = "tap"
autostart = true
grid = true
shares = ["config:/mnt/appdata/config-share"]
TOML
# Backward-compatible view for older rootfs slots; canonical config lives in config/zvmm.toml
ln -s config/zvmm.toml "$STAGE/uki-alpine.toml"
cat > "$STAGE/config/README.txt" <<'TXT'
ZVMM_DATA/config layout:
  zvmm.toml   - VMM VM config (read by /sbin/init; overrides /mnt/appdata/uki-alpine.toml)
  etc/        - files overlaid onto rootfs /etc at boot (tmpfs overlay), e.g.
                etc/hostname, etc/udhcpc/default.script, etc/zvmm/...
Only vm1 is preinstalled (root password set via ROOT_PASSWORD at image build). Slots vm2..vm9 are empty for
user-installed VMs: add qcow2 overlay + seed ISO under disks/ and seeds/, then
append a [[vm]] section here and run RELOAD CFG / reboot.
TXT

rm -f "$IMG"
truncate -s 512M "$IMG"
mke2fs -q -t ext4 -L ZVMM_DATA -d "$STAGE" -F "$IMG"
echo "created Alpine appdata disk $IMG ($(du -h "$IMG" | awk '{print $1}'))"
