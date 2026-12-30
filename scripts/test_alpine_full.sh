#!/bin/bash
# Full acceptance test with 9 real Alpine VMs on a shared tap bridge:
#   1. VM switching: click-to-focus + Host+1/2/0/9 hotkeys (grid <-> fullscreen)
#   2. input/output: uinput mouse click + keyboard login/commands; DRM snapshots
#   3. Alpine login + command execution via keyboard (root + ROOT_PASSWORD)
#   4. shared directory read/write (host<->guest, cross-VM, keyboard-driven)
#   5. inter-VM networking: tap bridge static IPs, vm0 ping/ssh vm1
#   6. VM power off/on: zvmmctl stop/start vm8 and UI on-demand start (Host+9)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="/tmp/zvmm"
CFG="$ROOT/config/zvmm-alpine-full.toml"
SHARE="$RUN_DIR/share"
BRIDGE="zvmm-br0"
ZVMM="$ROOT/zig-out/bin/zvmm"
ZVMMCTL="$ROOT/zig-out/bin/zvmmctl"
VMM_BIN="$ROOT/zig-out/bin/zvmm-vmm"
BASE="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"
[ -x "$ZVMM" ] && [ -x "$ZVMMCTL" ] && [ -x "$VMM_BIN" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -e /dev/uinput ] || { echo "missing /dev/uinput" >&2; exit 1; }
[ -f "$BASE" ] || "$ROOT/scripts/prepare_alpine_base.sh"

VMM_PID=""
UI_PID=""
HPID=""
cleanup() {
    [ -n "$HPID" ] && kill "$HPID" 2>/dev/null || true
    [ -n "$UI_PID" ] && kill "$UI_PID" 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
    "$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
    if [ -n "$VMM_PID" ]; then
        for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$VMM_PID" 2>/dev/null || true
    fi
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/bus/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
    for p in $(ps -eo pid=,args= | awk -v d="$RUN_DIR/virtiofsd/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
    ip link del "$BRIDGE" 2>/dev/null || true
}
trap cleanup EXIT

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -o IdentitiesOnly=yes -o LogLevel=ERROR)
KEY="$RUN_DIR/ssh/id_ed25519"
lan_ssh() { local ip="$1"; shift; ssh -i "$KEY" "${SSH_OPTS[@]}" "root@$ip" "$@" 2>/dev/null; }
wait_ssh_host() { # ip expected-hostname loops
    local ip="$1" want="$2" loops="${3:-80}" out=""
    for _ in $(seq 1 "$loops"); do
        out=$(lan_ssh "$ip" 'hostname' || true)
        [ "$out" = "$want" ] && return 0
        sleep 0.25
    done
    return 1
}
PASS=0
pass() { echo "PASS $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL $1" >&2; exit 1; }

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
sleep 0.3
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/config-share" "$RUN_DIR/share" "$RUN_DIR/ssh"
ssh-keygen -t ed25519 -N "" -f "$KEY" -q
export ROOT_PASSWORD="${ROOT_PASSWORD:-$(openssl rand -hex 6)}"
"$ROOT/scripts/make_alpine_vms.sh" "$RUN_DIR" 9 tap >/dev/null
cp "$CFG" "$RUN_DIR/config-share/"
cp "$ROOT/zig-out/bin/zvmmctl" "$RUN_DIR/config-share/zvmmctl"
cp "$KEY" "$SHARE/id_ed25519"
echo "host-to-guests-payload-42" > "$SHARE/from-host.txt"

ip link del "$BRIDGE" 2>/dev/null || true
ip link add "$BRIDGE" type bridge
ip addr add 10.99.0.1/24 dev "$BRIDGE"
ip link set "$BRIDGE" up

ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

# Wait until all 9 guests wrote hello files to the shared dir.
n=0
for _ in $(seq 1 200); do
    n=0
    for i in $(seq 0 8); do [ -f "$SHARE/hello-alpine-vm$i.txt" ] && n=$((n+1)); done
    [ "$n" = 9 ] && break
    sleep 0.25
done
[ "$n" = 9 ] || fail "only $n/9 Alpine guests wrote hello files (boot failed?)"
echo "booted 9 Alpine VMs on tap bridge"

# Wait host SSH to all 9 static IPs (10.99.0.11..19).
all_ssh=1
for i in $(seq 0 8); do
    if ! wait_ssh_host "10.99.0.$((11+i))" "alpine-vm$i" 120; then all_ssh=0; echo "ssh failed vm$i" >&2; fi
done
[ "$all_ssh" = 1 ] || fail "host SSH to all 9 static IPs"
pass "host->VM SSH: all 9 Alpine VMs reachable at 10.99.0.11..19 (tap + bridge)"

ip4=$(lan_ssh 10.99.0.11 'ip -4 -o addr show eth0 | awk "{print \$4}"')
[ "$ip4" = "10.99.0.11/24" ] || fail "vm0 static IP expected 10.99.0.11/24 got $ip4"
pass "network config: vm0 eth0 static IP $ip4"

# --- shared directory read/write ---
for i in $(seq 0 8); do
    grep -q "hello from alpine-vm$i" "$SHARE/hello-alpine-vm$i.txt" || fail "hello content vm$i"
done
pass "shared dir write: all 9 guests wrote /mnt/share/hello-<hostname>.txt"

out=$(lan_ssh 10.99.0.11 'cat /mnt/share/from-host.txt')
[ "$out" = "host-to-guests-payload-42" ] || fail "vm0 read host file (got: $out)"
out=$(lan_ssh 10.99.0.16 'cat /mnt/share/from-host.txt')
[ "$out" = "host-to-guests-payload-42" ] || fail "vm5 read host file (got: $out)"
lan_ssh 10.99.0.12 'echo shared-by-vm1 > /mnt/share/from-vm1.txt'
for _ in $(seq 1 20); do [ -f "$SHARE/from-vm1.txt" ] && break; sleep 0.2; done
grep -q '^shared-by-vm1$' "$SHARE/from-vm1.txt" || fail "host cannot see vm1 write"
out5=""
for _ in $(seq 1 20); do out5=$(lan_ssh 10.99.0.16 'cat /mnt/share/from-vm1.txt' || true); [ "$out5" = "shared-by-vm1" ] && break; sleep 0.3; done
[ "$out5" = "shared-by-vm1" ] || fail "vm5 cannot read vm1 shared file"
pass "shared dir read/write: host<->vm0/vm5 and vm1->vm5 file sharing"

# --- inter-VM network (tap bridge) ---
ping_out=$(lan_ssh 10.99.0.11 'ping -c 1 -W 2 10.99.0.12 2>&1 | tail -2' || true)
echo "$ping_out" | grep -q '1 packets received' || fail "ping vm1 from vm0 failed: $ping_out"
pass "inter-VM network: vm0 (10.99.0.11) ping vm1 (10.99.0.12) OK"

ssh_out=$(lan_ssh 10.99.0.11 'cp /mnt/share/id_ed25519 /tmp/id && chmod 600 /tmp/id && ssh -i /tmp/id -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=3 root@10.99.0.12 "hostname; echo INTERVM_SSH_OK"' || true)
echo "$ssh_out" | grep -q '^alpine-vm1$' || fail "vm0->vm1 ssh hostname (got: $ssh_out)"
echo "$ssh_out" | grep -q '^INTERVM_SSH_OK$' || fail "vm0->vm1 ssh marker (got: $ssh_out)"
pass "inter-VM network: vm0 SSH to vm1 over bridge (TCP/SSH, root key from shared dir)"

# --- VM power off/on via zvmmctl ---
"$ZVMMCTL" --run-dir "$RUN_DIR" stop vm8 >/dev/null
timeout 5 "$ZVMMCTL" --run-dir "$RUN_DIR" list | grep -q '^vm vm8 stopped ' || fail "vm8 not stopped"
for _ in $(seq 1 20); do ip link show zvmm-vm8 >/dev/null 2>&1 || break; sleep 0.1; done
if ip link show zvmm-vm8 >/dev/null 2>&1; then fail "vm8 tap still exists after stop"; fi
if lan_ssh 10.99.0.19 'true'; then fail "vm8 still reachable after stop"; fi
pass "VM power off (CLI): vm8 stopped, tap removed, SSH unreachable"

"$ZVMMCTL" --run-dir "$RUN_DIR" start vm8 >/dev/null
wait_ssh_host 10.99.0.19 alpine-vm8 120 || fail "vm8 did not come back after start"
pass "VM power on (CLI): vm8 restarted and SSH reachable again"

# --- UI + uinput tests: switching, input/output, keyboard login/command, on-demand vm8 ---
gcc -O1 -o "$RUN_DIR/uinput_test" "$ROOT/scripts/uinput_test.c"
mkfifo "$RUN_DIR/uin.fifo"
"$RUN_DIR/uinput_test" < "$RUN_DIR/uin.fifo" > "$RUN_DIR/helper.out" 2> "$RUN_DIR/helper.err" &
HPID=$!
exec 9> "$RUN_DIR/uin.fifo"
for _ in $(seq 1 40); do grep -q MOUSE= "$RUN_DIR/helper.out" 2>/dev/null && break; sleep 0.1; done
KBD=$(grep '^KBD=' "$RUN_DIR/helper.out" | cut -d= -f2)
MOUSE=$(grep '^MOUSE=' "$RUN_DIR/helper.out" | cut -d= -f2)
[ -n "$KBD" ] && [ -n "$MOUSE" ] || fail "uinput helper failed"

DRM_ARGS=()
if [ -e /dev/dri/card1 ]; then DRM_ARGS=(--drm /dev/dri/card1 --res 1920x1080); fi
"$ZVMM" --run-dir "$RUN_DIR" --duration-ms 23000 "${DRM_ARGS[@]}" \
    --input "$KBD" --input "$MOUSE" \
    --snapshot 1500:"$RUN_DIR/f_grid1.ppm" \
    --snapshot 9500:"$RUN_DIR/f_vm0.ppm" \
    --snapshot 11500:"$RUN_DIR/f_vm1.ppm" \
    --snapshot 13000:"$RUN_DIR/f_grid2.ppm" \
    --snapshot 21000:"$RUN_DIR/f_vm8.ppm" \
    > "$RUN_DIR/ui_full.log" 2>&1 &
UI_PID=$!
send() { printf '%s\n' "$1" >&9; }
host_key() { # linux key code
    send "key 97 1"; sleep 0.03; send "key $1 1"; sleep 0.03; send "key $1 0"; sleep 0.03; send "key 97 0"
}
press_enter() { send "key 28 1"; sleep 0.03; send "key 28 0"; }

sleep 1.2
# click at canvas center (tile 4) -> click-to-focus vm4
send "btn 272 1"; sleep 0.05; send "btn 272 0"
sleep 0.3
host_key 2                 # Host+1 -> fullscreen vm0
sleep 0.4
send "type root"; press_enter
sleep 0.9
send "type $ROOT_PASSWORD"; press_enter
sleep 1.8
send "type cat /mnt/share/from-host.txt > /mnt/share/kbd-roundtrip.txt"; press_enter
ok_round=0
for _ in $(seq 1 30); do
    if [ -f "$SHARE/kbd-roundtrip.txt" ]; then ok_round=1; break; fi
    sleep 0.2
done
[ "$ok_round" = 1 ] || fail "keyboard-driven command did not create kbd-roundtrip.txt"
grep -q '^host-to-guests-payload-42$' "$SHARE/kbd-roundtrip.txt" || fail "kbd-roundtrip content mismatch"
sleep 0.4
send "type echo KEYBOARD_VM0_OK"; press_enter
sleep 0.6
# Wait for the vm0 fullscreen snapshot (f_vm0.ppm) before switching to vm1.
for _ in $(seq 1 100); do [ -f "$RUN_DIR/f_vm0.ppm" ] && break; sleep 0.1; done
[ -f "$RUN_DIR/f_vm0.ppm" ] || fail "vm0 fullscreen snapshot not written"
host_key 3                 # Host+2 -> fullscreen vm1
for _ in $(seq 1 60); do [ -f "$RUN_DIR/f_vm1.ppm" ] && break; sleep 0.1; done
[ -f "$RUN_DIR/f_vm1.ppm" ] || fail "vm1 fullscreen snapshot not written"
host_key 11                # Host+0 -> grid
for _ in $(seq 1 60); do [ -f "$RUN_DIR/f_grid2.ppm" ] && break; sleep 0.1; done
[ -f "$RUN_DIR/f_grid2.ppm" ] || fail "grid2 snapshot not written"
"$ZVMMCTL" --run-dir "$RUN_DIR" stop vm8 >/dev/null
timeout 5 "$ZVMMCTL" --run-dir "$RUN_DIR" list | grep -q '^vm vm8 stopped ' || fail "vm8 not stopped before UI on-demand test"
sleep 0.4
host_key 10                # Host+9 -> focus vm8 (stopped) -> UI on-demand start
for _ in $(seq 1 40); do grep -q 'ui: requesting on-demand start of vm8' "$RUN_DIR/ui_full.log" && break; sleep 0.2; done
grep -q 'ui: requesting on-demand start of vm8' "$RUN_DIR/ui_full.log" || fail "UI did not request on-demand start of vm8"
wait_ssh_host 10.99.0.19 alpine-vm8 120 || fail "vm8 not reachable after UI on-demand start"
for _ in $(seq 1 100); do [ -f "$RUN_DIR/f_vm8.ppm" ] && break; sleep 0.1; done
[ -f "$RUN_DIR/f_vm8.ppm" ] || fail "vm8 fullscreen snapshot not written"
wait "$UI_PID" || true
UI_PID=""
send "quit"; exec 9>&-
sleep 0.3
wait "$HPID" 2>/dev/null || true
HPID=""

grep -q 'input: click -> focused=vm4 layout=grid' "$RUN_DIR/ui_full.log" || fail "click-to-focus vm4 not logged"
pass "VM switching: mouse click-to-focus vm4 in grid"

grep -q 'input: hotkey-digit -> focused=vm0 layout=focus' "$RUN_DIR/ui_full.log" || fail "Host+1 focus vm0"
grep -q 'input: hotkey-digit -> focused=vm1 layout=focus' "$RUN_DIR/ui_full.log" || fail "Host+2 focus vm1"
grep -q 'input: hotkey-digit -> focused=vm8 layout=focus' "$RUN_DIR/ui_full.log" || fail "Host+9 focus vm8"
pass "VM switching: Host+1/2/9 fullscreen selections and Host+0 grid transition logged"

grep -q 'drm: mode set OK' "$RUN_DIR/ui_full.log" || fail "DRM mode not set"
grep -q 'input: key linux=28 qnum=0x1c press -> vm0' "$RUN_DIR/ui_full.log" || fail "keyboard events not forwarded to vm0"
grep -q 'input: key linux=30 qnum=0x1e press -> vm0' "$RUN_DIR/ui_full.log" || fail "letter key not forwarded to vm0"
pass "input/output: keyboard events forwarded, DRM mode set, UI rendered frames"

grep -q 'ui: vm8 state -> running' "$RUN_DIR/ui_full.log" || fail "vm8 not running after UI start"
grep -q 'ui: vm8 display connected' "$RUN_DIR/ui_full.log" || fail "vm8 display not connected after UI start"
pass "VM power on (UI on-demand): Host+9 started stopped vm8 and connected its display"

python3 - "$RUN_DIR" "$SHARE" "$ROOT/docs" <<'PY'
import sys, os
from PIL import Image
run, share, docs = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(docs, exist_ok=True)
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
def near(c, want, tol=12):
    return all(abs(c[i]-want[i]) <= tol for i in range(3))
BG=(16,18,22); WHITE=(255,255,255)
g1 = load("f_grid1.ppm")
if g1:
    for r in range(3):
        for c in range(3):
            bright=0
            for y in range(r*360+40, r*360+320, 6):
                for x in range(c*640+60, c*640+580, 6):
                    p=g1.getpixel((x,y))
                    if p[0]+p[1]+p[2] > 220: bright += 1
            check(bright > 30, f"grid snapshot tile ({r},{c}) shows Alpine text (bright={bright})")
    check(near(g1.getpixel((320, 5)), (59,130,246)), "initial grid: vm0 border is palette color")
    check(g1.getpixel((960, 366)) == WHITE, "initial grid: vm4 has white focused border (after click)")
v0 = load("f_vm0.ppm")
if v0:
    check(near(v0.getpixel((40,40)), BG), "vm0 fullscreen: dark letterbox background")
    b0=0
    for y in range(100, 1000, 8):
        for x in range(300, 1600, 8):
            p=v0.getpixel((x,y))
            if p[0]+p[1]+p[2] > 220: b0 += 1
    check(b0 > 40, f"vm0 fullscreen: Alpine console text after login/commands (bright={b0})")
v1 = load("f_vm1.ppm")
if v1:
    check(near(v1.getpixel((40,40)), BG), "vm1 fullscreen: dark letterbox background")
    b1=0
    for y in range(100, 1000, 8):
        for x in range(300, 1600, 8):
            p=v1.getpixel((x,y))
            if p[0]+p[1]+p[2] > 220: b1 += 1
    check(b1 > 40, f"vm1 fullscreen: Alpine console text visible (bright={b1})")
if v0 and v1:
    diff=0
    for y in range(100, 1000, 8):
        for x in range(300, 1600, 8):
            p0=v0.getpixel((x,y)); p1=v1.getpixel((x,y))
            if abs(p0[0]-p1[0])+abs(p0[1]-p1[1])+abs(p0[2]-p1[2]) > 60: diff += 1
    check(diff > 200, f"switch VM output changed: vm0 vs vm1 fullscreen differs ({diff} sampled pixels)")
g2 = load("f_grid2.ppm")
if g2:
    check(near(g2.getpixel((320, 5)), (59,130,246)), "grid2: vm0 border back to palette color")
    check(g2.getpixel((960, 5)) == WHITE, "grid2: vm1 has white focused border")
    bright_ok=0
    for r in range(3):
        for c in range(3):
            b=0
            for y in range(r*360+40, r*360+320, 6):
                for x in range(c*640+60, c*640+580, 6):
                    p=g2.getpixel((x,y))
                    if p[0]+p[1]+p[2] > 220: b += 1
            if b > 30: bright_ok += 1
    check(bright_ok == 9, f"grid2: all 9 tiles show Alpine text ({bright_ok}/9)")
v8 = load("f_vm8.ppm")
if v8:
    check(near(v8.getpixel((40,40)), BG), "vm8 fullscreen: dark letterbox background")
    b8=0
    for y in range(100, 1000, 8):
        for x in range(300, 1600, 8):
            p=v8.getpixel((x,y))
            if p[0]+p[1]+p[2] > 220: b8 += 1
    check(b8 > 40, f"vm8 fullscreen: Alpine console text visible after on-demand start (bright={b8})")
# keyboard roundtrip file check
p = os.path.join(share, "kbd-roundtrip.txt")
check(os.path.exists(p) and open(p).read().strip() == "host-to-guests-payload-42",
      "keyboard login + command execution + shared read/write: kbd-roundtrip.txt correct")
# docs montage
try:
    ims = [load(n) for n in ("f_grid1.ppm", "f_vm0.ppm", "f_vm1.ppm", "f_vm8.ppm")]
    if all(ims):
        mont = Image.new("RGB", (1280, 720), (0,0,0))
        for i, im in enumerate(ims):
            mont.paste(im.resize((640, 360)), ((i%2)*640, (i//2)*360))
        mont.save(os.path.join(docs, "alpine_full_montage.png"))
except Exception as e:
    print("montage warning", e)
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail "snapshot/pixel checks"

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$VMM_PID" 2>/dev/null && fail "VMM did not exit on shutdown"
VMM_PID=""
sleep 0.3
ip link del "$BRIDGE" 2>/dev/null || true
if pgrep -x zvmm-vmm >/dev/null || pgrep -x virtiofsd >/dev/null || pgrep -f '^qemu-system-x86_64 ' >/dev/null; then
    fail "leftover processes after full test"
fi
pass "clean shutdown (no VMM/QEMU/virtiofsd left, bridge removed)"
echo "all full integration checks passed ($PASS checks)"
