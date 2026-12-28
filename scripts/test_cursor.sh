#!/bin/bash
# Guest hardware-cursor rendering test for zvmm (no QEMU needed):
#   scripts/fake_display.py serves a fake org.qemu.Display1 console + fake VMM
#   control socket; the UI must draw the guest-defined cursor (CursorDefine +
#   MouseSet) instead of the host arrow while the pointer is captured by the
#   guest, hide the host arrow in fullscreen, and restore it in the grid.
#
# Timeline (must match --snapshot times):
#   t=0.0s  zvmm starts in grid, pointer at center; fake sends scanout/cursor
#   t=3.0s  Host+1 -> fullscreen vm1 (pointer captured, guest cursor at center)
#   t=4.5s  mouse move +300,+150 -> guest cursor follows (SetAbsPosition/MouseSet)
#   t=6.0s  Host+0 -> grid (host arrow restored at center)
#   t=7.5s  mouse move to tile 0 display -> guest cursor shown while hovering
#   t=9.6s  zvmm exits
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm-cursor}"
MODE="${2:-gpu}"
ZVMM="$ROOT/zig-out/bin/zvmm"
[ -x "$ZVMM" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -e /dev/uinput ] || { echo "missing /dev/uinput (modprobe uinput)" >&2; exit 1; }
command -v dbus-daemon >/dev/null || { echo "missing dbus-daemon" >&2; exit 1; }

HPID=""
FAKE_PID=""
DBUS_PID=""
VPID=""
cleanup() {
    echo "quit" >&9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
    [ -n "$VPID" ] && kill "$VPID" 2>/dev/null || true
    [ -n "$HPID" ] && kill "$HPID" 2>/dev/null || true
    [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null || true
    [ -n "$DBUS_PID" ] && kill "$DBUS_PID" 2>/dev/null || true
}
trap cleanup EXIT

rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR"
dbus-daemon --session --nopidfile --address="unix:path=$RUN_DIR/bus.sock" >/dev/null 2>&1 &
DBUS_PID=$!
export DBUS_SESSION_BUS_ADDRESS="unix:path=$RUN_DIR/bus.sock"
python3 "$ROOT/scripts/fake_display.py" "$RUN_DIR" "$MODE" > "$RUN_DIR/fake.log" 2>&1 &
FAKE_PID=$!
for _ in $(seq 1 50); do
    grep -q 'READY' "$RUN_DIR/fake.log" 2>/dev/null && break
    sleep 0.1
done
grep -q 'READY' "$RUN_DIR/fake.log" || { echo "fake display server not ready" >&2; cat "$RUN_DIR/fake.log" >&2; exit 1; }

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
[ -n "$KBD" ] && [ -n "$MOUSE" ] || { echo "uinput helper failed" >&2; cat "$RUN_DIR/helper.out" "$RUN_DIR/helper.err" >&2; exit 1; }

DRM_ARGS=(--drm none)
if [ "$MODE" = "gpu" ]; then
    [ -e /dev/dri/card1 ] || { echo "MODE=gpu needs /dev/dri/card1 (vkms)" >&2; exit 1; }
    DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080)
fi

"$ZVMM" --run-dir "$RUN_DIR" --duration-ms 9600 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 2500:"$RUN_DIR/c_grid.ppm" \
    --snapshot 4000:"$RUN_DIR/c_fs.ppm" \
    --snapshot 5500:"$RUN_DIR/c_fs2.ppm" \
    --snapshot 7000:"$RUN_DIR/c_grid2.ppm" \
    --snapshot 8500:"$RUN_DIR/c_hover.ppm" \
    > "$RUN_DIR/zvmm_cursor.log" 2>&1 &
VPID=$!
for _ in $(seq 1 100); do
    grep -q 'zvmm: UI ready' "$RUN_DIR/zvmm_cursor.log" 2>/dev/null && break
    sleep 0.05
done
for _ in $(seq 1 100); do
    grep -q 'LISTENER' "$RUN_DIR/fake.log" 2>/dev/null && break
    sleep 0.05
done
sleep 2.9
echo "key 97 1" >&9; sleep 0.03; echo "key 2 1" >&9; sleep 0.03; echo "key 2 0" >&9; sleep 0.03; echo "key 97 0" >&9   # Host+1 fullscreen
sleep 1.5
echo "move 300 150" >&9                                                                                    # move guest cursor
sleep 1.5
echo "key 97 1" >&9; sleep 0.03; echo "key 11 1" >&9; sleep 0.03; echo "key 11 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+0 grid
sleep 1.5
echo "move -704 -360" >&9                                                                                 # hover tile 0 display
wait "$VPID" || true

echo "--- UI log (extract) ---"
grep -E 'ui: |vm[0-9]: |input: |tick:|ppm:|zvmm:|failed' "$RUN_DIR/zvmm_cursor.log" | tail -24 || true
echo "--- fake display log ---"
grep -E 'SENT|INPUT|LISTENER' "$RUN_DIR/fake.log" | head -14 || true

RUN="$RUN_DIR" python3 - "$MODE" <<'PY'
import os, sys
from PIL import Image
run = os.environ["RUN"]
mode = sys.argv[1]
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok:
        fails.append(msg)
def load(name):
    try:
        return Image.open(os.path.join(run, name)).convert("RGB")
    except Exception as e:
        print("cannot load", name, e)
        return None
def near(px, want, tol=24):
    return all(abs(px[i] - want[i]) <= tol for i in range(3))
def count(im, box, pred):
    n = 0
    for y in range(box[1], box[3]):
        for x in range(box[0], box[2]):
            if pred(im.getpixel((x, y))):
                n += 1
    return n
BLUE = (0, 0, 255); RED = (255, 0, 0); WHITE = (255, 255, 255)
is_white = lambda p: p[0] >= 240 and p[1] >= 240 and p[2] >= 240
is_red = lambda p: p[0] >= 200 and p[1] <= 60 and p[2] <= 60

log = open(os.path.join(run, "zvmm_cursor.log")).read()
fake = open(os.path.join(run, "fake.log")).read()
check("ui: vm1 display connected" in log, "log: UI connected to fake display")
check("vm0: cursor_define 8x8 hot=(1,1)" in log, "log: UI received CursorDefine")
check("vm0: mouse_set x=320 y=240 on=1" in log, "log: UI received MouseSet")
check("input: hotkey-digit -> focused=vm0 layout=focus" in log, "log: Host+1 entered fullscreen")
check("INPUT SetAbsPosition 320 240" in fake, "log: fullscreen pointer mapped to guest centre (320,240)")
check("INPUT SetAbsPosition 453 306" in fake, "log: mouse move mapped to guest (453,306)")
check("mouse locked (fullscreen)" in log and "mouse released (grid)" in log, "log: pointer lock/release on layout switch")

im = load("c_grid.ppm")
if im:
    check(near(im.getpixel((256, 180)), BLUE), "grid: vm1 tile shows blue scanout")
    check(count(im, (0, 0, 520, 360), is_red) == 0, "grid: no guest cursor drawn while not hovering")
    check(count(im, (955, 535, 985, 570), is_white) > 0, "grid: host arrow visible at pointer")
im = load("c_fs.ppm")
if im:
    check(near(im.getpixel((500, 200)), BLUE), "fullscreen: vm1 scanout scaled to screen")
    # 640x480 scanout is letterboxed to 1440x1080 (scale 2.25) at x=240; guest
    # cursor hot-spot (320,240) -> screen (240+319*2.25, 239*2.25) = (958,538), 18x18 px
    check(is_red(im.getpixel((960, 540))), "fullscreen: guest cursor drawn at guest position")
    check(count(im, (957, 537, 975, 555), is_red) >= 200, "fullscreen: guest cursor has expected size")
    check(count(im, (940, 520, 1000, 600), is_white) == 0, "fullscreen: host arrow hidden under guest cursor")
    check(count(im, (950, 530, 990, 575), is_white) == 0, "fullscreen: no host arrow at pointer (no double pointer)")
im = load("c_fs2.ppm")
if im:
    check(is_red(im.getpixel((1260, 690))), "fullscreen: guest cursor follows mouse move")
    check(near(im.getpixel((960, 540)), BLUE), "fullscreen: old cursor position restored to scanout")
    check(count(im, (1240, 670, 1300, 750), is_white) == 0, "fullscreen: still no host arrow after move")
im = load("c_grid2.ppm")
if im:
    check(count(im, (955, 535, 985, 570), is_white) > 0, "grid: host arrow restored after leaving fullscreen")
    check(count(im, (0, 0, 520, 360), is_red) == 0, "grid: no guest cursor when not hovering")
im = load("c_hover.ppm")
if im:
    check(count(im, (230, 155, 290, 215), is_red) >= 16, "grid hover: guest cursor drawn over hovered VM")
    check(count(im, (250, 175, 290, 215), is_white) == 0, "grid hover: host arrow hidden over guest cursor")

tick = [l for l in log.splitlines() if l.startswith("tick:")]
if tick:
    print("last tick:", tick[-1])
    if "layout=grid" in tick[-1]:
        check(" fps=" in tick[-1], "tick log has fps stats")
if fails:
    print("\n%d check(s) failed" % len(fails))
    sys.exit(1)
print("\nall cursor checks passed (%s)" % mode)
PY
RC=$?
sleep 0.3
exit $RC
