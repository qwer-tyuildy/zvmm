#!/bin/bash
# dm-verity rootfs + A/B slot + tamper detection test (local KVM + OVMF):
#   slot A: esp.img + rootfs-a.sqsh + rootfs-a.hash   -> /out/uki-slot.txt = slot=a
#   slot B: esp-b.img + rootfs-b.sqsh + rootfs-b.hash -> /out/uki-slot.txt = slot=b
#   tamper: corrupt rootfs-a data byte -> verity verify FAILED, no APPLIANCE_INIT_DONE
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
REBUILD="${REBUILD:-0}"
if [ "$REBUILD" = "1" ] || [ ! -f "$OUT/zvmm-uki-a.efi" ] || [ ! -f "$OUT/rootfs-a.sqsh" ] || [ ! -f "$OUT/rootfs-b.sqsh" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT"
fi
for f in esp.img esp-b.img rootfs-a.sqsh rootfs-a.hash rootfs-b.sqsh rootfs-b.hash; do
    [ -f "$OUT/$f" ] || { echo "missing $OUT/$f" >&2; exit 1; }
done

FS_PID=""
Q_PID=""
cleanup() {
    if [ -n "$Q_PID" ]; then kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; fi
    if [ -n "$FS_PID" ]; then kill "$FS_PID" 2>/dev/null || true; fi
}
trap cleanup EXIT

fail=0
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

boot_case() { # name esp rootfs hash wait_pattern timeout_iters
    local name="$1" esp="$2" rootfs="$3" hash="$4" pattern="$5" iters="${6:-200}"
    rm -rf "$OUT/out-$name"; mkdir -p "$OUT/out-$name"
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$OUT/OVMF_VARS.$name.fd"
    rm -f "$OUT/hostshare-$name.sock" "$OUT/serial-$name.log"
    /usr/libexec/virtiofsd --shared-dir "$OUT/out-$name" --socket-path "$OUT/hostshare-$name.sock" \
        --sandbox=none --seccomp=none --cache=auto > "$OUT/vfs-$name.log" 2>&1 &
    FS_PID=$!
    for _ in $(seq 1 30); do [ -S "$OUT/hostshare-$name.sock" ] && break; sleep 0.1; done
    [ -S "$OUT/hostshare-$name.sock" ] || { echo "FAIL virtiofsd ($name)" >&2; exit 1; }
    T0=$(date +%s)
    setsid qemu-system-x86_64 -name zvmm-uki -M q35,accel=kvm -cpu host -m 4096 -smp 4 \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive if=pflash,format=raw,file="$OUT/OVMF_VARS.$name.fd" \
        -drive if=none,id=esp,format=raw,file="$esp" -device virtio-blk-pci,drive=esp \
        -drive if=none,id=rootfs,format=raw,readonly=on,file="$rootfs" -device virtio-blk-pci,drive=rootfs \
        -drive if=none,id=roothash,format=raw,readonly=on,file="$hash" -device virtio-blk-pci,drive=roothash \
        -object memory-backend-memfd,id=mem,size=4096M,share=on -numa node,memdev=mem \
        -device virtio-gpu-pci -display none \
        -chardev socket,id=hostshare,path="$OUT/hostshare-$name.sock" \
        -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
        -serial file:"$OUT/serial-$name.log" -no-reboot > "$OUT/outer-$name.log" 2>&1 &
    Q_PID=$!
    local hit=0
    for _ in $(seq 1 "$iters"); do
        if grep -aq "$pattern" "$OUT/serial-$name.log" 2>/dev/null; then hit=1; break; fi
        if ! kill -0 "$Q_PID" 2>/dev/null; then break; fi
        sleep 0.25
    done
    T1=$(date +%s)
    sleep 0.3
    kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; Q_PID=""
    kill "$FS_PID" 2>/dev/null || true; FS_PID=""
    echo "$((T1 - T0)) $hit"
}

# --- slot A ---
ra=$(cat "$OUT/rootfs-a.roothash"); rb=$(cat "$OUT/rootfs-b.roothash")
[ "$ra" != "$rb" ] || { echo "FAIL slot A/B root hashes are identical" >&2; exit 1; }
echo "PASS slot A/B root hashes differ (A=${ra:0:16}... B=${rb:0:16}...)"

read -r secs hit < <(boot_case a "$OUT/esp.img" "$OUT/rootfs-a.sqsh" "$OUT/rootfs-a.hash" 'APPLIANCE_INIT_DONE' 160)
chk "slot A boot reached APPLIANCE_INIT_DONE in ${secs}s" "[ '$hit' = 1 ]"
chk "slot A: dm-verity verify OK + rootfs mounted" "grep -aq 'APPLIANCE: verity verify OK' '$OUT/serial-a.log' && grep -aq 'APPLIANCE: verity rootfs mounted (squashfs, read-only)' '$OUT/serial-a.log'"
chk "slot A: slot marker = a" "grep -q '^slot=a$' '$OUT/out-a/uki-slot.txt' && grep -q 'rootfs=squashfs dm-verity ro' '$OUT/out-a/uki-slot.txt'"
chk "slot A: appliance stack works (ping ok, 9 VMs, UI)" "[ \"\$(cat $OUT/out-a/uki-ping.txt 2>/dev/null)\" = 'ok' ] && [ \$(grep -c '^vm vm[0-8] running ' $OUT/out-a/uki-list.txt) = 9 ] && grep -q 'vms_with_frame=9/9' $OUT/out-a/uki-ui.log"

# --- slot B ---
read -r secs hit < <(boot_case b "$OUT/esp-b.img" "$OUT/rootfs-b.sqsh" "$OUT/rootfs-b.hash" 'APPLIANCE_INIT_DONE' 160)
chk "slot B boot reached APPLIANCE_INIT_DONE in ${secs}s" "[ '$hit' = 1 ]"
chk "slot B: dm-verity verify OK" "grep -aq 'APPLIANCE: verity verify OK' '$OUT/serial-b.log'"
chk "slot B: slot marker = b" "grep -q '^slot=b$' '$OUT/out-b/uki-slot.txt'"
chk "slot B: appliance stack works (ping ok, 9 VMs, UI)" "[ \"\$(cat $OUT/out-b/uki-ping.txt 2>/dev/null)\" = 'ok' ] && [ \$(grep -c '^vm vm[0-8] running ' $OUT/out-b/uki-list.txt) = 9 ] && grep -q 'vms_with_frame=9/9' $OUT/out-b/uki-ui.log"

# --- tampered rootfs (slot A hash, corrupted data block) ---
TAMPER="$OUT/rootfs-a-tampered.sqsh"
cp "$OUT/rootfs-a.sqsh" "$TAMPER"
python3 - "$TAMPER" <<'PY'
import sys
p = sys.argv[1]
with open(p, 'r+b') as f:
    f.seek(65536)
    f.write(b'TAMPERED')
PY
read -r secs hit < <(boot_case tamper "$OUT/esp.img" "$TAMPER" "$OUT/rootfs-a.hash" 'APPLIANCE_VERITY_FAIL' 100)
chk "tamper: verity failure detected in ${secs}s (APPLIANCE_VERITY_FAIL)" "[ '$hit' = 1 ]"
chk "tamper: serial reports verity verify FAILED" "grep -aq 'APPLIANCE: verity verify FAILED' '$OUT/serial-tamper.log'"
chk "tamper: appliance never reached /init (no APPLIANCE_INIT_DONE)" "! grep -aq 'APPLIANCE_INIT_DONE' '$OUT/serial-tamper.log' && ! grep -aq 'APPLIANCE: init start' '$OUT/serial-tamper.log'"
chk "tamper: no outputs written" "! [ -f '$OUT/out-tamper/uki-ping.txt' ]"
rm -f "$TAMPER"

if [ "$fail" != 0 ]; then echo "dm-verity test FAILED" >&2; exit 1; fi
echo "all dm-verity / A-B checks passed"
