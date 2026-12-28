#!/bin/bash
# Test the dd-able GPT disk image with local KVM:
#   Boot 1: whole disk image as virtio-blk + OVMF Secure Boot (signed UKI A)
#           -> Alpine mode (1 preinstalled vm1; 8 empty slots for user VMs from data partition), verity rootfs
#   Host  : loop-mount data partition rw, verify guest-written files, write marker
#   Boot 2: whole disk image as USB mass storage (qemu-xhci + usb-storage) +
#           standard OVMF -> USB boot works, host marker persisted, boot count=2
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-/tmp/zvmm-uki}"
SRC_DISK="${1:-$ROOT/images/zvmm-disk.img}"
REBUILD="${REBUILD:-0}"
if [ "$REBUILD" = "1" ] || [ ! -f "$SRC_DISK" ]; then
    OUT_DIR="$OUT_DIR" "$ROOT/scripts/build_disk.sh" "$SRC_DISK"
fi
[ -f "$SRC_DISK" ] || { echo "missing disk image $SRC_DISK" >&2; exit 1; }
# Always work on a private copy so boot tests never mutate the deliverable image.
DISK="$OUT_DIR/disk-test.img"
cp --sparse=always "$SRC_DISK" "$DISK"
[ -f "$OUT_DIR/OVMF_VARS.secboot.fd" ] || { OUT_DIR="$OUT_DIR" "$ROOT/scripts/build_disk.sh" "$DISK"; }

FS_PID=""
Q_PID=""
LOOP=""
MNT=""
cleanup() {
    if [ -n "$Q_PID" ]; then kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; fi
    if [ -n "$FS_PID" ]; then kill "$FS_PID" 2>/dev/null || true; fi
    if [ -n "$MNT" ] && [ -d "$MNT" ]; then umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true; fi
    if [ -n "$LOOP" ]; then losetup -d "$LOOP" 2>/dev/null || true; fi
    [ -n "${DISK:-}" ] && rm -f "$DISK"
}
trap cleanup EXIT

fail=0
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

# --- basic disk image checks ---
chk "disk image is raw GPT disk (protective MBR ID=0xee)" "file '$DISK' | grep -q 'ID=0xee'"
for n in ZVMM_ESP ZVMM_ROOT_A ZVMM_ROOT_B ZVMM_DATA; do
    chk "disk GPT has partition $n" "sgdisk -p '$DISK' 2>/dev/null | grep -q '$n'"
done
chk "disk image has EFI fallback bootloader in ESP" "mdir -i '$DISK@@1048576' ::/EFI/BOOT 2>/dev/null | grep -qi BOOTX64"

run_boot() { # name mode(secure|usb) timeout_iters
    local name="$1" mode="$2" iters="${3:-400}"
    rm -rf "$OUT_DIR/out-$name"; mkdir -p "$OUT_DIR/out-$name"
    rm -f "$OUT_DIR/hostshare-$name.sock" "$OUT_DIR/serial-$name.log"
    /usr/libexec/virtiofsd --shared-dir "$OUT_DIR/out-$name" --socket-path "$OUT_DIR/hostshare-$name.sock" \
        --sandbox=none --seccomp=none --cache=auto > "$OUT_DIR/vfs-$name.log" 2>&1 &
    FS_PID=$!
    for _ in $(seq 1 30); do [ -S "$OUT_DIR/hostshare-$name.sock" ] && break; sleep 0.1; done
    [ -S "$OUT_DIR/hostshare-$name.sock" ] || { echo "FAIL virtiofsd ($name)" >&2; exit 1; }
    T0=$(date +%s)
    if [ "$mode" = "secure" ]; then
        cp "$OUT_DIR/OVMF_VARS.secboot.fd" "$OUT_DIR/vars-$name.fd"
        setsid qemu-system-x86_64 -name zvmm-disk -M q35,accel=kvm,smm=on -cpu host -m 5120 -smp 4 \
            -global driver=cfi.pflash01,property=secure,value=on \
            -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
            -drive if=pflash,format=raw,file="$OUT_DIR/vars-$name.fd" \
            -drive if=none,id=disk,format=raw,file="$DISK" -device virtio-blk-pci,drive=disk \
            -object memory-backend-memfd,id=mem,size=5120M,share=on -numa node,memdev=mem \
            -device virtio-gpu-pci -display none \
            -chardev socket,id=hostshare,path="$OUT_DIR/hostshare-$name.sock" \
            -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
            -serial file:"$OUT_DIR/serial-$name.log" -no-reboot > "$OUT_DIR/outer-$name.log" 2>&1 &
    else
        cp /usr/share/OVMF/OVMF_VARS_4M.fd "$OUT_DIR/vars-$name.fd"
        setsid qemu-system-x86_64 -name zvmm-disk -M q35,accel=kvm -cpu host -m 5120 -smp 4 \
            -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
            -drive if=pflash,format=raw,file="$OUT_DIR/vars-$name.fd" \
            -drive if=none,id=usbdisk,format=raw,file="$DISK" \
            -device qemu-xhci -device usb-storage,drive=usbdisk \
            -object memory-backend-memfd,id=mem,size=5120M,share=on -numa node,memdev=mem \
            -device virtio-gpu-pci -display none \
            -chardev socket,id=hostshare,path="$OUT_DIR/hostshare-$name.sock" \
            -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
            -serial file:"$OUT_DIR/serial-$name.log" -no-reboot > "$OUT_DIR/outer-$name.log" 2>&1 &
    fi
    Q_PID=$!
    local hit=0
    for _ in $(seq 1 "$iters"); do
        if grep -aq 'APPLIANCE_INIT_DONE' "$OUT_DIR/serial-$name.log" 2>/dev/null; then hit=1; break; fi
        if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
        sleep 0.25
    done
    T1=$(date +%s)
    sleep 1
    kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; Q_PID=""
    kill "$FS_PID" 2>/dev/null || true; FS_PID=""
    echo "$((T1 - T0)) $hit"
}

# ================= Boot 1: virtio-blk + Secure Boot =================
echo "=== Boot 1: disk image as virtio-blk with OVMF Secure Boot ==="
read -r secs hit < <(run_boot disk1 secure 420)
chk "boot1 (virtio+SecureBoot) reached APPLIANCE_INIT_DONE in ${secs}s" "[ '$hit' = 1 ]"
if [ "$hit" != 1 ]; then tail -25 "$OUT_DIR/serial-disk1.log" 2>/dev/null | tr -d '\r' >&2; exit 1; fi
chk "boot1: no Secure Boot rejection" "! grep -aq 'rejected probably by Secure Boot' '$OUT_DIR/serial-disk1.log'"
chk "boot1: dm-verity verify OK + rootfs mounted" "grep -aq 'APPLIANCE: verity verify OK' '$OUT_DIR/serial-disk1.log' && grep -aq 'APPLIANCE: verity rootfs mounted (squashfs, read-only)' '$OUT_DIR/serial-disk1.log'"
chk "boot1: alpine mode + 1 autostart login prompt" "grep -aq 'APPLIANCE: mode=alpine' '$OUT_DIR/serial-disk1.log' && grep -aq 'APPLIANCE: alpine login prompts=1' '$OUT_DIR/serial-disk1.log'"
chk "boot1: config read from ZVMM_DATA/config/zvmm.toml" "grep -aq 'config=/mnt/appdata/config/zvmm.toml' '$OUT_DIR/serial-disk1.log'"
chk "boot1: UI started before VMM" "u=\$(grep -an 'APPLIANCE: UI ready before VMM' '$OUT_DIR/serial-disk1.log' | head -1 | cut -d: -f1); v=\$(grep -an 'APPLIANCE: VMM started after UI' '$OUT_DIR/serial-disk1.log' | head -1 | cut -d: -f1); [ -n \"\$u\" ] && [ -n \"\$v\" ] && [ \"\$u\" -lt \"\$v\" ]"
chk "boot1: timing file ui_ready < vmm_started < alpine_login" "awk -F= '/^ui_ready=/{u=\$2} /^vmm_started=/{v=\$2} /^alpine_login=/{l=\$2} END{exit !(u!=\"\" && v!=\"\" && l!=\"\" && u<=v && v<=l)}' '$OUT_DIR/out-disk1/uki-timing.txt'"
chk "boot1: slot A + rootfs marker" "grep -q '^slot=a$' '$OUT_DIR/out-disk1/uki-slot.txt' && grep -q 'rootfs=squashfs dm-verity ro' '$OUT_DIR/out-disk1/uki-slot.txt'"
chk "boot1: data partition mounted rw (boot_count=1, no host marker yet)" "grep -q '^boot_count=1$' '$OUT_DIR/out-disk1/uki-data.txt' && grep -q '^host_marker=$' '$OUT_DIR/out-disk1/uki-data.txt'"
chk "boot1: only vm1 running + ping ok + UI 1/1" "[ \"\$(cat $OUT_DIR/out-disk1/uki-ping.txt 2>/dev/null)\" = 'ok' ] && [ \$(grep -c '^vm vm' $OUT_DIR/out-disk1/uki-list.txt) = 1 ] && grep -q '^vm vm1 running ' $OUT_DIR/out-disk1/uki-list.txt && grep -q 'vms_with_frame=1/1' $OUT_DIR/out-disk1/uki-ui.log"
all_login=0
f="$OUT_DIR/out-disk1/vm1-serial.log"
if [ -f "$f" ] && grep -aq 'login:' "$f"; then all_login=1; fi
chk "boot1: vm1 Alpine serial log shows login" "[ '$all_login' = 1 ]"
[ -f "$OUT_DIR/out-disk1/uki-ui.ppm" ] && python3 -c "from PIL import Image; Image.open('$OUT_DIR/out-disk1/uki-ui.ppm').save('$ROOT/docs/disk_ui.png')" 2>/dev/null || true

# ================= host: data partition rw test =================
echo "=== Host: loop-mount ZVMM_DATA partition rw ==="
LOOP=$(losetup -Pf --show "$DISK")
for _ in $(seq 1 30); do [ -b "${LOOP}p4" ] && break; sleep 0.1; done
[ -b "${LOOP}p4" ] || { echo "FAIL loop partition ${LOOP}p4" >&2; exit 1; }
MNT=$(mktemp -d)
chk "host: mount data partition rw" "mount '${LOOP}p4' '$MNT'"
chk "host: autostart Alpine guest wrote hello file to data partition" "[ -f '$MNT/share/hello-alpine-vm1.txt' ] && grep -q 'hello from alpine-vm1' '$MNT/share/hello-alpine-vm1.txt'"
chk "host: config dir has single vm1 in zvmm.toml" "[ -f '$MNT/config/zvmm.toml' ] && grep -q 'name = \"vm1\"' '$MNT/config/zvmm.toml' && [ \$(grep -c '^name = ' '$MNT/config/zvmm.toml') = 1 ]"
chk "host: vm1 cloud-init wrote vm1-ready on data partition" "[ -f '$MNT/config-share/vm1-ready' ]"
chk "host: boot-count persisted as 1" "[ \"\$(cat $MNT/boot-count 2>/dev/null)\" = 1 ]"
echo "host-rw-marker-OK" > "$MNT/host-marker.txt"
chk "host: write marker to data partition" "[ \"\$(cat $MNT/host-marker.txt)\" = 'host-rw-marker-OK' ]"
sync
umount "$MNT"; rmdir "$MNT"; MNT=""
losetup -d "$LOOP"; LOOP=""
echo "PASS host: data partition rw mount/write/unmount succeeded"

# ================= Boot 2: USB mass storage + standard OVMF =================
echo "=== Boot 2: disk image as USB mass storage with standard OVMF ==="
read -r secs hit < <(run_boot disk2 usb 500)
chk "boot2 (USB mass storage) reached APPLIANCE_INIT_DONE in ${secs}s" "[ '$hit' = 1 ]"
if [ "$hit" != 1 ]; then tail -30 "$OUT_DIR/serial-disk2.log" 2>/dev/null | tr -d '\r' >&2; exit 1; fi
chk "boot2: dm-verity verify OK + rootfs mounted" "grep -aq 'APPLIANCE: verity verify OK' '$OUT_DIR/serial-disk2.log' && grep -aq 'APPLIANCE: verity rootfs mounted' '$OUT_DIR/serial-disk2.log'"
chk "boot2: alpine mode + 1 autostart login prompt" "grep -aq 'APPLIANCE: mode=alpine' '$OUT_DIR/serial-disk2.log' && grep -aq 'APPLIANCE: alpine login prompts=1' '$OUT_DIR/serial-disk2.log'"
chk "boot2: slot A still selected" "grep -q '^slot=a$' '$OUT_DIR/out-disk2/uki-slot.txt'"
chk "boot2: host marker visible in guest + boot_count=2" "grep -q '^host_marker=host-rw-marker-OK$' '$OUT_DIR/out-disk2/uki-data.txt' && grep -q '^boot_count=2$' '$OUT_DIR/out-disk2/uki-data.txt'"
chk "boot2: only vm1 running + ping ok + UI 1/1" "[ \"\$(cat $OUT_DIR/out-disk2/uki-ping.txt 2>/dev/null)\" = 'ok' ] && [ \$(grep -c '^vm vm' $OUT_DIR/out-disk2/uki-list.txt) = 1 ] && grep -q '^vm vm1 running ' $OUT_DIR/out-disk2/uki-list.txt && grep -q 'vms_with_frame=1/1' $OUT_DIR/out-disk2/uki-ui.log"
all_login=0
f="$OUT_DIR/out-disk2/vm1-serial.log"
if [ -f "$f" ] && grep -aq 'login:' "$f"; then all_login=1; fi
chk "boot2: vm1 Alpine serial log shows login after USB boot" "[ '$all_login' = 1 ]"

if [ "$fail" != 0 ]; then echo "disk image test FAILED" >&2; exit 1; fi
echo "all disk image checks passed"
