#!/bin/bash
# Secure Boot test (local KVM + OVMF secureboot firmware):
#   positive: signed UKI boots with SecureBoot ON
#   negative: unsigned UKI is rejected by OVMF Secure Boot
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
REBUILD="${REBUILD:-0}"

if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/zvmm-uki.efi" ] || [ ! -f "$OUT/esp.img" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT"
fi
if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/zvmm-uki.signed.efi" ] || [ ! -f "$OUT/OVMF_VARS.secboot.fd" ] || [ ! -f "$OUT/esp-sb.img" ] \
    || [ "$OUT/zvmm-uki.signed.efi" -ot "$OUT/zvmm-uki.efi" ] || [ "$OUT/esp-sb.img" -ot "$OUT/zvmm-uki.efi" ]; then
    "$ROOT/scripts/build_uki_secureboot.sh" "$OUT"
fi
for f in /usr/share/OVMF/OVMF_CODE_4M.secboot.fd /usr/share/OVMF/OVMF_VARS_4M.fd; do
    [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }
done

FS_PID=""
Q_PID=""
cleanup() {
    if [ -n "$Q_PID" ]; then kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; fi
    if [ -n "$FS_PID" ]; then kill "$FS_PID" 2>/dev/null || true; fi
}
trap cleanup EXIT

# --- signature sanity ---
sbverify --cert "$OUT/keys/db.crt" "$OUT/zvmm-uki.signed.efi" >/dev/null
if sbverify --cert "$OUT/keys/db.crt" "$OUT/zvmm-uki.efi" >/dev/null 2>&1; then
    echo "FAIL unsigned UKI should not verify" >&2; exit 1
fi
echo "PASS sbverify: signed UKI verifies with db cert; unsigned UKI does not"

# --- positive: signed UKI under Secure Boot ---
rm -rf "$OUT/out-sb"; mkdir -p "$OUT/out-sb"
cp "$OUT/OVMF_VARS.secboot.fd" "$OUT/OVMF_VARS.sb-run.fd"
rm -f "$OUT/hostshare-sb.sock" "$OUT/serial-sb.log" "$OUT/outer-sb.log" "$OUT/vfs-sb.log"
/usr/libexec/virtiofsd --shared-dir "$OUT/out-sb" --socket-path "$OUT/hostshare-sb.sock" \
    --sandbox=none --seccomp=none --cache=auto > "$OUT/vfs-sb.log" 2>&1 &
FS_PID=$!
for _ in $(seq 1 30); do [ -S "$OUT/hostshare-sb.sock" ] && break; sleep 0.1; done
[ -S "$OUT/hostshare-sb.sock" ] || { echo "FAIL virtiofsd" >&2; exit 1; }
T0=$(date +%s)
setsid qemu-system-x86_64 -name zvmm-uki -M q35,accel=kvm,smm=on -cpu host -m 4096 -smp 4 \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
    -drive if=pflash,format=raw,file="$OUT/OVMF_VARS.sb-run.fd" \
    -drive if=none,id=esp,format=raw,file="$OUT/esp-sb.img" -device virtio-blk-pci,drive=esp \
    -drive if=none,id=rootfs,format=raw,readonly=on,file="$OUT/rootfs-a.sqsh" -device virtio-blk-pci,drive=rootfs \
    -drive if=none,id=roothash,format=raw,readonly=on,file="$OUT/rootfs-a.hash" -device virtio-blk-pci,drive=roothash \
    -object memory-backend-memfd,id=mem,size=4096M,share=on -numa node,memdev=mem \
    -device virtio-gpu-pci -display none \
    -chardev socket,id=hostshare,path="$OUT/hostshare-sb.sock" \
    -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
    -serial file:"$OUT/serial-sb.log" -no-reboot > "$OUT/outer-sb.log" 2>&1 &
Q_PID=$!
marker=0
for _ in $(seq 1 160); do
    if grep -aq 'APPLIANCE_INIT_DONE' "$OUT/serial-sb.log" 2>/dev/null; then marker=1; break; fi
    if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
    sleep 0.25
done
T1=$(date +%s)
sleep 0.4
if [ "$marker" != 1 ]; then
    echo "FAIL signed UKI did not boot under Secure Boot" >&2
    tail -20 "$OUT/serial-sb.log" 2>/dev/null | tr -d '\r' >&2
    exit 1
fi
echo "PASS Secure Boot positive: signed UKI booted under OVMF SecureBoot (wall $((T1-T0))s)"
kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; Q_PID=""
kill "$FS_PID" 2>/dev/null || true; FS_PID=""

LOG="$OUT/out-sb"
fail=0
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
chk "signed boot: no Secure Boot rejection in serial log" "! grep -aq 'rejected probably by Secure Boot' '$OUT/serial-sb.log'"
chk "signed boot: APPLIANCE init started" "grep -aq 'APPLIANCE: init start' '$OUT/serial-sb.log'"
chk "signed boot: APPLIANCE_INIT_DONE + power down" "grep -aq 'APPLIANCE_INIT_DONE' '$OUT/serial-sb.log' && grep -aq 'reboot: Power down' '$OUT/serial-sb.log'"
chk "signed boot: zvmmctl ping -> ok" "[ \"$(cat $LOG/uki-ping.txt 2>/dev/null)\" = 'ok' ]"
chk "signed boot: 9 inner VMs running" "[ \$(grep -c '^vm vm[0-8] running ' '$LOG/uki-list.txt') = 9 ]"
chk "signed boot: UI DRM mode + 9/9 frames + snapshot" "grep -q 'drm: mode set OK' '$LOG/uki-ui.log' && grep -q 'vms_with_frame=9/9' '$LOG/uki-ui.log' && grep -q 'ppm: wrote /out/uki-ui.ppm' '$LOG/uki-ui.log' && [ -s '$LOG/uki-ui.ppm' ]"

# --- negative: unsigned UKI rejected under Secure Boot ---
rm -rf "$OUT/out-neg"; mkdir -p "$OUT/out-neg"
cp "$OUT/OVMF_VARS.secboot.fd" "$OUT/OVMF_VARS.neg-run.fd"
rm -f "$OUT/serial-neg.log" "$OUT/outer-neg.log"
setsid qemu-system-x86_64 -name zvmm-uki -M q35,accel=kvm,smm=on -cpu host -m 1024 -smp 1 \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd \
    -drive if=pflash,format=raw,file="$OUT/OVMF_VARS.neg-run.fd" \
    -drive if=none,id=esp,format=raw,file="$OUT/esp-unsigned.img" -device virtio-blk-pci,drive=esp \
    -display none -serial file:"$OUT/serial-neg.log" -no-reboot > "$OUT/outer-neg.log" 2>&1 &
Q_PID=$!
rejected=0
for _ in $(seq 1 60); do
    if grep -aq 'rejected probably by Secure Boot\|Access Denied' "$OUT/serial-neg.log" 2>/dev/null; then rejected=1; break; fi
    if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
    sleep 0.25
done
kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; Q_PID=""
chk "negative: unsigned UKI rejected by Secure Boot" "[ '$rejected' = 1 ]"
chk "negative: unsigned UKI never reached /init" "! grep -aq 'APPLIANCE: init start' '$OUT/serial-neg.log'"
chk "negative: no APPLIANCE_INIT_DONE for unsigned image" "! grep -aq 'APPLIANCE_INIT_DONE' '$OUT/serial-neg.log'"

if [ "$fail" != 0 ]; then echo "Secure Boot test FAILED" >&2; exit 1; fi
echo "all Secure Boot checks passed"
