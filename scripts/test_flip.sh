#!/bin/bash
# Per-VM display flip test (right-click menu + config persistence + rendering).
# Uses fake_display.py in "flip" mode (quadrants: TL blue, TR red, BL green, BR yellow)
# and checks snapshots on the GPU/CPU compositor:
#   t=1.2s initial grid (unflipped)
#   t=2.4s right-click tile 0 -> context menu
#   t=3.5s click 左右反转 -> horizontal flip
#   t=5.0s click 上下反转 -> horizontal + vertical flip
#   t=6.2s exit
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm-flip}"
MODE="${2:-gpu}"
ZVMM="$ROOT/zig-out/bin/zvmm"
[ -x "$ZVMM" ] || { echo "build first" >&2; exit 1; }
[ -e /dev/uinput ] || { echo "missing /dev/uinput" >&2; exit 1; }
HPID=""; FAKE_PID=""; DBUS_PID=""
cleanup(){ echo quit >&9 2>/dev/null || true; exec 9>&- 2>/dev/null || true; [ -n "$HPID" ] && kill "$HPID" 2>/dev/null || true; [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null || true; [ -n "$DBUS_PID" ] && kill "$DBUS_PID" 2>/dev/null || true; }
trap cleanup EXIT
rm -rf "$RUN_DIR"; mkdir -p "$RUN_DIR"
cat > "$RUN_DIR/zvmm.toml" <<'TOML'
[[vm]]
name = "vm1"
memory = "512M"
vcpus = 1
video = "virtio-2d"
disk = "/dev/null"
disk_if = "virtio"
network = "none"
autostart = true
grid = true
TOML
dbus-daemon --session --nopidfile --address="unix:path=$RUN_DIR/bus.sock" >/dev/null 2>&1 & DBUS_PID=$!
export DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN_DIR/bus.sock"
python3 "$ROOT/scripts/fake_display.py" "$RUN_DIR" flip > "$RUN_DIR/fake.log" 2>&1 & FAKE_PID=$!
for _ in $(seq 1 50); do grep -q 'READY' "$RUN_DIR/fake.log" 2>/dev/null && break; sleep 0.1; done
gcc -O1 -o "$RUN_DIR/uinput_test" "$ROOT/scripts/uinput_test.c"
mkfifo "$RUN_DIR/uin.fifo"
"$RUN_DIR/uinput_test" < "$RUN_DIR/uin.fifo" > "$RUN_DIR/helper.out" 2> "$RUN_DIR/helper.err" & HPID=$!
exec 9> "$RUN_DIR/uin.fifo"
for _ in $(seq 1 40); do grep -q MOUSE= "$RUN_DIR/helper.out" 2>/dev/null && break; sleep 0.1; done
KBD=$(grep '^KBD=' "$RUN_DIR/helper.out" | cut -d= -f2)
MOUSE=$(grep '^MOUSE=' "$RUN_DIR/helper.out" | cut -d= -f2)
[ -n "$KBD" ] && [ -n "$MOUSE" ] || { echo "uinput helper failed" >&2; exit 1; }
DRM_ARGS=(--drm none)
if [ "$MODE" = "gpu" ]; then
    DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080)
fi
"$ZVMM" --run-dir "$RUN_DIR" --config "$RUN_DIR/zvmm.toml" --duration-ms 6200 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 1200:"$RUN_DIR/f_base.ppm" \
    --snapshot 2400:"$RUN_DIR/f_menu.ppm" \
    --snapshot 3500:"$RUN_DIR/f_flipx.ppm" \
    --snapshot 5000:"$RUN_DIR/f_flipxy.ppm" \
    > "$RUN_DIR/zvmm_flip.log" 2>&1 & VPID=$!
for _ in $(seq 1 100); do grep -q 'zvmm: UI ready' "$RUN_DIR/zvmm_flip.log" 2>/dev/null && break; sleep 0.05; done
for _ in $(seq 1 100); do grep -q 'LISTENER' "$RUN_DIR/fake.log" 2>/dev/null && break; sleep 0.05; done
sleep 1.5
echo "move -704 -360" >&9          # pointer to tile 0 display centre (256,180)
sleep 0.25
echo "btn 273 1" >&9; sleep 0.05; echo "btn 273 0" >&9   # right-click opens menu
sleep 0.6
echo "move 124 63" >&9; sleep 0.15
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9   # click 左右反转
sleep 0.8
echo "btn 273 1" >&9; sleep 0.05; echo "btn 273 0" >&9   # right-click again
sleep 0.5
echo "move 124 101" >&9; sleep 0.15
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9   # click 上下反转
wait "$VPID" || true
echo "--- log ---"
grep -aE 'menu action|已保存|flip|FAIL|failed' "$RUN_DIR/zvmm_flip.log" | tail -10 || true
RUN="$RUN_DIR" python3 - "$MODE" <<'PY'
import os, sys
from PIL import Image
run=os.environ["RUN"]; mode=sys.argv[1]; fails=[]
def check(ok,msg):
    print(("PASS " if ok else "FAIL ")+msg)
    if not ok: fails.append(msg)
def near(p,w,tol=30): return all(abs(p[i]-w[i])<=tol for i in range(3))
BLUE=(0,0,255); RED=(255,0,0); GREEN=(0,255,0); YELLOW=(255,255,0)
def load(n):
    try: return Image.open(os.path.join(run,n)).convert("RGB")
    except Exception as e: print("load fail",n,e); return None
# sample points in tile 0 display: guest quadrants at normalized (0.25,0.25),(0.75,0.25),(0.25,0.75),(0.75,0.75)
# grid area 1536x1080, cell 512x360, tile x=4..508 y=4..356, inner 3px; 4:3 display 461x346 at x=25,y=7
sx=25; sy=7; sw=461; sh=346
def gp(fx,fy): return (int(sx+sw*fx), int(sy+sh*fy))
log=open(os.path.join(run,"zvmm_flip.log")).read()
cfg=open(os.path.join(run,"zvmm.toml")).read()
check("ui: menu action flip_x" in log and "ui: menu action flip_y" in log, "log: both flip menu actions executed")
check("flip_x = true" in cfg and "flip_y = true" in cfg, "config: flip_x/flip_y saved to VM config")
im=load("f_base.ppm")
if im:
    check(near(im.getpixel(gp(0.25,0.25)),BLUE), "base: top-left blue")
    check(near(im.getpixel(gp(0.75,0.25)),RED), "base: top-right red")
    check(near(im.getpixel(gp(0.25,0.75)),GREEN), "base: bottom-left green")
im=load("f_flipx.ppm")
if im:
    check(near(im.getpixel(gp(0.25,0.25)),RED), "flip_x: top-left red (mirrored)")
    check(near(im.getpixel(gp(0.75,0.25)),BLUE), "flip_x: top-right blue")
    check(near(im.getpixel(gp(0.25,0.75)),YELLOW), "flip_x: bottom-left yellow")
im=load("f_flipxy.ppm")
if im:
    check(near(im.getpixel(gp(0.25,0.25)),YELLOW), "flip_x+flip_y: top-left yellow")
    check(near(im.getpixel(gp(0.75,0.75)),BLUE), "flip_x+flip_y: bottom-right blue")
    check(near(im.getpixel(gp(0.25,0.75)),RED), "flip_x+flip_y: bottom-left red")
if fails:
    print(f"\n{len(fails)} check(s) failed"); sys.exit(1)
print(f"\nall flip checks passed ({mode})")
PY
RC=$?
sleep 0.2; exit $RC
