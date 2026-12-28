#!/bin/bash
# UKI appliance + real Alpine guests test (local KVM):
#   OVMF -> UKI (kernel+initramfs) -> /init mounts data disk (ext4, /dev/vdb)
#   -> VMM inside appliance starts 2 autostart Alpine 3.25 cloud VMs (nested KVM, virtio-gpu 2D); other 7 stay stopped/on-demand
#   -> zvmm UI renders 2 live Alpine consoles + 7 placeholders + system sidebar on virtio-gpu DRM
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
REBUILD="${REBUILD:-0}"

if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/zvmm-uki.efi" ] || [ ! -f "$OUT/esp.img" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT"
fi
if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/appdata.img" ]; then
    "$ROOT/scripts/make_uki_appdata.sh" "$OUT/appdata.img"
fi
[ -f /usr/share/OVMF/OVMF_CODE_4M.fd ] || { echo "missing OVMF firmware" >&2; exit 1; }
# Use a private copy of appdata so tests can verify ZVMM_DATA/config/etc override.
APPDATA_RUN="$OUT/appdata-ui-test.img"
cp --sparse=always "$OUT/appdata.img" "$APPDATA_RUN"
if command -v debugfs >/dev/null 2>&1; then
    printf 'zvmm-override\n' > "$OUT/cfg-hostname.txt"
    debugfs -w -R "write $OUT/cfg-hostname.txt /config/etc/hostname" "$APPDATA_RUN" >/dev/null 2>&1 || true
fi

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
    rm -f "$OUT/appdata-ui-test.img"
}
trap cleanup EXIT

/usr/libexec/virtiofsd --shared-dir "$OUT/out" --socket-path "$OUT/hostshare.sock" \
    --sandbox=none --seccomp=none --cache=auto > "$OUT/virtiofsd.log" 2>&1 &
FS_PID=$!
for _ in $(seq 1 30); do [ -S "$OUT/hostshare.sock" ] && break; sleep 0.1; done
[ -S "$OUT/hostshare.sock" ] || { echo "FAIL virtiofsd socket" >&2; exit 1; }

T0=$(date +%s)
setsid qemu-system-x86_64 -name zvmm-uki -M q35,accel=kvm -cpu host -m 5120 -smp 4 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$OUT/OVMF_VARS.fd" \
    -drive if=none,id=esp,format=raw,file="$OUT/esp.img" -device virtio-blk-pci,drive=esp \
    -drive if=none,id=rootfs,format=raw,readonly=on,file="$OUT/rootfs-a.sqsh" -device virtio-blk-pci,drive=rootfs \
    -drive if=none,id=roothash,format=raw,readonly=on,file="$OUT/rootfs-a.hash" -device virtio-blk-pci,drive=roothash \
    -drive if=none,id=appdata,format=raw,file="$APPDATA_RUN" -device virtio-blk-pci,drive=appdata \
    -object memory-backend-memfd,id=mem,size=5120M,share=on -numa node,memdev=mem \
    -device virtio-gpu-pci -display none \
    -chardev socket,id=hostshare,path="$OUT/hostshare.sock" \
    -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
    -serial file:"$OUT/serial.log" -no-reboot > "$OUT/outer-qemu.log" 2>&1 &
Q_PID=$!

marker=0
for _ in $(seq 1 400); do
    if grep -aq 'APPLIANCE_INIT_DONE' "$OUT/serial.log" 2>/dev/null; then marker=1; break; fi
    if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
    sleep 0.25
done
T1=$(date +%s)
sleep 0.5
if [ "$marker" != 1 ]; then
    echo "FAIL appliance did not reach APPLIANCE_INIT_DONE" >&2
    tail -40 "$OUT/serial.log" 2>/dev/null | tr -d '\r' >&2
    tail -10 "$OUT/outer-qemu.log" >&2
    exit 1
fi
echo "PASS UKI appliance booted and initialized (wall $((T1-T0))s incl. 2 autostart Alpine boot + 6s UI run)"

for _ in $(seq 1 30); do kill -0 "$Q_PID" 2>/dev/null || break; sleep 0.1; done
Q_SAVED=$Q_PID; Q_PID=""
kill "$Q_SAVED" 2>/dev/null || true; sleep 0.1; kill -9 "$Q_SAVED" 2>/dev/null || true
kill "$FS_PID" 2>/dev/null || true; FS_PID=""

LOG="$OUT/out"
fail=0
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
chk "serial: appliance alpine mode" "grep -aq 'APPLIANCE: mode=alpine' '$OUT/serial.log'"
chk "serial: dm-verity verify OK + rootfs mounted" "grep -aq 'APPLIANCE: verity verify OK' '$OUT/serial.log' && grep -aq 'APPLIANCE: verity rootfs mounted' '$OUT/serial.log'"
chk "serial: 1 autostart Alpine login prompt inside appliance" "grep -aq 'APPLIANCE: alpine login prompts=1' '$OUT/serial.log'"
chk "serial: VMM config read from ZVMM_DATA/config/zvmm.toml" "grep -aq 'config=/mnt/appdata/config/zvmm.toml' '$OUT/serial.log'"
chk "serial: /etc overlay applied from ZVMM_DATA/config/etc" "grep -aq 'APPLIANCE: applied /etc overlay from ZVMM_DATA/config/etc' '$OUT/serial.log' && grep -aq 'APPLIANCE: hostname=zvmm-override' '$OUT/serial.log'"
chk "serial: UI started before VMM" "u=\$(grep -an 'APPLIANCE: UI ready before VMM' '$OUT/serial.log' | head -1 | cut -d: -f1); v=\$(grep -an 'APPLIANCE: VMM started after UI' '$OUT/serial.log' | head -1 | cut -d: -f1); [ -n \"\$u\" ] && [ -n \"\$v\" ] && [ \"\$u\" -lt \"\$v\" ]"
chk "appliance: timing phases ui_ready < vmm_started < alpine_login" "awk -F= '/^ui_ready=/{u=\$2} /^vmm_started=/{v=\$2} /^alpine_login=/{l=\$2} END{exit !(u!=\"\" && v!=\"\" && l!=\"\" && u<=v && v<=l)}' '$LOG/uki-timing.txt'"
chk "serial: devpts mounted on /dev/pts (PTY terminal)" "grep -aq 'APPLIANCE: devpts mounted on /dev/pts' '$OUT/serial.log'"
chk "serial: up2k fileserver disabled by default" "grep -aq 'APPLIANCE: up2k fileserver disabled by default' '$OUT/serial.log' && [ ! -f '$LOG/uki-fileserver.log' ]"
chk "appliance: up2k-server binary packaged" "[ -x '$OUT/rootfs-build/usr/bin/up2k-server' ]"
chk "serial: APPLIANCE_INIT_DONE" "grep -aq 'APPLIANCE_INIT_DONE' '$OUT/serial.log'"
chk "serial: powered off cleanly" "grep -aq 'reboot: Power down' '$OUT/serial.log'"
chk "appliance: mode file = alpine" "[ \"$(cat $LOG/uki-mode.txt 2>/dev/null)\" = 'alpine' ]"
chk "appliance: zvmmctl ping -> ok" "[ \"$(cat $LOG/uki-ping.txt 2>/dev/null)\" = 'ok' ]"
chk "appliance: only vm1 running (no other configured VMs)" "[ \$(grep -c '^vm vm' '$LOG/uki-list.txt') = 1 ] && grep -q '^vm vm1 running ' '$LOG/uki-list.txt'"
chk "appliance: VMM log 1 running (nested KVM)" "[ \$(grep -c 'running (qemu pid' '$LOG/uki-vmm.log') = 1 ]"
chk "appliance: UI set DRM mode on virtio-gpu" "grep -q 'drm: mode set OK' '$LOG/uki-ui.log'"
chk "appliance: UI rendered 1/1 configured Alpine frame" "grep -q 'vms_with_frame=1/1' '$LOG/uki-ui.log'"
chk "appliance: UI snapshot written" "grep -q 'ppm: wrote /out/uki-ui.ppm' '$LOG/uki-ui.log'"
all_login=1
f="$LOG/vm1-serial.log"
if ! ( [ -f "$f" ] && grep -aq 'login:' "$f" ); then all_login=0; echo "missing login: in vm1 serial log" >&2; fi
chk "guest serial logs: vm1 reached login" "[ '$all_login' = 1 ]"
chk "guest vm0/vm2..vm8 not started (no serial logs)" "[ ! -f '$LOG/vm0-serial.log' ] && [ ! -f '$LOG/vm2-serial.log' ] && [ ! -f '$LOG/vm8-serial.log' ]"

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
    im.save(os.path.join(docs, "uki_alpine_ui.png"))
    im.save(os.path.join(log, "uki-ui.png"))
    # 1280x800 with 256px right sidebar -> grid area 1024x800 (cell 341x266)
    gw = 1024; cw = gw // 3; ch = 800 // 3
    for r in range(3):
        for c in range(3):
            idx = r * 3 + c
            x = c * cw + 2; y = r * ch + 2
            w = cw - 4; h = ch - 4
            bright = 0
            for yy in range(y + 16, y + h - 16, 4):
                for xx in range(x + 16, x + w - 16, 4):
                    px = im.getpixel((xx, yy))
                    if sum(px) > 350:
                        bright += 1
            center = im.getpixel((x + w // 2, y + h // 2))
            corner = im.getpixel((x + 30, y + 30))
            if idx == 0:
                check(bright > 120, f"UI tile 0 shows vm1 Alpine console text (bright={bright})")
            else:
                ok_bg = all(abs(corner[i] - (18, 21, 27)[i]) <= 10 for i in range(3))
                check(ok_bg and bright > 4, f"UI tile {idx} shows EMPTY slot (corner={corner}, center={center}, bright={bright})")
    # sidebar background + text
    check(im.getpixel((1270, 790)) == (18, 22, 30), "UI right sidebar background present")
    sbright = 0
    for y in range(0, 800, 4):
        for x in range(1024, 1280, 4):
            if sum(im.getpixel((x, y))) > 350: sbright += 1
    check(sbright > 200, f"UI sidebar shows system info/buttons (bright={sbright})")
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail=1
if [ "$fail" != 0 ]; then echo "UKI Alpine test FAILED" >&2; exit 1; fi
echo "all UKI Alpine checks passed"
