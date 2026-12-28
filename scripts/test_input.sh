#!/bin/bash
# End-to-end input test through zvmm-vmm + zvmm UI:
#   uinput virtual keyboard+mouse -> zvmm (evdev grab, hotkeys, click-to-focus,
#   key forwarding) -> QEMU D-Bus display -> test guest boot sector.
#
# Timeline (must match --snapshot times below):
#   t=0.0s  zvmm starts (grid layout, focus vm0, pointer at canvas center = tile 4)
#   t=1.3s  left click                         -> focus vm4 (click-to-focus, grid)
#   t=2.6s  Host(rightctrl)+6                  -> fullscreen vm5 (light blue)
#   t=4.6s  key A down/up                       -> vm5 boot sector turns white
#   t=6.1s  Host(rightctrl)+0                  -> back to 3x3 grid, vm5 still focused
#   t=7.6s  zvmm exits
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="${1:-/tmp/zvmm}"
CFG="$ROOT/config/zvmm-input-test.toml"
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
        for _ in $(seq 1 60); do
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
cp "$CFG" "$RUN_DIR/config-share/"

ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

# Wait until all 9 business VMs are running.
ready=0
for _ in $(seq 1 150); do
    if out=$("$ZVMMCTL" --run-dir "$RUN_DIR" list 2>/dev/null); then
        n=$(echo "$out" | grep -c '^vm vm[0-8] running ' || true)
        if [ "$n" = "9" ]; then ready=1; break; fi
    fi
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "VMM did not reach 9 running VMs" >&2; cat "$RUN_DIR/vmm.log" >&2; exit 1; }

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
if [ -z "$KBD" ] || [ -z "$MOUSE" ]; then
    echo "uinput helper failed to create devices" >&2
    cat "$RUN_DIR/helper.out" "$RUN_DIR/helper.err" >&2
    exit 1
fi
echo "uinput devices: kbd=$KBD mouse=$MOUSE"

DRM_ARGS=()
if [ -e /dev/dri/card1 ]; then
    DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080)
fi

"$ZVMM" --run-dir "$RUN_DIR" --duration-ms 11600 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 3200:"$RUN_DIR/t_menu.ppm" \
    --snapshot 4400:"$RUN_DIR/t_menu_focus.ppm" \
    --snapshot 6700:"$RUN_DIR/t_dbl.ppm" \
    --snapshot 8200:"$RUN_DIR/t_key.ppm" \
    --snapshot 9700:"$RUN_DIR/t_grid.ppm" \
    --snapshot 11300:"$RUN_DIR/t_sidebar.ppm" \
    --snapshot 2200:"$RUN_DIR/t_click.ppm" \
    > "$RUN_DIR/zvmm_input.log" 2>&1 &
VPID=$!
# Wait until zvmm finished DRM/EGL init and started its main loop (GPU init may take ~1s).
for _ in $(seq 1 100); do
    grep -q 'zvmm: UI ready' "$RUN_DIR/zvmm_input.log" 2>/dev/null && break
    sleep 0.05
done

sleep 1.3
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9      # BTN_LEFT click vm4 (tile center)
sleep 1.1
echo "btn 273 1" >&9; sleep 0.05; echo "btn 273 0" >&9      # BTN_RIGHT opens context menu on vm4
sleep 1.1
echo "move 124 25" >&9; sleep 0.1
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9      # click menu item FULLSCREEN
sleep 1.0
echo "key 97 1" >&9; sleep 0.03; echo "key 11 1" >&9; sleep 0.03; echo "key 11 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+0
sleep 0.7
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9; sleep 0.1
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9      # double-click vm5 -> fullscreen
sleep 1.0
echo "key 30 1" >&9; sleep 0.05; echo "key 30 0" >&9       # KEY_A
sleep 1.9
echo "key 97 1" >&9; sleep 0.03; echo "key 11 1" >&9; sleep 0.03; echo "key 11 0" >&9; sleep 0.03; echo "key 97 0" >&9  # Host+0 (after t_key snapshot)
sleep 1.6
echo "move 644 -65" >&9; sleep 0.1
echo "btn 272 1" >&9; sleep 0.05; echo "btn 272 0" >&9      # sidebar RELOAD CFG button
sleep 0.6
wait "$VPID" || true
echo "quit" >&9
exec 9>&-
sleep 0.3
wait "$HPID" 2>/dev/null || true
HPID=""

echo "--- zvmm input log ---"
grep -E 'ui:|input:|tick:|ppm:|zvmm:|failed' "$RUN_DIR/zvmm_input.log" || true

python3 - "$RUN_DIR" <<'PY'
import sys, os
from PIL import Image
run = sys.argv[1]
for name in ("t_click", "t_menu", "t_menu_focus", "t_dbl", "t_key", "t_grid", "t_sidebar"):
    p = os.path.join(run, name + ".ppm")
    if os.path.exists(p):
        Image.open(p).save(os.path.join(run, name + ".png"))
PY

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
        check(False, name + " exists")
        return None
    return Image.open(p).convert("RGB")
def near(c, want, tol=14):
    return all(abs(c[i] - want[i]) <= tol for i in range(3))

BLUE=(0,0,168); BROWN=(168,87,0); LIGHTBLUE=(87,87,255); WHITE=(255,255,255); BG=(16,18,22)

log = open(os.path.join(run, "zvmm_input.log")).read()
check("input: click -> focused=vm4 layout=grid" in log, "log: click focuses vm4 in grid")
check("ui: menu open vm4" in log, "log: right-click opens context menu on vm4")
check("ui: menu action fullscreen vm4" in log, "log: menu FULLSCREEN enters vm4")
check("input: hotkey-grid -> focused=vm4 layout=grid" in log, "log: Host+0 returns to grid after menu fullscreen")
check("input: double-click -> focused=vm5 layout=focus" in log, "log: double-click enters vm5 fullscreen")
check("input: key linux=30 qnum=0x1e press -> vm5" in log, "log: KEY_A press forwarded to vm5")
check("input: key linux=30 qnum=0x1e release -> vm5" in log, "log: KEY_A release forwarded to vm5")
check("input: hotkey-grid -> focused=vm5 layout=grid" in log, "log: Host+0 returns to grid")
check("ui: sidebar RELOAD CFG" in log, "log: sidebar button RELOAD CFG clicked")
check("Mouse is not absolute" not in log, "no absolute-mouse rejection errors")
if os.path.exists("/dev/dri/card1"):
    check("ui: GPU renderer enabled" in log, "log: GPU EGL/GLES renderer enabled (vkms/llvmpipe)")
check("ui: vmm vm list: 9 visible VMs" in log, "log: UI got 9 visible VMs from VMM")

im = load("t_click.ppm")
if im:
    check(near(im.getpixel((320, 5)), (59, 130, 246)), "click: vm0 border is palette color")
    check(im.getpixel((960, 366)) == WHITE, "click: vm4 has white focused border")
    check(near(im.getpixel((820, 500)), BROWN), "click: vm4 tile shows brown guest screen")
    check(im.getpixel((100, 100)) == BLUE, "click: vm0 tile still visible (grid layout)")
    check(near(im.getpixel((1800, 100)), (18, 22, 30)), "click: right system sidebar background visible")

im = load("t_menu.ppm")
if im:
    check(near(im.getpixel((1000, 560)), (30, 37, 48)), "menu: context menu drawn over vm4 tile")
    check(not near(im.getpixel((1000, 560)), BROWN), "menu: overlay covers guest screen")

im = load("t_menu_focus.ppm")
if im:
    check(near(im.getpixel((960, 540)), BROWN), "menu fullscreen: vm4 brown centered fullscreen")
    check(im.getpixel((40, 40)) == BG or near(im.getpixel((40, 40)), BG), "menu fullscreen: letterbox background visible")

im = load("t_dbl.ppm")
if im:
    check(near(im.getpixel((960, 540)), LIGHTBLUE), "double-click: vm5 lightblue centered fullscreen")

im = load("t_key.ppm")
if im:
    check(im.getpixel((300, 300)) == WHITE and im.getpixel((1600, 900)) == WHITE, "key: vm5 guest screen turned white")
    check(im.getpixel((40, 40)) == BG or near(im.getpixel((40, 40)), BG), "key: still fullscreen vm5")

im = load("t_grid.ppm")
if im:
    check(near(im.getpixel((100, 100)), BLUE), "grid: vm0 tile restored")
    check(near(im.getpixel((820, 500)), BROWN), "grid: vm4 tile restored")
    check(im.getpixel((1280, 540)) == WHITE, "grid: vm5 tile is white (got KEY_A)")
    check(im.getpixel((1280, 366)) == WHITE, "grid: vm5 still has focused border")

im = load("t_sidebar.ppm")
if im:
    check(near(im.getpixel((1780, 500)), (60, 165, 250)) or near(im.getpixel((1780, 500)), (37, 99, 235)),
          "sidebar: RELOAD CFG button hover/highlight visible")

if fails:
    print(f"\n{len(fails)} check(s) failed")
    sys.exit(1)
print("\nall input checks passed")
PY
