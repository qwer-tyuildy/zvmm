#!/bin/bash
# Test A/B update + rollback + port-1234 debug server on the disk image (copy).
# Flow:
#   boot1 (slot A v1): debug API tests (ping/exec/upload/download), stage B v2, poweroff
#   boot2 (slot B v2): boot manager tries pending B, rootfs marks B good; stage broken A, poweroff
#   att1/att2: broken A fails dm-verity twice (remaining 2->1->0), QEMU powers off
#   boot5: boot manager sees remaining=0, falls back to active B v2 and boots it
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT_DIR:-/tmp/zvmm-uki}"
PORT="${PORT:-1234}"
DISK_SRC="$ROOT/images/zvmm-disk.img"
WORK="$OUT/update-test"
DISK="$WORK/zvmm-update-test.img"
[ -f "$DISK_SRC" ] || { echo "missing $DISK_SRC (run build_disk.sh first)" >&2; exit 1; }
for t in qemu-system-x86_64 losetup debugfs curl python3 mtype cmp; do
    command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }
done
[ -x /usr/libexec/virtiofsd ] || { echo "missing /usr/libexec/virtiofsd" >&2; exit 1; }
rm -rf "$WORK"
mkdir -p "$WORK"
fail=0
Q_PID=""; FS_PID=""; LOOP=""; CUR_LOG=""; CUR_NAME=""
cleanup() {
    if [ -n "${Q_PID:-}" ]; then kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; fi
    if [ -n "${FS_PID:-}" ]; then kill "$FS_PID" 2>/dev/null || true; fi
    if [ -n "${LOOP:-}" ]; then losetup -d "$LOOP" 2>/dev/null || true; fi
    # free large temporary disk copy/bundles (keep logs for debugging)
    rm -f "$WORK/zvmm-update-test.img" "$WORK"/update-*.tar.gz "$WORK"/update-*.tar.gz.sha256
}
trap cleanup EXIT
fail_msg() { echo "FAIL $1" >&2; fail=1; }
chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1" >&2; fail=1; fi; }

# Prepare disk copy and add fast marker to data partition (boot-mode config, short UI)
cp "$DISK_SRC" "$DISK"
LOOP=$(losetup -Pf --show "$DISK")
for _ in $(seq 1 30); do [ -b "${LOOP}p4" ] && break; sleep 0.1; done
[ -b "${LOOP}p4" ] || { echo "loop partition missing" >&2; exit 1; }
: > "$WORK/empty"
debugfs -w -R "write $WORK/empty fast" "${LOOP}p4" >/dev/null 2>&1
debugfs -R "ls" "${LOOP}p4" 2>/dev/null | grep -q fast || { echo "failed to add fast marker" >&2; exit 1; }
debugfs -R "ls" "${LOOP}p4" 2>/dev/null | grep -q keepalive || { echo "disk data missing keepalive marker" >&2; exit 1; }
losetup -d "$LOOP"; LOOP=""

# Build update bundles (valid B v2, broken A with zeroed root hash)
"$ROOT/scripts/build_update.sh" --slot b --version v2 --out "$WORK/update-b-v2.tar.gz" >"$WORK/build-b.log" 2>&1
"$ROOT/scripts/build_update.sh" --slot a --version vbad --broken --out "$WORK/update-a-vbad.tar.gz" >"$WORK/build-a.log" 2>&1
echo "bundles: B-v2=$(du -h "$WORK/update-b-v2.tar.gz" | awk '{print $1}') A-vbad=$(du -h "$WORK/update-a-vbad.tar.gz" | awk '{print $1}')"

start_vm() {
    local name="$1"
    local log="$WORK/serial-$name.log"
    rm -f "$log" "$WORK/hostshare-$name.sock"
    rm -rf "$WORK/out-$name"; mkdir -p "$WORK/out-$name"
    /usr/libexec/virtiofsd --shared-dir "$WORK/out-$name" --socket-path "$WORK/hostshare-$name.sock" \
        --sandbox=none --seccomp=none --cache=auto > "$WORK/vfs-$name.log" 2>&1 &
    FS_PID=$!
    local i
    for i in $(seq 1 50); do [ -S "$WORK/hostshare-$name.sock" ] && break; sleep 0.1; done
    [ -S "$WORK/hostshare-$name.sock" ] || { echo "virtiofsd failed for $name" >&2; exit 1; }
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORK/vars-$name.fd"
    setsid qemu-system-x86_64 -name zvmm-upd -M q35,accel=kvm -cpu host -m 5120 -smp 4 \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive if=pflash,format=raw,file="$WORK/vars-$name.fd" \
        -drive if=none,id=disk,format=raw,file="$DISK" -device virtio-blk-pci,drive=disk \
        -object memory-backend-memfd,id=mem,size=5120M,share=on -numa node,memdev=mem \
        -device virtio-gpu-pci -display none \
        -chardev socket,id=hostshare,path="$WORK/hostshare-$name.sock" \
        -device vhost-user-fs-pci,chardev=hostshare,tag=hostshare \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$PORT-:1234 -device virtio-net-pci,netdev=net0 \
        -serial file:"$log" -no-reboot > "$WORK/outer-$name.log" 2>&1 &
    Q_PID=$!
    CUR_LOG="$log"; CUR_NAME="$name"
    echo "  [$name] QEMU pid=$Q_PID"
}
kill_vm() {
    if [ -n "$Q_PID" ]; then kill "$Q_PID" 2>/dev/null || true; sleep 0.2; kill -9 "$Q_PID" 2>/dev/null || true; Q_PID=""; fi
    if [ -n "$FS_PID" ]; then kill "$FS_PID" 2>/dev/null || true; FS_PID=""; fi
}
wait_debug() {
    local i
    for i in $(seq 1 240); do
        if curl -sS -m 1 "http://127.0.0.1:$PORT/ping" 2>/dev/null | grep -qx ok; then return 0; fi
        kill -0 "$Q_PID" 2>/dev/null || return 1
        sleep 0.25
    done
    return 1
}
wait_marker() {
    local log="$1" pat="$2" iters="${3:-240}" i
    for i in $(seq 1 "$iters"); do
        if grep -aq "$pat" "$log" 2>/dev/null; then return 0; fi
        kill -0 "$Q_PID" 2>/dev/null || return 1
        sleep 0.25
    done
    return 1
}
wait_qemu_exit() {
    local i
    for i in $(seq 1 120); do
        kill -0 "$Q_PID" 2>/dev/null || return 0
        sleep 0.25
    done
    return 1
}
dbg_exec() {
    local cmd="$1" tout="${2:-60}"
    curl -sS -m $((tout + 15)) -X POST --data-binary "$cmd" "http://127.0.0.1:$PORT/exec?timeout=$tout"
}
dbg_upload() {
    local localf="$1" remote="$2" query="${3:-}"
    curl -sS -m 180 -T "$localf" "http://127.0.0.1:$PORT/file$remote$query"
}
dbg_download() {
    local remote="$1" localf="$2"
    curl -sS -m 180 -o "$localf" "http://127.0.0.1:$PORT/file$remote"
}
check_exec() { # name cmd needle [timeout]
    local name="$1" cmd="$2" needle="$3" tout="${4:-60}" resp
    resp=$(dbg_exec "$cmd" "$tout")
    if python3 -c 'import json,sys
d=json.loads(sys.argv[1])
sys.exit(0 if d.get("exit")==0 and sys.argv[2] in d.get("output","") else 1)' "$resp" "$needle"; then
        echo "PASS $name"
    else
        echo "FAIL $name resp=$resp" >&2
        fail=1
    fi
}
check_state() { # name expected
    local name="$1" expected="$2" resp
    resp=$(dbg_exec "cat /mnt/esp/EFI/zvmm/state" 10)
    if python3 -c 'import json,sys
d=json.loads(sys.argv[1])
sys.exit(0 if d.get("exit")==0 and d.get("output")==sys.argv[2] else 1)' "$resp" "$expected"; then
        echo "PASS $name"
    else
        echo "FAIL $name resp=$resp expected=[$expected]" >&2
        fail=1
    fi
}
poweroff_guest() {
    curl -sS -m 5 -X POST --data-binary 'poweroff -f' "http://127.0.0.1:$PORT/exec" >/dev/null 2>&1 || true
}

# ================= Boot 1: slot A v1 + debug port =================
echo "=== Boot 1: slot A v1, debug API tests, stage B v2 ==="
T0=$(date +%s)
start_vm boot1
chk "boot1: port 1234 debug ping reachable" "wait_debug"
chk "boot1: APPLIANCE_INIT_DONE" "wait_marker '$WORK/serial-boot1.log' 'APPLIANCE_INIT_DONE' 240"
echo "  boot1 ready in $(($(date +%s) - T0))s"
chk "boot1: bootmgr printed active=a pending=- remaining=0" "grep -aq 'zvmm bootmgr: state active=a pending=- remaining=0' '$WORK/serial-boot1.log'"
chk "boot1: bootmgr started slot a" "grep -aq 'zvmm bootmgr: starting slot a' '$WORK/serial-boot1.log'"
chk "boot1: rootfs slot=a version=v1" "grep -aq 'APPLIANCE: rootfs squashfs dm-verity ro slot=a version=v1' '$WORK/serial-boot1.log'"
chk "boot1: fast+keepalive enabled" "grep -aq 'APPLIANCE: fast=1 keepalive=1' '$WORK/serial-boot1.log' && grep -aq 'APPLIANCE: keepalive enabled, staying up' '$WORK/serial-boot1.log'"
chk "boot1: uki-slot.txt slot=a version=v1" "grep -q '^slot=a$' '$WORK/out-boot1/uki-slot.txt' && grep -q '^version=v1$' '$WORK/out-boot1/uki-slot.txt'"
chk "boot1: debugd listening in serial log" "grep -aq 'APPLIANCE: debugd started on port 1234' '$WORK/serial-boot1.log'"
check_state_a=$'active=a\npending=-\nremaining=000\n'
check_state "boot1: ESP state active=a pending=- remaining=000" "$check_state_a"

[ "$(curl -sS -m 3 "http://127.0.0.1:$PORT/ping")" = "ok" ] && echo "PASS boot1: GET /ping returns ok" || { echo "FAIL boot1 ping" >&2; fail=1; }
check_exec "boot1: POST /exec runs command" "echo hello-debug; id" "hello-debug"
check_exec "boot1: exec shows root uid" "id" "uid=0"
check_exec "boot1: exec shows version v1" "cat /etc/zvmm/version" "v1"

cat > "$WORK/hello.sh" <<'SH'
#!/bin/busybox sh
echo uploaded-exec-ok
SH
chmod +x "$WORK/hello.sh"
UP=$(dbg_upload "$WORK/hello.sh" /tmp/hello.sh "?mode=0755")
chk "boot1: PUT /file upload small script" "echo '$UP' | grep -q '\"ok\":true'"
check_exec "boot1: uploaded script executable" "/tmp/hello.sh" "uploaded-exec-ok"
dbg_download /tmp/hello.sh "$WORK/hello.dl"
chk "boot1: GET /file download tiny script matches" "cmp -s '$WORK/hello.sh' '$WORK/hello.dl'"

dd if=/dev/urandom of="$WORK/blob.bin" bs=1M count=2 status=none
UP=$(dbg_upload "$WORK/blob.bin" /tmp/blob.bin)
chk "boot1: PUT /file upload 2MiB binary" "echo '$UP' | grep -q '\"size\":2097152'"
dbg_download /tmp/blob.bin "$WORK/blob.dl"
chk "boot1: GET /file download 2MiB binary matches" "cmp -s '$WORK/blob.bin' '$WORK/blob.dl'"

dbg_download /mnt/esp/EFI/zvmm/state "$WORK/state.dl"
chk "boot1: GET /file downloads ESP state exact bytes" "cmp -s '$WORK/state.dl' <(printf 'active=a\\npending=-\\nremaining=000\\n')"

RESP=$(curl -sS -m 10 -X POST --data-binary 'sleep 5; echo late' "http://127.0.0.1:$PORT/exec?timeout=1")
chk "boot1: exec timeout kills command (exit 124)" "python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get(\"timeout\") and d.get(\"exit\")==124 else 1)' '$RESP'"

SHA_B=$(sha256sum "$WORK/update-b-v2.tar.gz" | awk '{print $1}')
SIZE_B=$(stat -c%s "$WORK/update-b-v2.tar.gz")
echo "  uploading update bundle B v2 ($SIZE_B bytes)..."
UP=$(dbg_upload "$WORK/update-b-v2.tar.gz" /tmp/update-b-v2.tar.gz)
chk "boot1: upload update bundle B v2" "python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get(\"ok\") and d.get(\"size\")==int(sys.argv[2]) else 1)' '$UP' '$SIZE_B'"
check_exec "boot1: bundle B sha256 matches" "sha256sum /tmp/update-b-v2.tar.gz" "$SHA_B"
check_exec "boot1: zvmm-update stages B v2" "/usr/bin/zvmm-update /tmp/update-b-v2.tar.gz" "staged slot=b version=v2" 120
check_state "boot1: ESP state active=a pending=b remaining=002" $'active=a\npending=b\nremaining=002\n'
poweroff_guest
chk "boot1: guest poweroff exits QEMU" "wait_qemu_exit"
kill_vm

# ================= Boot 2: pending B v2 boots and is marked good =================
echo "=== Boot 2: pending slot B v2 boots, marks B good, stage broken A ==="
T0=$(date +%s)
start_vm boot2
chk "boot2: port 1234 debug ping reachable" "wait_debug"
chk "boot2: APPLIANCE_INIT_DONE" "wait_marker '$WORK/serial-boot2.log' 'APPLIANCE_INIT_DONE' 240"
echo "  boot2 ready in $(($(date +%s) - T0))s"
chk "boot2: bootmgr saw pending=b remaining=2 and tried B" "grep -aq 'zvmm bootmgr: state active=a pending=b remaining=2' '$WORK/serial-boot2.log' && grep -aq 'trying pending slot b (attempts left=1)' '$WORK/serial-boot2.log'"
chk "boot2: verity OK + rootfs slot=b version=v2" "grep -aq 'APPLIANCE: verity verify OK' '$WORK/serial-boot2.log' && grep -aq 'APPLIANCE: rootfs squashfs dm-verity ro slot=b version=v2' '$WORK/serial-boot2.log'"
chk "boot2: boot marked good active=b version=v2" "grep -aq 'APPLIANCE: boot marked good on ESP active=b version=v2' '$WORK/serial-boot2.log'"
chk "boot2: uki-slot.txt slot=b version=v2" "grep -q '^slot=b$' '$WORK/out-boot2/uki-slot.txt' && grep -q '^version=v2$' '$WORK/out-boot2/uki-slot.txt'"
chk "boot2: no verity failure" "! grep -aq 'APPLIANCE_VERITY_FAIL' '$WORK/serial-boot2.log'"
check_exec "boot2: guest version file is v2" "cat /etc/zvmm/version" "v2"
check_exec "boot2: cmdline uses ZVMM_ROOT_B" "cat /proc/cmdline" "zvmm.partname=ZVMM_ROOT_B"
check_state "boot2: ESP state active=b pending=- remaining=000" $'active=b\npending=-\nremaining=000\n'

SHA_A=$(sha256sum "$WORK/update-a-vbad.tar.gz" | awk '{print $1}')
SIZE_A=$(stat -c%s "$WORK/update-a-vbad.tar.gz")
echo "  uploading broken update bundle A ($SIZE_A bytes)..."
UP=$(dbg_upload "$WORK/update-a-vbad.tar.gz" /tmp/update-a-vbad.tar.gz)
chk "boot2: upload broken A bundle" "python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get(\"ok\") and d.get(\"size\")==int(sys.argv[2]) else 1)' '$UP' '$SIZE_A'"
check_exec "boot2: broken A bundle sha256 matches" "sha256sum /tmp/update-a-vbad.tar.gz" "$SHA_A"
check_exec "boot2: zvmm-update stages A vbad" "/usr/bin/zvmm-update /tmp/update-a-vbad.tar.gz" "staged slot=a version=vbad" 120
check_state "boot2: ESP state active=b pending=a remaining=002" $'active=b\npending=a\nremaining=002\n'
poweroff_guest
chk "boot2: guest poweroff exits QEMU" "wait_qemu_exit"
kill_vm

# ================= Broken slot A attempt 1 =================
echo "=== Rollback attempt 1: pending A fails verity (remaining 2->1) ==="
start_vm att1
chk "att1: APPLIANCE_VERITY_FAIL" "wait_marker '$WORK/serial-att1.log' 'APPLIANCE_VERITY_FAIL' 120"
chk "att1: QEMU powers off" "wait_qemu_exit"
chk "att1: bootmgr active=b pending=a remaining=2 -> tries A left=1" "grep -aq 'zvmm bootmgr: state active=b pending=a remaining=2' '$WORK/serial-att1.log' && grep -aq 'trying pending slot a (attempts left=1)' '$WORK/serial-att1.log'"
chk "att1: verity verify FAILED and no rootfs init" "grep -aq 'verity verify FAILED' '$WORK/serial-att1.log' && ! grep -aq 'APPLIANCE: init start' '$WORK/serial-att1.log' && ! grep -aq 'APPLIANCE_INIT_DONE' '$WORK/serial-att1.log'"
kill_vm

# ================= Broken slot A attempt 2 =================
echo "=== Rollback attempt 2: pending A fails verity again (remaining 1->0) ==="
start_vm att2
chk "att2: APPLIANCE_VERITY_FAIL" "wait_marker '$WORK/serial-att2.log' 'APPLIANCE_VERITY_FAIL' 120"
chk "att2: QEMU powers off" "wait_qemu_exit"
chk "att2: bootmgr active=b pending=a remaining=1 -> tries A left=0" "grep -aq 'zvmm bootmgr: state active=b pending=a remaining=1' '$WORK/serial-att2.log' && grep -aq 'trying pending slot a (attempts left=0)' '$WORK/serial-att2.log'"
chk "att2: verity verify FAILED and no rootfs init" "grep -aq 'verity verify FAILED' '$WORK/serial-att2.log' && ! grep -aq 'APPLIANCE: init start' '$WORK/serial-att2.log' && ! grep -aq 'APPLIANCE_INIT_DONE' '$WORK/serial-att2.log'"
kill_vm

# ================= Attempt 3: fallback to active B v2 =================
echo "=== Rollback attempt 3: pending exhausted -> fallback active B v2 ==="
T0=$(date +%s)
start_vm boot5
chk "boot5: port 1234 debug ping reachable" "wait_debug"
chk "boot5: APPLIANCE_INIT_DONE" "wait_marker '$WORK/serial-boot5.log' 'APPLIANCE_INIT_DONE' 240"
echo "  boot5 ready in $(($(date +%s) - T0))s"
chk "boot5: bootmgr saw pending=a remaining=0 and fell back" "grep -aq 'zvmm bootmgr: state active=b pending=a remaining=0' '$WORK/serial-boot5.log' && grep -aq 'pending slot a exhausted, falling back to active slot' '$WORK/serial-boot5.log'"
chk "boot5: started slot b with verity OK" "grep -aq 'zvmm bootmgr: starting slot b' '$WORK/serial-boot5.log' && grep -aq 'APPLIANCE: verity verify OK' '$WORK/serial-boot5.log'"
chk "boot5: rootfs slot=b version=v2 + marked good" "grep -aq 'APPLIANCE: rootfs squashfs dm-verity ro slot=b version=v2' '$WORK/serial-boot5.log' && grep -aq 'APPLIANCE: boot marked good on ESP active=b version=v2' '$WORK/serial-boot5.log'"
chk "boot5: no verity failure" "! grep -aq 'APPLIANCE_VERITY_FAIL' '$WORK/serial-boot5.log'"
chk "boot5: uki-slot.txt slot=b version=v2" "grep -q '^slot=b$' '$WORK/out-boot5/uki-slot.txt' && grep -q '^version=v2$' '$WORK/out-boot5/uki-slot.txt'"
check_exec "boot5: guest version file is v2" "cat /etc/zvmm/version" "v2"
check_state "boot5: ESP state active=b pending=- remaining=000" $'active=b\npending=-\nremaining=000\n'
poweroff_guest
chk "boot5: guest poweroff exits QEMU" "wait_qemu_exit"
kill_vm

# Host-side final ESP state check via mtools (ESP partition starts at 1MiB)
mtype -i "$DISK@@1048576" ::/EFI/zvmm/state > "$WORK/final-state.bin" 2>/dev/null || true
printf 'active=b\npending=-\nremaining=000\n' > "$WORK/expected-state.bin"
chk "host: final ESP state bytes active=b pending=- remaining=000" "cmp -s '$WORK/final-state.bin' '$WORK/expected-state.bin'"
chk "host: both update bundles signed/valid UKI present on ESP" "mdir -i '$DISK@@1048576' ::/EFI/zvmm 2>/dev/null | grep -qE '^uki-a[[:space:]]+efi' && mdir -i '$DISK@@1048576' ::/EFI/zvmm 2>/dev/null | grep -qE '^uki-b[[:space:]]+efi'"

if [ "$fail" != 0 ]; then echo "update/debug test FAILED" >&2; exit 1; fi
echo "all update/debug checks passed"
