#!/bin/bash
# Test the global shared directory (virtiofs tag "share") across all Alpine guests:
#  - every guest cloud-init mounts /mnt/share and writes hello-<hostname>.txt
#  - host writes a file readable by vm1, vm5 and admin
#  - vm1 writes a file visible to host, vm5 and admin (cross-VM file sharing)
#  - admin VM (+ its virtiofs config share / control port) still works
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="/tmp/zvmm"
SHARE_DIR="$RUN_DIR/share"
CFG="$ROOT/config/zvmm-alpine.toml"
ZVMMCTL="$ROOT/zig-out/bin/zvmmctl"
VMM_BIN="$ROOT/zig-out/bin/zvmm-vmm"
BASE="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"
[ -x "$ZVMMCTL" ] && [ -x "$VMM_BIN" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -f "$BASE" ] || "$ROOT/scripts/prepare_alpine_base.sh"

VMM_PID=""
cleanup() {
    "$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
    if [ -n "$VMM_PID" ]; then
        for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$VMM_PID" 2>/dev/null || true
    fi
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/bus/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/virtiofsd/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -o IdentitiesOnly=yes -o LogLevel=ERROR)
KEY="$RUN_DIR/ssh/id_ed25519"
ssh_ok() { local port="$1" host="$2"; shift 2; ssh -i "$KEY" "${SSH_OPTS[@]}" -p "$port" "root@$host" "$@"; }

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
sleep 0.3
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/config-share" "$RUN_DIR/ssh"
ssh-keygen -t ed25519 -N "" -f "$KEY" -q
export ROOT_PASSWORD="${ROOT_PASSWORD:-$(openssl rand -hex 6)}"
"$ROOT/scripts/make_alpine_vms.sh" "$RUN_DIR" 9 >/dev/null
cp "$CFG" "$RUN_DIR/config-share/"
cp "$ROOT/zig-out/bin/zvmmctl" "$RUN_DIR/config-share/zvmmctl"
chmod +x "$RUN_DIR/config-share/zvmmctl"

ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

# Wait until all 9 business guests wrote their hello file into the shared dir.
all_written=0
for _ in $(seq 1 120); do
    n=0
    for i in $(seq 0 8); do
        [ -f "$SHARE_DIR/hello-alpine-vm$i.txt" ] && n=$((n+1))
    done
    if [ "$n" = 9 ]; then all_written=1; break; fi
    sleep 0.25
done
if [ "$all_written" != 1 ]; then
    echo "FAIL only $n/9 guests wrote hello files to $SHARE_DIR" >&2
    ls -la "$SHARE_DIR" >&2 || true
    tail -20 "$RUN_DIR/vmm.log" >&2
    exit 1
fi
for i in $(seq 0 8); do
    grep -q "hello from alpine-vm$i" "$SHARE_DIR/hello-alpine-vm$i.txt" || { echo "FAIL hello content vm$i" >&2; cat "$SHARE_DIR/hello-alpine-vm$i.txt" >&2; exit 1; }
done
echo "PASS all 9 Alpine guests mounted /mnt/share (virtiofs tag share) and wrote hello files to host $SHARE_DIR"

# Verify mount type inside a guest.
mnt=$(ssh_ok 2202 127.0.0.1 'awk "\$2==\"/mnt/share\"{print \$3}" /proc/mounts' || true)
[ "$mnt" = "virtiofs" ] || { echo "FAIL /mnt/share is not virtiofs in vm1 (got: $mnt)" >&2; exit 1; }
echo "PASS guest vm1 sees /mnt/share as virtiofs"

# Host -> guests (vm1 and vm5, with a small retry in case of attribute cache)
echo "host-to-guests" > "$SHARE_DIR/from-host.txt"
read_from_guest() { # port expected_file
    local port="$1" file="$2" out=""
    for _ in $(seq 1 10); do
        out=$(ssh_ok "$port" 127.0.0.1 "cat /mnt/share/$file" 2>/dev/null || true)
        [ "$out" = "host-to-guests" ] && { echo "$out"; return 0; }
        sleep 0.5
    done
    return 1
}
[ "$(read_from_guest 2202 from-host.txt || true)" = "host-to-guests" ] || { echo "FAIL vm1 cannot read host file" >&2; exit 1; }
[ "$(read_from_guest 2206 from-host.txt || true)" = "host-to-guests" ] || { echo "FAIL vm5 cannot read host file" >&2; exit 1; }
echo "PASS host->guest sharing: vm1 and vm5 read /mnt/share/from-host.txt"

# Cross-VM: vm1 writes, host + vm5 read
ssh_ok 2202 127.0.0.1 'echo shared-by-vm1 > /mnt/share/from-vm1.txt'
for _ in $(seq 1 10); do [ -f "$SHARE_DIR/from-vm1.txt" ] && break; sleep 0.2; done
grep -q '^shared-by-vm1$' "$SHARE_DIR/from-vm1.txt" || { echo "FAIL host cannot see vm1 file" >&2; exit 1; }
out5=""
for _ in $(seq 1 10); do
    out5=$(ssh_ok 2206 127.0.0.1 'cat /mnt/share/from-vm1.txt' 2>/dev/null || true)
    [ "$out5" = "shared-by-vm1" ] && break
    sleep 0.5
done
[ "$out5" = "shared-by-vm1" ] || { echo "FAIL vm5 cannot read vm1 file (got: $out5)" >&2; exit 1; }
echo "PASS cross-VM sharing: file written by vm1 visible on host and in vm5"

# Admin VM: shares still work (config share, control port, and /mnt/share)
"$ZVMMCTL" --run-dir "$RUN_DIR" start admin >/dev/null
adm=0
for _ in $(seq 1 80); do [ -f "$RUN_DIR/config-share/admin-ctl-ok.txt" ] && adm=1 && break; sleep 0.25; done
[ "$adm" = 1 ] || { echo "FAIL admin cloud-init test" >&2; exit 1; }
[ -f "$SHARE_DIR/hello-alpine-admin.txt" ] || { echo "FAIL admin did not write hello file to shared dir" >&2; exit 1; }
[ "$(read_from_guest 2210 from-host.txt || true)" = "host-to-guests" ] || { echo "FAIL admin cannot read host share file" >&2; exit 1; }
ssh_ok 2210 127.0.0.1 'echo shared-by-admin > /mnt/share/from-admin.txt'
for _ in $(seq 1 10); do [ -f "$SHARE_DIR/from-admin.txt" ] && break; sleep 0.2; done
grep -q '^shared-by-admin$' "$SHARE_DIR/from-admin.txt" || { echo "FAIL host cannot see admin file" >&2; exit 1; }
grep -q '^ping_reply=ok$' "$RUN_DIR/config-share/admin-ping.txt" || { echo "FAIL admin control ping" >&2; exit 1; }
echo "PASS admin VM: /mnt/share mount + host/admin file exchange + control port still OK"
"$ZVMMCTL" --run-dir "$RUN_DIR" stop admin >/dev/null

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$VMM_PID" 2>/dev/null && { echo "FAIL vmm did not exit" >&2; exit 1; }
VMM_PID=""
sleep 0.3
if pgrep -x zvmm-vmm >/dev/null || pgrep -x virtiofsd >/dev/null || pgrep -f '^qemu-system-x86_64 ' >/dev/null; then
    echo "FAIL leftover processes after shutdown" >&2; exit 1
fi
echo "PASS clean shutdown"
echo "all share checks passed"
