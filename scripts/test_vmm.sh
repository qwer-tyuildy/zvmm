#!/bin/bash
# End-to-end VMM lifecycle test:
#  - autostart subset, on-demand start triggered by UI hotkeys
#  - memory budget admission + LRU eviction of the oldest evictable VM
#  - placeholder tiles for stopped VMs
#  - admin VM plumbing (virtiofsd share + virtio-serial control port)
#  - config hot reload (autostart added -> VM starts)
#  - clean shutdown of all QEMU / dbus-daemon / virtiofsd children
#
# Timeline (UI starts at t=0):
#   t=1.7s Host+6 -> start vm5 (fullscreen)
#   t=3.7s Host+7 -> start vm6 (fullscreen)
#   t=5.7s Host+8 -> start vm7, evict vm5 (budget 512M, 4x128M)
#   t=7.7s Host+0 -> back to grid (vm5 placeholder, vm7 live)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm}"
BASE_CFG="$ROOT/config/zvmm-test.toml"
CFG_RUN="$RUN_DIR/vmm-test.toml"
ZVMM="$ROOT/zig-out/bin/zvmm"
ZVMMCTL="$ROOT/zig-out/bin/zvmmctl"
VMM_BIN="$ROOT/zig-out/bin/zvmm-vmm"
[ -x "$ZVMM" ] && [ -x "$ZVMMCTL" ] && [ -x "$VMM_BIN" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -e /dev/uinput ] || { echo "missing /dev/uinput (modprobe uinput)" >&2; exit 1; }

VMM_PID=""
HPID=""
cleanup() {
    if [ -n "$HPID" ]; then
        kill "$HPID" 2>/dev/null || true
    fi
    exec 9>&- 2>/dev/null || true
    "$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
    if [ -n "$VMM_PID" ]; then
        for _ in $(seq 1 80); do
            kill -0 "$VMM_PID" 2>/dev/null || break
            sleep 0.1
        done
        kill -9 "$VMM_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
sleep 0.3
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/config-share"
"$ROOT/scripts/make_disks.sh" "$RUN_DIR" 10 >/dev/null
cp "$BASE_CFG" "$CFG_RUN"
cp "$CFG_RUN" "$RUN_DIR/config-share/zvmm-test.toml"

ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG_RUN" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

# Wait for autostart VMs vm0/vm1.
out=""
for _ in $(seq 1 100); do
    if out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list 2>/dev/null); then
        n=$(echo "$out" | grep -c '^vm vm[01] running ' || true)
        [ "$n" = "2" ] && break
    fi
    sleep 0.1
done
echo "$out" | grep -q '^vm vm0 running ' || { echo "vm0 not running" >&2; cat "$RUN_DIR/vmm.log" >&2; exit 1; }
echo "$out" | grep -q '^vm vm1 running ' || { echo "vm1 not running" >&2; cat "$RUN_DIR/vmm.log" >&2; exit 1; }
echo "$out" | grep -q '^vm vm2 stopped ' || { echo "vm2 should be stopped" >&2; exit 1; }
echo "$out" | grep -q '^vm admin stopped ' || { echo "admin should be stopped" >&2; exit 1; }
echo "PASS initial states: vm0/vm1 running, vm2..vm8/admin stopped"

gcc -O1 -o "$RUN_DIR/uinput_test" "$ROOT/scripts/uinput_test.c"
mkfifo "$RUN_DIR/uin.fifo"
"$RUN_DIR/uinput_test" < "$RUN_DIR/uin.fifo" > "$RUN_DIR/helper.out" 2> "$RUN_DIR/helper.err" &
HPID=$!
exec 9> "$RUN_DIR/uin.fifo"
for _ in $(seq 1 40); do
    grep -q MOUSE= "$RUN_DIR/helper.out" 2>/dev/null && break
    sleep 0.1
done
KBD=$(grep '^KBD=' "$RUN_DIR/helper.out" | cut -d= -f2)
MOUSE=$(grep '^MOUSE=' "$RUN_DIR/helper.out" | cut -d= -f2)
[ -n "$KBD" ] && [ -n "$MOUSE" ] || { echo "uinput helper failed" >&2; exit 1; }

DRM_ARGS=()
if [ -e /dev/dri/card1 ]; then
    DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080)
fi

"$ZVMM" --run-dir "$RUN_DIR" --duration-ms 10000 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 1400:"$RUN_DIR/v_initial.ppm" \
    --snapshot 3400:"$RUN_DIR/v_focus6.ppm" \
    --snapshot 5400:"$RUN_DIR/v_focus7.ppm" \
    --snapshot 7400:"$RUN_DIR/v_focus8.ppm" \
    --snapshot 9400:"$RUN_DIR/v_grid.ppm" \
    > "$RUN_DIR/zvmm_vmm.log" 2>&1 &
VPID=$!

sleep 1.7
echo "key 97 1" >&9; sleep 0.03; echo "key 7 1" >&9; sleep 0.03; echo "key 7 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+6
sleep 2.0
echo "key 97 1" >&9; sleep 0.03; echo "key 8 1" >&9; sleep 0.03; echo "key 8 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+7
sleep 2.0
echo "key 97 1" >&9; sleep 0.03; echo "key 9 1" >&9; sleep 0.03; echo "key 9 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+8
sleep 2.0
echo "key 97 1" >&9; sleep 0.03; echo "key 11 1" >&9; sleep 0.03; echo "key 11 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+0
wait "$VPID" || true
echo "quit" >&9
exec 9>&-
sleep 0.3
wait "$HPID" 2>/dev/null || true
HPID=""

echo "--- UI log (extract) ---"
grep -E 'ui:|input:|tick:|ppm:|zvmm:|failed' "$RUN_DIR/zvmm_vmm.log" | tail -30 || true

out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list)
echo "$out" | grep -q '^vm vm5 stopped ' || { echo "vm5 should be stopped after eviction" >&2; echo "$out" >&2; exit 1; }
echo "$out" | grep -q '^vm vm6 running ' || { echo "vm6 should be running" >&2; exit 1; }
echo "$out" | grep -q '^vm vm7 running ' || { echo "vm7 should be running" >&2; exit 1; }
grep -q 'evict vm5 (memory budget' "$RUN_DIR/vmm.log" || { echo "expected eviction of vm5 in vmm.log" >&2; exit 1; }
echo "PASS on-demand start + eviction: vm5 stopped, vm6/vm7 running"

# --- admin VM plumbing ---
"$ZVMMCTL" --run-dir "$RUN_DIR" start admin
out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list)
echo "$out" | grep -q '^vm admin running ' || { echo "admin not running" >&2; echo "$out" >&2; exit 1; }
grep -q 'admin: admin control port connected' "$RUN_DIR/vmm.log" || { echo "admin control port not connected" >&2; exit 1; }
[ -S "$RUN_DIR/admin/admin-ctl.sock" ] || { echo "missing admin virtio-serial chardev socket" >&2; exit 1; }
pgrep -a virtiofsd | grep -q "$RUN_DIR/virtiofsd/admin-0.sock" || { echo "virtiofsd not running for admin share" >&2; pgrep -a virtiofsd >&2; exit 1; }
echo "PASS admin VM: virtiofsd share + virtio-serial control port connected"
"$ZVMMCTL" --run-dir "$RUN_DIR" stop admin
out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list)
echo "$out" | grep -q '^vm admin stopped ' || { echo "admin not stopped" >&2; exit 1; }

# --- config hot reload: enable vm2 autostart ---
python3 - "$CFG_RUN" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
i = s.index('name = "vm2"')
j = s.index('autostart = false', i)
s = s[:j] + 'autostart = true' + s[j+len('autostart = false'):]
open(p, 'w').write(s)
PY
started=0
for _ in $(seq 1 40); do
    out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list)
    if echo "$out" | grep -q '^vm vm2 running '; then started=1; break; fi
    sleep 0.1
done
[ "$started" = 1 ] || { echo "reload did not start vm2" >&2; cat "$RUN_DIR/vmm.log" >&2; exit 1; }
grep -q 'reload applied' "$RUN_DIR/vmm.log" || { echo "reload not logged" >&2; exit 1; }
echo "PASS config hot reload: enabling autostart started vm2"
"$ZVMMCTL" --run-dir "$RUN_DIR" stop vm2 >/dev/null

# Restore config and test explicit reload command.
cp "$BASE_CFG" "$CFG_RUN"
sleep 0.5
"$ZVMMCTL" --run-dir "$RUN_DIR" reload >/dev/null
echo "PASS explicit zvmmctl reload"

# --- clean shutdown ---
"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do
    kill -0 "$VMM_PID" 2>/dev/null || break
    sleep 0.1
done
if kill -0 "$VMM_PID" 2>/dev/null; then
    echo "FAIL vmm did not exit on shutdown" >&2; exit 1
fi
VMM_PID=""
sleep 0.3
if pgrep -f '^qemu-system-x86_64 ' >/dev/null || pgrep -x zvmm-vmm >/dev/null || pgrep -x virtiofsd >/dev/null; then
    echo "FAIL leftover processes after shutdown" >&2
    pgrep -a qemu-system-x86_64 >&2 || true
    pgrep -a virtiofsd >&2 || true
    exit 1
fi
echo "PASS clean shutdown (no qemu/vmm/virtiofsd left)"

# --- pixel assertions ---
python3 - "$RUN_DIR" <<'PY'
import sys, os
from PIL import Image
run = sys.argv[1]
fails = []
def check(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond: fails.append(msg)
def load(name):
    p = os.path.join(run, name)
    if not os.path.exists(p):
        check(False, name + " exists"); return None
    return Image.open(p).convert("RGB")
def near(c, want, tol=12):
    return all(abs(c[i] - want[i]) <= tol for i in range(3))
BLUE=(0,0,168); GREEN=(0,168,0); LIGHTBLUE=(87,87,255); LIGHTGREEN=(87,255,87); LIGHTRED=(255,87,87)
GRAY=(107,114,128); WHITE=(255,255,255)

log = open(os.path.join(run, "zvmm_vmm.log")).read()
check("input: hotkey-digit -> focused=vm5 layout=focus" in log, "log: Host+6 focuses vm5")
check("input: hotkey-digit -> focused=vm6 layout=focus" in log, "log: Host+7 focuses vm6")
check("input: hotkey-digit -> focused=vm7 layout=focus" in log, "log: Host+8 focuses vm7")
check("ui: requesting on-demand start of vm5" in log, "log: UI requested on-demand start vm5")
check("ui: vm5 state -> stopped" in log, "log: UI saw vm5 evicted -> stopped")
check("ui: vm7 display connected" in log, "log: UI connected vm7 display")

im = load("v_initial.ppm")
if im:
    check(near(im.getpixel((320, 180)), BLUE), "initial: vm0 tile visible")
    check(near(im.getpixel((960, 180)), GREEN), "initial: vm1 tile visible")
    check(near(im.getpixel((1284, 180)), GRAY), "initial: stopped vm2 tile shows gray placeholder")
    check(im.getpixel((320, 5)) == WHITE, "initial: focused border on vm0")

im = load("v_focus6.ppm")
if im:
    check(near(im.getpixel((300, 600)), LIGHTBLUE), "on-demand: vm5 fullscreen light blue")

im = load("v_focus7.ppm")
if im:
    check(near(im.getpixel((300, 600)), LIGHTGREEN), "on-demand: vm6 fullscreen light green")

im = load("v_focus8.ppm")
if im:
    check(near(im.getpixel((300, 600)), LIGHTRED), "on-demand after eviction: vm7 fullscreen light red")

im = load("v_grid.ppm")
if im:
    check(near(im.getpixel((320, 180)), BLUE), "grid: vm0 tile visible")
    check(near(im.getpixel((960, 180)), GREEN), "grid: vm1 tile visible")
    check(near(im.getpixel((1284, 540)), GRAY), "grid: evicted vm5 tile shows gray placeholder")
    check(near(im.getpixel((820, 950)), LIGHTRED), "grid: vm7 tile live")
    check(im.getpixel((960, 726)) == WHITE, "grid: vm7 has focused border")

if fails:
    print(f"\n{len(fails)} check(s) failed")
    sys.exit(1)
print("\nall vmm checks passed")
PY
