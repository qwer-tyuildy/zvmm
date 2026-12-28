#!/bin/bash
# UKI + initramfs boot test using local KVM to simulate bare metal:
#   OVMF(UEFI) -> ESP \EFI\BOOT\BOOTX64.EFI (zvmm UKI: kernel+initramfs+cmdline)
#   -> initramfs /init starts VMM + 9 boot-sector VMs (nested KVM if available)
#   -> zvmm UI runs on virtio-gpu DRM (/dev/dri/card0) and writes a snapshot to
#      the host via virtiofs "hostshare" -> /out/uki-ui.ppm
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
REBUILD="${REBUILD:-0}"

if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/zvmm-uki.efi" ] || [ ! -f "$OUT/esp.img" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT"
fi
[ -f /usr/share/OVMF/OVMF_CODE_4M.fd ] || { echo "missing OVMF firmware" >&2; exit 1; }

rm -rf "$OUT/out"
mkdir -p "$OUT/out"
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$OUT/OVMF_VARS.fd"
rm -f "$OUT/hostshare.sock" "$OUT/serial.log" "$OUT/outer-qemu.log" "$OUT/virtiofsd.log"

FS_PID=""
Q_PID=""
cleanup() {
    if [ -n "$Q_PID" ]; then
        kill "$Q_PID" 2>/dev/null || true
        sleep 0.2
        kill -9 "$Q_PID" 2>/dev/null || true
    fi
    if [ -n "$FS_PID" ]; then kill "$FS_PID" 2>/dev/null || true; fi
}
trap cleanup EXIT

/usr/libexec/virtiofsd --shared-dir "$OUT/out" --socket-path "$OUT/hostshare.sock" \
    --sandbox=none --seccomp=none --cache=auto > "$OUT/virtiofsd.log" 2>&1 &
FS_PID=$!
for _ in $(seq 1 30); do [ -S "$OUT/hostshare.sock" ] && break; sleep 0.1; done
[ -S "$OUT/hostshare.sock" ] || { echo "FAIL virtiofsd socket" >&2; exit 1; }

T0=$(date +%s)
setsid qemu-system-x86_64 -name zvmm-uki -M q35,accel=kvm -cpu host -m 4096 -smp 4 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$OUT/OVMF_VARS.fd" \
    -drive if=none,id=esp,format=raw,file="$OUT/esp.img" -device virtio-blk-pci,drive=esp \
    -drive if=none,id=rootfs,format=raw,readonly=on,file="$OUT/rootfs-a.sqsh" -device virtio-blk-pci,drive=rootfs \
    -drive if=none,id=roothash,format=raw,readonly=on,file="$OUT/rootfs-a.hash" -device virtio-blk-pci,drive=roothash \
    -object memory-backend-memfd,id=mem,size=4096M,share=on -numa node,memdev=mem \
    -device virtio-gpu-pci -display none \
    -chardev socket,id=hostshare,path="$OUT/hostshare.sock" \
    -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
    -serial file:"$OUT/serial.log" -no-reboot > "$OUT/outer-qemu.log" 2>&1 &
Q_PID=$!

marker=0
for _ in $(seq 1 240); do
    if grep -aq 'APPLIANCE_INIT_DONE' "$OUT/serial.log" 2>/dev/null; then marker=1; break; fi
    if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
    sleep 0.25
done
T1=$(date +%s)
sleep 0.5
if [ "$marker" != 1 ]; then
    echo "FAIL appliance did not reach APPLIANCE_INIT_DONE" >&2
    tail -30 "$OUT/serial.log" 2>/dev/null | tr -d '\r' >&2
    tail -10 "$OUT/outer-qemu.log" >&2
    exit 1
fi
echo "PASS UKI booted via OVMF -> kernel+initramfs -> init (wall $((T1-T0))s incl. 7s UI run)"

# Wait for poweroff if still running, then clean up.
for _ in $(seq 1 30); do kill -0 "$Q_PID" 2>/dev/null || break; sleep 0.1; done
Q_PID_SAVED=$Q_PID; Q_PID=""
kill "$Q_PID_SAVED" 2>/dev/null || true; sleep 0.1; kill -9 "$Q_PID_SAVED" 2>/dev/null || true
kill "$FS_PID" 2>/dev/null || true; FS_PID=""

LOG="$OUT/out"
fail=0
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
chk "serial: init started" "grep -aq 'APPLIANCE: init start' '$OUT/serial.log'"
chk "serial: dm-verity verify OK + rootfs mounted" "grep -aq 'APPLIANCE: verity verify OK' '$OUT/serial.log' && grep -aq 'APPLIANCE: verity rootfs mounted (squashfs, read-only)' '$OUT/serial.log'"
chk "serial: modules loaded (kvm-intel/drm/virtiofs)" "grep -aq 'APPLIANCE: modules loaded' '$OUT/serial.log' && grep -aq 'insmod ok .*kvm-intel' '$OUT/serial.log' && grep -aq 'insmod ok .*virtiofs' '$OUT/serial.log'"
chk "serial: hostshare virtiofs mounted" "grep -aq 'hostshare mount attempts=0' '$OUT/serial.log'"
chk "serial: APPLIANCE_INIT_DONE" "grep -aq 'APPLIANCE_INIT_DONE' '$OUT/serial.log'"
chk "serial: UI started before VMM" "u=\$(grep -an 'APPLIANCE: UI ready before VMM' '$OUT/serial.log' | head -1 | cut -d: -f1); v=\$(grep -an 'APPLIANCE: VMM started after UI' '$OUT/serial.log' | head -1 | cut -d: -f1); [ -n \"\$u\" ] && [ -n \"\$v\" ] && [ \"\$u\" -lt \"\$v\" ]"
chk "appliance: timing phases ui_ready <= vmm_started <= ui_exit" "awk -F= '/^ui_ready=/{u=\$2} /^vmm_started=/{v=\$2} /^ui_exit=/{e=\$2} END{exit !(u!=\"\" && v!=\"\" && e!=\"\" && u<=v && v<=e)}' '$LOG/uki-timing.txt'"
chk "serial: powered off cleanly" "grep -aq 'reboot: Power down' '$OUT/serial.log'"
chk "dev: /dev/kvm present in appliance" "grep -q '/dev/kvm' '$LOG/uki-dev.txt'"
chk "dev: /dev/dri/card0 present in appliance" "grep -q 'card0' '$LOG/uki-dev.txt'"
chk "appliance: zvmmctl ping -> ok" "[ \"$(cat $LOG/uki-ping.txt 2>/dev/null)\" = 'ok' ]"
chk "appliance: 9 inner VMs running" "[ \$(grep -c '^vm vm[0-8] running ' '$LOG/uki-list.txt') = 9 ]"
chk "appliance: VMM log has 9 running (nested KVM)" "[ \$(grep -c 'running (qemu pid' '$LOG/uki-vmm.log') = 9 ]"
chk "appliance: UI set DRM mode on virtio-gpu" "grep -q 'drm: mode set OK' '$LOG/uki-ui.log'"
chk "appliance: UI rendered 9/9 VM frames" "grep -q 'vms_with_frame=9/9' '$LOG/uki-ui.log'"
chk "appliance: UI snapshot written" "grep -q 'ppm: wrote /out/uki-ui.ppm' '$LOG/uki-ui.log'"
chk "appliance: nested KVM available (vmx flag)" "grep -q 'vmx' '$LOG/uki-cpu.txt'"

python3 - "$LOG" "$ROOT/docs" <<'PY'
import sys, os
from PIL import Image
log, docs = sys.argv[1], sys.argv[2]
os.makedirs(docs, exist_ok=True)
fails = 0
def check(cond, msg):
    global fails
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond: fails += 1
p = os.path.join(log, "uki-ui.ppm")
if not os.path.exists(p):
    check(False, "uki-ui.ppm exists")
else:
    im = Image.open(p).convert("RGB")
    check(im.size == (1280, 800), f"UI snapshot size {im.size[0]}x{im.size[1]} (expected 1280x800)")
    im.save(os.path.join(docs, "uki_ui.png"))
    im.save(os.path.join(log, "uki-ui.png"))
    want = [
        [(0,0,168),(0,168,0),(168,0,0)],
        [(168,0,168),(168,87,0),(87,87,255)],
        [(87,255,87),(255,87,87),(255,255,87)],
    ]
    # 1280x800 with 256px right sidebar -> grid area 1024x800 (cell 341x266)
    cw = 1024 // 3; ch = 800 // 3
    for r in range(3):
        for c in range(3):
            x = c * cw + cw // 2; y = r * ch + ch // 2
            px=im.getpixel((x,y)); exp=want[r][c]
            ok=all(abs(px[i]-exp[i])<=12 for i in range(3))
            check(ok, f"UI tile ({r},{c}) color {px} ~ {exp}")
    check(im.getpixel((1270, 790)) != (16,18,22), "UI right sidebar covers right edge")
sys.exit(1 if fails else 0)
PY
rc=$?
if [ "$rc" != 0 ] || [ "$fail" != 0 ]; then echo "UKI test FAILED" >&2; exit 1; fi
echo "all UKI checks passed"
