#!/bin/bash
# Network configuration test with real Alpine guests:
#  1) user-mode networking (QEMU slirp) + hostfwd SSH ports (vm0:2201 .. vm8:2209, admin:2210)
#  2) tap + vhost-net + bridge with static guest IP via cloud-init network-config
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_DIR="/tmp/zvmm"
TAP_DIR="/tmp/zvmm-tap"
CFG="$ROOT/config/zvmm-alpine.toml"
ZVMMCTL="$ROOT/zig-out/bin/zvmmctl"
VMM_BIN="$ROOT/zig-out/bin/zvmm-vmm"
BASE="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"
[ -x "$ZVMMCTL" ] && [ -x "$VMM_BIN" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
[ -f "$BASE" ] || "$ROOT/scripts/prepare_alpine_base.sh"

VMM_PID=""
TAP_PID=""
BRIDGE="zvmm-br0"
cleanup() {
    "$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
    "$ZVMMCTL" --run-dir "$TAP_DIR" shutdown >/dev/null 2>&1 || true
    for pid in "${VMM_PID:-}" "${TAP_PID:-}"; do
        [ -n "$pid" ] || continue
        for _ in $(seq 1 60); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        kill -9 "$pid" 2>/dev/null || true
    done
    for d in "$RUN_DIR" "$TAP_DIR"; do
        for p in $(ps -eo pid=,args= | awk -v d="$d/bus/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
        for p in $(ps -eo pid=,args= | awk -v d="$d/virtiofsd/" 'index($0,d){print $1}'); do kill "$p" 2>/dev/null || true; done
    done
    ip link del "$BRIDGE" 2>/dev/null || true
}
trap cleanup EXIT

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -o IdentitiesOnly=yes -o LogLevel=ERROR)
ssh_ok() { # key port host cmd...
    local key="$1" port="$2" host="$3"; shift 3
    ssh -i "$key" "${SSH_OPTS[@]}" -p "$port" "root@$host" "$@" 2>/dev/null
}

echo "=== Part 1: user-mode networking + hostfwd SSH ==="
"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null 2>&1 || true
sleep 0.3
rm -rf "$RUN_DIR"
mkdir -p "$RUN_DIR/config-share" "$RUN_DIR/ssh"
ssh-keygen -t ed25519 -N "" -f "$RUN_DIR/ssh/id_ed25519" -q
export ROOT_PASSWORD="${ROOT_PASSWORD:-$(openssl rand -hex 6)}"
"$ROOT/scripts/make_alpine_vms.sh" "$RUN_DIR" 9 >/dev/null
cp "$CFG" "$RUN_DIR/config-share/"
cp "$ROOT/zig-out/bin/zvmmctl" "$RUN_DIR/config-share/zvmmctl"
chmod +x "$RUN_DIR/config-share/zvmmctl"
ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$CFG" </dev/null > "$RUN_DIR/vmm.log" 2>&1 &
VMM_PID=$!

for _ in $(seq 1 120); do
    [ -f "$RUN_DIR/logs/vm0-serial.log" ] && grep -aq 'login:' "$RUN_DIR/logs/vm0-serial.log" && break
    sleep 0.25
done
grep -q 'login:' "$RUN_DIR/logs/vm0-serial.log" || { echo "FAIL vm0 did not boot" >&2; exit 1; }

out=""
for _ in $(seq 1 40); do
    out=$(ssh_ok "$RUN_DIR/ssh/id_ed25519" 2201 127.0.0.1 'echo NET_OK; hostname; ip -4 -o addr show eth0 | awk "{print \$4}"') && break
    sleep 0.5
done
echo "$out" | grep -q '^NET_OK$' || { echo "FAIL SSH to vm0 via hostfwd :2201" >&2; echo "$out" >&2; exit 1; }
echo "$out" | grep -q '^alpine-vm0$' || { echo "FAIL vm0 hostname" >&2; exit 1; }
echo "$out" | grep -q '^10\.0\.2\.15/24$' || { echo "FAIL vm0 DHCP address (got: $out)" >&2; exit 1; }
echo "PASS user-net vm0: SSH root@127.0.0.1:2201 works, eth0=10.0.2.15/24"

out5=$(ssh_ok "$RUN_DIR/ssh/id_ed25519" 2206 127.0.0.1 'hostname; ip -4 -o addr show eth0 | awk "{print \$4}"')
echo "$out5" | grep -q '^alpine-vm5$' || { echo "FAIL SSH vm5 :2206 (got: $out5)" >&2; exit 1; }
echo "PASS user-net vm5: SSH :2206 reaches alpine-vm5 (per-VM hostfwd ports)"

# guest -> host via slirp: ping the host alias 10.0.2.2
ping_out=$(ssh_ok "$RUN_DIR/ssh/id_ed25519" 2201 127.0.0.1 'ping -c 1 -W 2 10.0.2.2 2>&1 | tail -2' || true)
echo "$ping_out" | grep -q '1 packets received' && echo "PASS user-net guest->host ICMP (10.0.2.2)" || echo "WARN guest->host ICMP not confirmed: $ping_out"

# admin VM network + control port
"$ZVMMCTL" --run-dir "$RUN_DIR" start admin >/dev/null
adm=0
for _ in $(seq 1 80); do [ -f "$RUN_DIR/config-share/admin-ctl-ok.txt" ] && adm=1 && break; sleep 0.25; done
[ "$adm" = 1 ] || { echo "FAIL admin control test" >&2; exit 1; }
adm_out=""
for _ in $(seq 1 30); do
    adm_out=$(ssh_ok "$RUN_DIR/ssh/id_ed25519" 2210 127.0.0.1 'hostname') && break
    sleep 0.5
done
[ "$adm_out" = "alpine-admin" ] || { echo "FAIL SSH admin :2210 (got: $adm_out)" >&2; exit 1; }
grep -q '^ping_reply=ok$' "$RUN_DIR/config-share/admin-ping.txt" || { echo "FAIL admin control ping" >&2; exit 1; }
[ ! -f "$RUN_DIR/config-share/admin-error.txt" ] || { echo "FAIL admin zvmmctl error" >&2; cat "$RUN_DIR/config-share/admin-error.txt" >&2; exit 1; }
echo "PASS admin VM: SSH :2210 works and guest zvmmctl --port ping ok"
"$ZVMMCTL" --run-dir "$RUN_DIR" stop admin >/dev/null

"$ZVMMCTL" --run-dir "$RUN_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do kill -0 "$VMM_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$VMM_PID" 2>/dev/null && { echo "FAIL user-net VMM did not exit" >&2; exit 1; }
VMM_PID=""
sleep 0.3

echo "=== Part 2: tap + vhost-net + bridge (static IP via cloud-init) ==="
"$ZVMMCTL" --run-dir "$TAP_DIR" shutdown >/dev/null 2>&1 || true
rm -rf "$TAP_DIR"
mkdir -p "$TAP_DIR/ssh"
ssh-keygen -t ed25519 -N "" -f "$TAP_DIR/ssh/id_ed25519" -q
SSHKEY=$(cat "$TAP_DIR/ssh/id_ed25519.pub")
qemu-img create -f qcow2 -F qcow2 -b "$BASE" "$TAP_DIR/disk.qcow2" >/dev/null
TMP="$(mktemp -d)"
cat > "$TMP/user-data" <<EOF
#cloud-config
hostname: alpine-netvm
chpasswd:
  expire: false
  list: |
    root:${ROOT_PASSWORD}
ssh_pwauth: true
disable_root: false
users:
  - name: root
    lock_passwd: false
    shell: /bin/ash
    ssh_authorized_keys:
      - $SSHKEY
EOF
cat > "$TMP/meta-data" <<'EOF'
instance-id: zvmm-netvm-0001
local-hostname: alpine-netvm
EOF
cat > "$TMP/network-config" <<'EOF'
version: 2
ethernets:
  eth0:
    match:
      name: "e*"
    addresses:
      - 10.99.0.2/24
    routes:
      - to: default
        via: 10.99.0.1
    nameservers:
      addresses: [10.99.0.1]
EOF
cloud-localds -N "$TMP/network-config" "$TAP_DIR/seed.iso" "$TMP/user-data" "$TMP/meta-data"
rm -rf "$TMP"
cat > "$TAP_DIR/vm.toml" <<EOF
[system]
run_dir = "$TAP_DIR"
memory_budget = "1G"
bridge = "$BRIDGE"
qemu = "qemu-system-x86_64"
dbus_daemon = "dbus-daemon"
virtiofsd = "/usr/libexec/virtiofsd"

[[vm]]
name = "netvm"
memory = "384M"
vcpus = 1
video = "virtio-2d"
disk = "$TAP_DIR/disk.qcow2"
disk_if = "virtio"
cdrom = "$TAP_DIR/seed.iso"
serial = true
autostart = true
grid = true
network = "tap"
EOF
ip link del "$BRIDGE" 2>/dev/null || true
ip link add "$BRIDGE" type bridge
ip addr add 10.99.0.1/24 dev "$BRIDGE"
ip link set "$BRIDGE" up
ZVMM_SHUTDOWN_GRACE_MS=300 setsid "$VMM_BIN" --config "$TAP_DIR/vm.toml" </dev/null > "$TAP_DIR/vmm.log" 2>&1 &
TAP_PID=$!

for _ in $(seq 1 120); do
    [ -f "$TAP_DIR/logs/netvm-serial.log" ] && grep -aq 'login:' "$TAP_DIR/logs/netvm-serial.log" && break
    sleep 0.25
done
grep -q 'login:' "$TAP_DIR/logs/netvm-serial.log" || { echo "FAIL netvm did not boot" >&2; cat "$TAP_DIR/vmm.log" >&2; exit 1; }

# host tap device must exist and be attached to the bridge
ip -d link show zvmm-netvm 2>/dev/null | grep -q 'master zvmm-br0' || { echo "FAIL zvmm-netvm not attached to $BRIDGE" >&2; ip -d link show zvmm-netvm >&2 || true; exit 1; }
grep -q 'ip link set dev "\$1" master zvmm-br0 up' "$TAP_DIR/zvmm-ifup.sh" || { echo "FAIL ifup script missing bridge command" >&2; exit 1; }
echo "PASS tap: QEMU tap zvmm-netvm attached to bridge $BRIDGE via generated ifup script"

out=""
for _ in $(seq 1 40); do
    out=$(ssh -i "$TAP_DIR/ssh/id_ed25519" "${SSH_OPTS[@]}" "root@10.99.0.2" 'echo TAP_OK; hostname; ip -4 -o addr show eth0 | awk "{print \$4}"') && break
    sleep 0.5
done
echo "$out" | grep -q '^TAP_OK$' || { echo "FAIL SSH over tap to 10.99.0.2" >&2; echo "$out" >&2; exit 1; }
echo "$out" | grep -q '^alpine-netvm$' || { echo "FAIL tap guest hostname" >&2; exit 1; }
echo "$out" | grep -q '^10\.99\.0\.2/24$' || { echo "FAIL tap guest static IP (got: $out)" >&2; exit 1; }
ping_out=$(ssh -i "$TAP_DIR/ssh/id_ed25519" "${SSH_OPTS[@]}" "root@10.99.0.2" 'ping -c 1 -W 2 10.99.0.1 2>&1 | tail -2' || true)
echo "$ping_out" | grep -q '1 packets received' || { echo "FAIL guest->host ping over bridge" >&2; echo "$ping_out" >&2; exit 1; }
echo "PASS tap: SSH root@10.99.0.2 works, eth0=10.99.0.2/24, guest can ping host 10.99.0.1"

"$ZVMMCTL" --run-dir "$TAP_DIR" shutdown >/dev/null
for _ in $(seq 1 80); do kill -0 "$TAP_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$TAP_PID" 2>/dev/null && { echo "FAIL tap VMM did not exit" >&2; exit 1; }
TAP_PID=""
sleep 0.3
if ip link show zvmm-netvm >/dev/null 2>&1; then echo "FAIL tap interface still exists after shutdown" >&2; exit 1; fi
echo "PASS tap: tap interface removed automatically when QEMU exits"

ip link del "$BRIDGE" 2>/dev/null || true
sleep 0.2
if pgrep -x zvmm-vmm >/dev/null || pgrep -x virtiofsd >/dev/null || pgrep -f '^qemu-system-x86_64 ' >/dev/null; then
    echo "FAIL leftover processes after network tests" >&2; pgrep -a -f 'qemu-system-x86_64|zvmm-vmm|virtiofsd' >&2; exit 1
fi
echo "PASS clean shutdown after network tests"
