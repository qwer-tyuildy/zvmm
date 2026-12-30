#!/bin/bash
# Real Linux guest test using the Alpine 3.25 cloud image:
#  - 9 Alpine VMs (virtio-gpu 2D + virtio-blk + cloud-init NoCloud seeds) in 3x3 grid
#  - UI keyboard injection into vm0: log in as root on the virtual console and run
#    `touch /mnt/config/ok` (observed through the virtiofs config share on the host)
#  - Host+1 switches to fullscreen vm0 (screenshot with login session)
#  - admin VM (10th): cloud-init mounts virtiofs share and talks to the
#    virtio-serial control port (ping + list), verified via files on the host
#  - stop/start on-demand of a real Alpine VM (vm8) and clean shutdown
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm}"
CFG="$ROOT/config/zvmm-alpine.toml"
ZVMM="$ROOT/zig-out/bin/zvmm"
ZVMMCTL="$ROOT/zig-out/bin/zvmmctl"
VMM_BIN="$ROOT/zig-out/bin/zvmm-vmm"
[ -x "$ZVMM" ] && [ -x "$ZVMMCTL" ] && [ -x "$VMM_BIN" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -e /dev/uinput ] || { echo "missing /dev/uinput (modprobe uinput)" >&2; exit 1; }
[ -f "$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2" ] || "$ROOT/scripts/prepare_alpine_base.sh"

VMM_PID=""
UI_PID=""
HPID=""
cleanup() {
    if [ -n "$HPID" ]; then kill "$HPID" 2>/dev/null || true; fi
    if [ -n "$UI_PID" ]; then kill "$UI_PID" 2>/dev/null || true; fi
    exec 9>&- 2>/dev/null || true
    "$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
    if [ -n "$VMM_PID" ]; then
        for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$VMM_PID" 2>/dev/null || true
    fi
    # safety net for orphaned children of a killed VMM
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/bus/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/virtiofsd/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
sleep 0.3
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/config-share"
export ROOT_PASSWORD="${ROOT_PASSWORD:-$(openssl rand -hex 6)}"
"$ROOT/scripts/make_alpine_vms.sh" "$RUN_DIR" 9 >/dev/null
cp "$CFG" "$RUN_DIR/config-share/"
cp "$ROOT/zig-out/bin/zvmmctl" "$RUN_DIR/config-share/zvmmctl"
chmod +x "$RUN_DIR/config-share/zvmmctl"

ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

# Wait for all 9 Alpine guests to reach a login prompt and for vm0's cloud-init
# to mount the virtiofs config share.
ready=0
for _ in $(seq 1 120); do
    n=0
    for i in $(seq 0 8); do
        f="$RUN_DIR/logs/vm$i-serial.log"
        if [ -f "$f" ] && grep -aq 'login:' "$f"; then n=$((n+1)); fi
    done
    if [ "$n" = 9 ] && [ -f "$RUN_DIR/config-share/vm0-ready" ]; then ready=1; break; fi
    sleep 0.5
done
[ "$ready" = 1 ] || { echo "FAIL Alpine VMs did not all reach login (n=$n)" >&2; tail -20 "$RUN_DIR/vmm.log" >&2; exit 1; }
echo "PASS 9 Alpine VMs booted to login prompts (cloud-init + virtiofs ready)"

gcc -O1 -o "$RUN_DIR/uinput_test" "$ROOT/scripts/uinput_test.c"
mkfifo "$RUN_DIR/uin.fifo"
"$RUN_DIR/uinput_test" < "$RUN_DIR/uin.fifo" > "$RUN_DIR/helper.out" 2> "$RUN_DIR/helper.err" &
HPID=$!
exec 9> "$RUN_DIR/uin.fifo"
for _ in $(seq 1 40); do grep -q MOUSE= "$RUN_DIR/helper.out" 2>/dev/null && break; sleep 0.1; done
KBD=$(grep '^KBD=' "$RUN_DIR/helper.out" | cut -d= -f2)
MOUSE=$(grep '^MOUSE=' "$RUN_DIR/helper.out" | cut -d= -f2)
[ -n "$KBD" ] && [ -n "$MOUSE" ] || { echo "FAIL uinput helper" >&2; exit 1; }

DRM_ARGS=()
if [ -e /dev/dri/card1 ]; then DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080); fi

"$ZVMM" --run-dir "$RUN_DIR" --duration-ms 10000 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 2200:"$RUN_DIR/a_grid.ppm" \
    --snapshot 9200:"$RUN_DIR/a_fullscreen.ppm" \
    > "$RUN_DIR/zvmm_alpine.log" 2>&1 &
UI_PID=$!

sleep 2.6
# log in on vm0's virtual console and run a command observable on the host share
printf 'type root\n' >&9; sleep 0.05; printf 'key 28 1\n' >&9; sleep 0.03; printf 'key 28 0\n' >&9
sleep 0.9
printf 'type %s\n' "$ROOT_PASSWORD" >&9; sleep 0.05; printf 'key 28 1\n' >&9; sleep 0.03; printf 'key 28 0\n' >&9
sleep 1.8
printf 'type touch /mnt/config/ok\n' >&9; sleep 0.05; printf 'key 28 1\n' >&9; sleep 0.03; printf 'key 28 0\n' >&9

ok=0
for _ in $(seq 1 25); do
    if [ -f "$RUN_DIR/config-share/ok" ]; then ok=1; break; fi
    sleep 0.2
done
if [ "$ok" != 1 ]; then
    echo "FAIL keyboard login into Alpine vm0 did not create /mnt/config/ok" >&2
    tail -25 "$RUN_DIR/logs/vm0-serial.log" | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' >&2
    exit 1
fi
echo "PASS keyboard injection: logged into Alpine vm0 and ran shell command (virtiofs file created)"

# switch to fullscreen vm0 before the second snapshot
sleep 0.4
printf 'key 97 1\n' >&9; sleep 0.03; printf 'key 2 1\n' >&9; sleep 0.03; printf 'key 2 0\n' >&9; sleep 0.03; printf 'key 97 0\n' >&9
wait "$UI_PID" || true
UI_PID=""
printf 'quit\n' >&9
exec 9>&-
sleep 0.3
wait "$HPID" 2>/dev/null || true
HPID=""

grep -q 'input: hotkey-digit -> focused=vm0 layout=focus' "$RUN_DIR/zvmm_alpine.log" || { echo "FAIL Host+1 hotkey not seen" >&2; exit 1; }
echo "PASS Host+1 switched to fullscreen vm0"

# --- admin VM: virtiofs + virtio-serial control port with real Alpine guest ---
"$ZVMMCTL" --run-dir "$RUN_DIR" start admin >/dev/null
adm_ok=0
for _ in $(seq 1 80); do
    if [ -f "$RUN_DIR/config-share/admin-ctl-ok.txt" ]; then adm_ok=1; break; fi
    sleep 0.25
done
if [ "$adm_ok" != 1 ]; then
    echo "FAIL admin VM did not complete its cloud-init control test" >&2
    for f in "$RUN_DIR"/config-share/admin-*.txt; do [ -f "$f" ] && { echo "--- $f"; cat "$f"; }; done >&2
    tail -20 "$RUN_DIR/logs/admin-serial.log" 2>/dev/null | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' >&2
    exit 1
fi
grep -q '^mount_ok=1$' "$RUN_DIR/config-share/admin-mount.txt" || { echo "FAIL admin virtiofs mount" >&2; cat "$RUN_DIR/config-share/admin-mount.txt" >&2; exit 1; }
grep -q '^ping_reply=ok$' "$RUN_DIR/config-share/admin-ping.txt" || { echo "FAIL admin control ping" >&2; cat "$RUN_DIR/config-share/admin-ping.txt" >&2; exit 1; }
grep -q '^vm vm0 running ' "$RUN_DIR/config-share/admin-list.txt" || { echo "FAIL admin control list" >&2; cat "$RUN_DIR/config-share/admin-list.txt" >&2; exit 1; }
[ ! -f "$RUN_DIR/config-share/admin-error.txt" ] || { echo "FAIL admin zvmmctl error" >&2; cat "$RUN_DIR/config-share/admin-error.txt" >&2; exit 1; }
grep -q '^zvmmctl_version_test ok$' "$RUN_DIR/config-share/admin-zvmmctl-ok.txt" || { echo "FAIL guest zvmmctl marker" >&2; exit 1; }
grep -q 'Linux alpine-admin' "$RUN_DIR/config-share/admin-uname.txt" || { echo "FAIL admin uname" >&2; exit 1; }
echo "PASS admin Alpine VM: virtiofs mounted + guest static zvmmctl --port ping/list over virtio-serial"

"$ZVMMCTL" --run-dir "$RUN_DIR" stop admin >/dev/null
timeout 5 "$ZVMMCTL" --run-dir "$RUN_DIR" list | grep -q '^vm admin stopped ' || { echo "FAIL admin did not stop" >&2; exit 1; }
echo "PASS admin stop"

# --- on-demand stop/start of a real Alpine VM ---
"$ZVMMCTL" --run-dir "$RUN_DIR" stop vm8 >/dev/null
"$ZVMMCTL" --run-dir "$RUN_DIR" list | grep -q '^vm vm8 stopped ' || { echo "FAIL vm8 stop" >&2; exit 1; }
touch "$RUN_DIR/vm8-restart-marker"
"$ZVMMCTL" --run-dir "$RUN_DIR" start vm8 >/dev/null
restarted=0
for _ in $(seq 1 60); do
    sf="$RUN_DIR/logs/vm8-serial.log"
    if [ -f "$sf" ] && [ "$sf" -nt "$RUN_DIR/vm8-restart-marker" ] && grep -aq 'login:' "$sf"; then restarted=1; break; fi
    sleep 0.25
done
[ "$restarted" = 1 ] || { echo "FAIL vm8 restart did not boot to login" >&2; tail -10 "$RUN_DIR/logs/vm8-serial.log" >&2; exit 1; }
echo "PASS real Alpine VM stop/start (vm8 rebooted to login)"

# --- clean shutdown ---
"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$VMM_PID" 2>/dev/null; then echo "FAIL vmm did not exit" >&2; exit 1; fi
VMM_PID=""
sleep 0.3
if pgrep -x zvmm-vmm >/dev/null || pgrep -x virtiofsd >/dev/null || pgrep -f '^qemu-system-x86_64 ' >/dev/null; then
    echo "FAIL leftover processes after shutdown" >&2; pgrep -a -f 'qemu-system-x86_64|zvmm-vmm|virtiofsd' >&2; exit 1
fi
echo "PASS clean shutdown"

# --- image checks ---
python3 - "$RUN_DIR" <<'PY'
import sys, os
from PIL import Image
run = sys.argv[1]
fails = []
def check(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond: fails.append(msg)
def load(n):
    p = os.path.join(run, n)
    if not os.path.exists(p):
        check(False, n + " exists"); return None
    im = Image.open(p).convert("RGB")
    im.save(os.path.join(run, n.replace(".ppm", ".png")))
    return im
W, H = 1920, 1080
g = load("a_grid.ppm")
if g:
    for r in range(3):
        for c in range(3):
            bright = 0
            for y in range(r*360+40, r*360+320, 6):
                for x in range(c*640+60, c*640+580, 6):
                    p = g.getpixel((x, y))
                    if p[0]+p[1]+p[2] > 200: bright += 1
            check(bright > 30, f"grid tile ({r},{c}) shows Alpine console text (bright={bright})")
    check(g.getpixel((320, 5)) == (255, 255, 255), "grid: vm0 focused white border")
f = load("a_fullscreen.ppm")
if f:
    # fullscreen vm0: dark console background at letterbox (40,40), white text present in scanout area
    lb = f.getpixel((40, 40))
    check(all(abs(lb[i] - (16, 18, 22)[i]) <= 3 for i in range(3)), f"fullscreen: dark letterbox outside 16:10 scanout ({lb})")
    bright = 0
    for y in range(100, 1000, 8):
        for x in range(300, 1600, 8):
            p = f.getpixel((x, y))
            if p[0]+p[1]+p[2] > 200: bright += 1
    check(bright > 40, f"fullscreen: Alpine console text visible after login (bright={bright})")
if fails:
    print(f"\n{len(fails)} check(s) failed")
    sys.exit(1)
print("\nall alpine checks passed")
PY
