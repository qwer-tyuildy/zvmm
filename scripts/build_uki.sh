#!/bin/bash
# Build the zvmm appliance with dm-verity rootfs:
#   - rootfs-a.sqsh / rootfs-b.sqsh : read-only squashfs rootfs (A/B slots)
#     with verity hash trees rootfs-{a,b}.hash
#   - initramfs.img : minimal busybox + veritysetup + dm-verity modules + /init
#   - zvmm-uki-a.efi / zvmm-uki-b.efi : UKIs with root hash in cmdline
#     (zvmm-uki.efi = slot A, esp.img / esp-b.img have BOOTX64.EFI = slot A/B)
# Layout expected by initramfs: /dev/vdb = rootfs data, /dev/vdc = hash tree
# (ESP is /dev/vda; optional Alpine appdata disk is /dev/vdd).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
KVER="${KVER:-$(uname -r)}"
KERNEL="${KERNEL:-/boot/vmlinuz-$KVER}"
STUB="${STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"
[ -f "$KERNEL" ] || { echo "missing kernel $KERNEL" >&2; exit 1; }
[ -f "$STUB" ] || { echo "missing UKI stub $STUB (install systemd-boot-efi)" >&2; exit 1; }
for b in zvmm zvmm-vmm zvmmctl zvmm-debugd zvmm-plugind; do
    [ -x "$ROOT/zig-out/bin/$b" ] || { echo "build first: zig build -Drelease=true" >&2; exit 1; }
done
for t in ukify mksquashfs veritysetup cpio gzip zstd modprobe mkfs.vfat mmd mcopy; do
    command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }
done

rm -rf "$OUT"
mkdir -p "$OUT"
R="$OUT/rootfs-build"
I="$OUT/initramfs-build"
mkdir -p "$R"/{bin,sbin,usr/bin,usr/sbin,usr/lib,usr/libexec,lib,lib64,etc/zvmm,etc/udhcpc,proc,sys,dev,run,tmp,out,mnt/appdata,mnt/esp,mnt/usb,disks}
mkdir -p "$R/usr/lib/x86_64-linux-gnu/qemu" "$R/usr/share/qemu" "$R/usr/share/seabios" "$R/usr/share/dbus-1" "$R/etc/dbus-1"
mkdir -p "$I"/{bin,sbin,usr/bin,usr/sbin,usr/lib,lib,lib64,proc,sys,dev,run,tmp,root}

collect_libs() {
    for b in "$@"; do
        ldd "$b" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^\//) print $i}'
    done | sort -u
}
copy_lib() { # <root> <lib>
    local root="$1" lib="$2"
    [ -e "$lib" ] || return 0
    mkdir -p "$root$(dirname "$lib")"
    cp -L "$lib" "$root$lib"
}

# ===================== rootfs (read-only squashfs) =====================
# busybox + applets
cp /usr/bin/busybox "$R/bin/busybox"
for app in sh mount umount insmod modprobe mkdir mknod sleep poweroff cat ls echo awk grep cp chmod ln sync dmesg sed uname readlink blkid chroot switch_root printf dd tar gzip sha256sum ip ifconfig udhcpc route wget nc reboot mv stat cut hexdump base64 kill head tail wc sort uniq find xargs ps free df du date tee tr env touch rm rmdir chown ping nslookup id whoami basename dirname sleep hostname; do
    ln -sf busybox "$R/bin/$app"
done
# appliance binaries
cp "$ROOT/zig-out/bin/zvmm" "$R/usr/bin/zvmm"
cp "$ROOT/zig-out/bin/zvmm-vmm" "$R/usr/bin/zvmm-vmm"
cp "$ROOT/zig-out/bin/zvmmctl" "$R/usr/bin/zvmmctl"
cp "$ROOT/zig-out/bin/zvmm-debugd" "$R/usr/bin/zvmm-debugd"
cp "$ROOT/zig-out/bin/zvmm-plugind" "$R/usr/bin/zvmm-plugind"
cp /usr/bin/qemu-img "$R/usr/bin/qemu-img"
# up2k file server (prebuilt static Zig binary); serves ZVMM_DATA/share as root
# set UP2K_BIN to a prebuilt static up2k-server binary, or place it at cache/up2k-server
UP2K_BIN="${UP2K_BIN:-$ROOT/cache/up2k-server}"
[ -x "$UP2K_BIN" ] || { echo "missing up2k-server binary: $UP2K_BIN" >&2; exit 1; }
cp "$UP2K_BIN" "$R/usr/bin/up2k-server"
chmod +x "$R/usr/bin/up2k-server"
mkdir -p "$R/usr/sbin"
cp /usr/sbin/nft "$R/usr/sbin/nft"
mkdir -p "$R/usr/share/fonts/zvmm"
FONT_SRC="${ZVMM_FONT:-$ROOT/cache/fonts/NotoSansMonoCJKsc-Regular.otf}"
if [ -f "$FONT_SRC" ]; then
    cp "$FONT_SRC" "$R/usr/share/fonts/zvmm/cjk.ttc"
elif [ -f /usr/share/fonts/truetype/wqy/wqy-zenhei.ttc ]; then
    cp /usr/share/fonts/truetype/wqy/wqy-zenhei.ttc "$R/usr/share/fonts/zvmm/cjk.ttc"
else
    echo "missing Chinese UI font: $FONT_SRC" >&2
    exit 1
fi
cp "$ROOT/scripts/zvmm-update.sh" "$R/usr/bin/zvmm-update"
if [ -d "$ROOT/scripts/plugin-examples" ]; then
    mkdir -p "$R/usr/share/zvmm/plugin-examples" "$R/usr/share/zvmm/sdk"
    cp -a "$ROOT/scripts/plugin-examples/." "$R/usr/share/zvmm/plugin-examples/"
    cp -a "$ROOT/sdk/zvmm_ui.h" "$ROOT/sdk/zvmm_ui.c" "$R/usr/share/zvmm/sdk/"
    "$ROOT/scripts/build_plugins.sh" "$R/usr/share/zvmm/plugin-examples" >/dev/null
fi
chmod +x "$R/usr/bin/zvmm-update"
cp /usr/bin/dbus-daemon "$R/usr/bin/dbus-daemon"
cp /usr/bin/qemu-system-x86_64 "$R/usr/bin/qemu-system-x86_64"
mkdir -p "$R/usr/libexec"
cp /usr/libexec/virtiofsd "$R/usr/libexec/virtiofsd"
cp -a /usr/share/dbus-1/. "$R/usr/share/dbus-1/"
cp -a /etc/dbus-1/. "$R/etc/dbus-1/" 2>/dev/null || true
cp -a /usr/share/qemu/. "$R/usr/share/qemu/"
cp -a /usr/share/seabios/. "$R/usr/share/seabios/"
cp -a /usr/lib/x86_64-linux-gnu/qemu/. "$R/usr/lib/x86_64-linux-gnu/qemu/"
# QEMU dbus display assert(tex_id) crashes the VM if a display driver briefly
# submits a scanout with tex_id=0 during modeset/driver install.  Route that
# case to the existing export-failure path instead of aborting QEMU.
python3 - "$R/usr/lib/x86_64-linux-gnu/qemu/ui-dbus.so" <<'PYDBUS'
import sys
p = sys.argv[1]
d = bytearray(open(p, 'rb').read())
off = 0x24890
old = bytes.fromhex('0f846330ffff')
new = bytes.fromhex('0f84b2000000')
if d[off:off+6] == old:
    d[off:off+6] = new
    open(p, 'wb').write(d)
elif d[off:off+6] != new:
    raise SystemExit('ui-dbus.so: unexpected code at patch offset')
PYDBUS
printf 'root:x:0:0:root:/root:/bin/sh\nmessagebus:x:101:101:messagebus:/run/dbus:/bin/sh\n' > "$R/etc/passwd"
printf 'root:x:0:\nmessagebus:x:101:\n' > "$R/etc/group"
printf '0123456789abcdef0123456789abcdef\n' > "$R/etc/machine-id"
printf 'NAME=zvmm-appliance\nID=zvmm\nVERSION_ID=0.2\n' > "$R/etc/os-release"
# Wi-Fi / Bluetooth tools + configs (iw, wpa_supplicant, bluez, rfkill)
copy_tool() { local src="$1" dst="$2"; [ -x "$src" ] || return 0; mkdir -p "$R$(dirname "$dst")"; cp -L "$src" "$R$dst"; chmod +x "$R$dst"; }
copy_tool /usr/sbin/iw /usr/sbin/iw
copy_tool /usr/sbin/wpa_supplicant /usr/sbin/wpa_supplicant
copy_tool /usr/sbin/wpa_cli /usr/sbin/wpa_cli
copy_tool /usr/sbin/rfkill /usr/sbin/rfkill
copy_tool /usr/bin/wpa_passphrase /usr/bin/wpa_passphrase
copy_tool /usr/bin/bluetoothctl /usr/bin/bluetoothctl
copy_tool /usr/bin/btmgmt /usr/bin/btmgmt
copy_tool /usr/bin/hciconfig /usr/bin/hciconfig
copy_tool /usr/bin/hcitool /usr/bin/hcitool
copy_tool /usr/bin/btmon /usr/bin/btmon
copy_tool /usr/bin/l2ping /usr/bin/l2ping
copy_tool /usr/bin/sdptool /usr/bin/sdptool
copy_tool /usr/bin/rfcomm /usr/bin/rfcomm
copy_tool /usr/bin/gatttool /usr/bin/gatttool
copy_tool /usr/bin/obexctl /usr/bin/obexctl
# Interactive terminal utilities (nano/curl/htop) + terminal database / CA / syntax
copy_tool /usr/bin/nano /usr/bin/nano
copy_tool /usr/bin/curl /usr/bin/curl
copy_tool /usr/bin/htop /usr/bin/htop
if [ -d /usr/share/terminfo ]; then mkdir -p "$R/usr/share/terminfo"; cp -a /usr/share/terminfo/. "$R/usr/share/terminfo/"; fi
if [ -d /usr/share/nano ]; then mkdir -p "$R/usr/share/nano"; cp -a /usr/share/nano/. "$R/usr/share/nano/"; fi
if [ -f /etc/ssl/certs/ca-certificates.crt ]; then mkdir -p "$R/etc/ssl/certs"; cp -L /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt"; fi
copy_tool /usr/libexec/bluetooth/bluetoothd /usr/libexec/bluetooth/bluetoothd
mkdir -p "$R/usr/sbin"
ln -sfn ../libexec/bluetooth/bluetoothd "$R/usr/sbin/bluetoothd"
mkdir -p "$R/etc/bluetooth" "$R/etc/wpa_supplicant" "$R/var/lib"
cp -a /etc/bluetooth/. "$R/etc/bluetooth/" 2>/dev/null || true
cat > "$R/etc/wpa_supplicant/wpa_supplicant.conf" <<'WPACONF'
ctrl_interface=/run/wpa_supplicant
update_config=1
country=CN
WPACONF
ln -sfn /run "$R/var/run"
ln -sfn /run/bluetooth "$R/var/lib/bluetooth"
# ALSA configuration/plugins for QEMU -audiodev alsa (host sound card mapping)
if [ -d /usr/share/alsa ]; then
    mkdir -p "$R/usr/share/alsa"
    cp -a /usr/share/alsa/. "$R/usr/share/alsa/"
fi
if [ -d /usr/lib/x86_64-linux-gnu/alsa-lib ]; then
    mkdir -p "$R/usr/lib/x86_64-linux-gnu/alsa-lib"
    cp -a /usr/lib/x86_64-linux-gnu/alsa-lib/. "$R/usr/lib/x86_64-linux-gnu/alsa-lib/"
fi
printf 'zvmm\n' > "$R/etc/hostname"
ln -sf /run/resolv.conf "$R/etc/resolv.conf"
printf '%s\n' "${ZVMM_VERSION:-v1}" > "$R/etc/zvmm/version"
# libs: binaries + QEMU loadable modules
for lib in $(collect_libs /usr/bin/busybox /usr/bin/dbus-daemon /usr/bin/qemu-system-x86_64 /usr/bin/qemu-img /usr/libexec/virtiofsd /usr/sbin/nft \
        /usr/sbin/iw /usr/sbin/wpa_supplicant /usr/sbin/wpa_cli /usr/sbin/rfkill /usr/bin/wpa_passphrase \
        /usr/bin/bluetoothctl /usr/bin/btmgmt /usr/bin/hciconfig /usr/bin/hcitool /usr/libexec/bluetooth/bluetoothd \
        /usr/bin/btmon /usr/bin/l2ping /usr/bin/sdptool /usr/bin/rfcomm \
        /usr/bin/nano /usr/bin/curl /usr/bin/htop \
        "$ROOT/zig-out/bin/zvmm" "$ROOT/zig-out/bin/zvmm-vmm"); do
    copy_lib "$R" "$lib"
done
for so in /usr/lib/x86_64-linux-gnu/qemu/*.so; do
    for lib in $(collect_libs "$so"); do copy_lib "$R" "$lib"; done
done
# Mesa EGL/GLES/GBM runtime + DRI driver + GLVND vendor JSON (dlopen'd by zvmm GPU renderer)
MESA_LIBS=(/usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0 /usr/lib/x86_64-linux-gnu/libgbm.so.1            /usr/lib/x86_64-linux-gnu/libEGL.so.1 /usr/lib/x86_64-linux-gnu/libGLESv2.so.2            /usr/lib/x86_64-linux-gnu/libGLdispatch.so.0 /usr/lib/x86_64-linux-gnu/dri/libdril_dri.so            /usr/lib/x86_64-linux-gnu/libGL.so.1 /usr/lib/x86_64-linux-gnu/libGLX.so.0            /usr/lib/x86_64-linux-gnu/libGLX_mesa.so.0 /usr/lib/x86_64-linux-gnu/libvirglrenderer.so.1)
for g in /usr/lib/x86_64-linux-gnu/libgallium-*.so; do [ -e "$g" ] && MESA_LIBS+=("$g"); done
for lib in "${MESA_LIBS[@]}"; do copy_lib "$R" "$lib"; done
for lib in $(collect_libs "${MESA_LIBS[@]}"); do copy_lib "$R" "$lib"; done
mkdir -p "$R/usr/lib/x86_64-linux-gnu/dri" "$R/usr/lib/x86_64-linux-gnu/gbm" "$R/usr/share/glvnd/egl_vendor.d" "$R/usr/share/drirc.d"
cp -a /usr/lib/x86_64-linux-gnu/dri/. "$R/usr/lib/x86_64-linux-gnu/dri/"
cp -a /usr/lib/x86_64-linux-gnu/gbm/. "$R/usr/lib/x86_64-linux-gnu/gbm/" 2>/dev/null || true
cp -a /usr/share/glvnd/egl_vendor.d/. "$R/usr/share/glvnd/egl_vendor.d/"
cp -a /usr/share/drirc.d/. "$R/usr/share/drirc.d/" 2>/dev/null || true
if [ -e /usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0 ]; then
    cp -L /usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0 "$R/usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0.0.0"
    ln -sf libEGL_mesa.so.0.0.0 "$R/usr/lib/x86_64-linux-gnu/libEGL_mesa.so.0"
fi
# rootfs kernel modules (virtio/kvm/drm/virtiofs/vkms)
MODS=(virtio_pci virtio_blk virtio_net virtio_console virtio_gpu virtiofs fuse kvm kvm_intel kvm_amd vkms bridge llc vhost_net nf_tables nf_nat nft_chain_nat nft_masq nf_conntrack nls_iso8859-1 nls_cp437 nls_utf8 vfat fat exfat ntfs3 usb_storage uas xhci_hcd xhci_pci ehci_pci ehci_hcd sd_mod e1000 e1000e igb ixgbe r8169 tg3 atlantic alx cdc_ether usbnet asix ax88179_178a rndis_host hid-generic i915 xe amdgpu nouveau radeon ahci i2c_piix4 snd-hda-codec-generic snd-hda-codec-hdmi snd-hda-codec-nvhdmi snd-hda-codec-atihdmi snd-hda-codec-alc260 snd-hda-codec-alc262 snd-hda-codec-alc268 snd-hda-codec-alc269 snd-hda-codec-alc662 snd-hda-codec-alc680 snd-hda-codec-alc861 snd-hda-codec-alc861vd snd-hda-codec-alc880 snd-hda-codec-alc882 snd-hda-intel iwlwifi iwlmvm rtw88_8822bu btusb bluetooth)
: > "$R/modules.load"
declare -A seen
for m in "${MODS[@]}"; do
    while read -r kw path _rest; do
        [ "$kw" = "insmod" ] || continue
        [ -n "${seen[$path]:-}" ] && continue
        seen[$path]=1
        rel="${path#/lib/modules/$KVER/}"
        dst="$R/lib/modules/$KVER/${rel%.zst}"
        mkdir -p "$(dirname "$dst")"
        case "$path" in
            *.zst) zstd -d -q -c "$path" > "$dst" ;;
            *.xz) xz -d -c "$path" > "$dst" ;;
            *) cp "$path" "$dst" ;;
        esac
        echo "/lib/modules/$KVER/${rel%.zst}" >> "$R/modules.load"
    done < <(modprobe --show-depends "$m" 2>/dev/null || true)
done
[ -s "$R/modules.load" ] || { echo "no rootfs kernel modules collected" >&2; exit 1; }
# common NIC + GPU firmware for real hardware
for fw in rtl_nic tigon i915 xe amdgpu nvidia radeon; do
    if [ -d "/lib/firmware/$fw" ]; then
        mkdir -p "$R/lib/firmware/$fw"
        cp -a "/lib/firmware/$fw/." "$R/lib/firmware/$fw/"
    fi
done
# Extra hardware support: Intel 7260 Wi-Fi, Realtek 8822BU USB Wi-Fi, regulatory db.
copy_fw_file() { # <src> <dst>
    local src="$1" dst="$2"
    [ -e "$src" ] || return 0
    mkdir -p "$(dirname "$dst")"
    case "$src" in
        *.zst) zstd -d -q -c "$src" > "$dst" ;;
        *.xz)  xz -d -c "$src" > "$dst" ;;
        *)     cp -L "$src" "$dst" ;;
    esac
}
IWL_FW=/lib/firmware/intel/iwlwifi/iwlwifi-7260-17.ucode.zst
[ -e "$IWL_FW" ] || IWL_FW=/lib/firmware/iwlwifi-7260-17.ucode.zst
copy_fw_file "$IWL_FW" "$R/lib/firmware/iwlwifi-7260-17.ucode"
for f in /lib/firmware/rtw88/*.bin.zst /lib/firmware/rtw88/*.bin; do
    [ -e "$f" ] || continue
    b=$(basename "$f"); b=${b%.zst}
    copy_fw_file "$f" "$R/lib/firmware/rtw88/$b"
done
for f in /lib/firmware/regulatory.db /lib/firmware/regulatory.db.p7s; do
    copy_fw_file "$f" "$R/lib/firmware/$(basename "$f")"
done
# inner test VM disks + boot-mode config
TMPDISKS="$(mktemp -d)"
"$ROOT/scripts/make_disks.sh" "$TMPDISKS" 9 >/dev/null
for i in $(seq 0 8); do cp "$TMPDISKS/disk-$i.img" "$R/disks/disk-$i.img"; done
rm -rf "$TMPDISKS"
cat > "$R/etc/zvmm/uki.toml" <<'TOML'
[system]
run_dir = "/run/zvmm"
memory_budget = "2G"
accel = "auto"
qemu = "/usr/bin/qemu-system-x86_64"
dbus_daemon = "/usr/bin/dbus-daemon"
virtiofsd = "/usr/libexec/virtiofsd"
bridge = "br0"
TOML
for i in $(seq 0 8); do
cat >> "$R/etc/zvmm/uki.toml" <<TOML

[[vm]]
name = "vm$i"
memory = "128M"
vcpus = 1
video = "vga"
disk = "/run/disks/disk-$i.img"
disk_if = "ide"
autostart = true
grid = true
TOML
done

cat > "$R/etc/udhcpc/default.script" <<'UDHCPC'
#!/bin/busybox sh
case "$1" in
    bound|renew)
        if [ -n "$mask" ] && [ "${mask#*.}" = "$mask" ]; then
            /bin/busybox ip addr add "$ip/$mask" dev "$interface" 2>/dev/null || true
            /bin/busybox ip link set "$interface" up 2>/dev/null || true
        else
            /bin/busybox ifconfig "$interface" "$ip" netmask "${mask:-255.255.255.0}" up
        fi
        if [ -n "$router" ]; then
            set -- $router
            /bin/busybox route add default gw "$1" dev "$interface" 2>/dev/null
        fi
        if [ -n "$dns" ]; then
            : > /run/resolv.conf
            for s in $dns; do
                echo "nameserver $s" >> /run/resolv.conf
            done
        elif [ ! -s /run/resolv.conf ]; then
            echo "nameserver 223.5.5.5" > /run/resolv.conf
            echo "nameserver 8.8.8.8" >> /run/resolv.conf
        fi
        /bin/busybox touch /run/dhcp-ready
        ;;
esac
UDHCPC
chmod +x "$R/etc/udhcpc/default.script"

mkdir -p "$R/usr/sbin"
cat > "$R/usr/sbin/zvmm-bridge-up" <<'BRIDGEUP'
#!/bin/busybox sh
# Configure virtual bridge + DHCP + NAT from /mnt/appdata/config/bridge.conf:
#   name=br0 addr=192.168.100.1/24 pool_start=192.168.100.100 pool_end=192.168.100.199
#   lease=86400 dns=223.5.5.5 nat=1 uplink=auto
BR="${1:-}"
CONF=/mnt/appdata/config/bridge.conf
ADDR=192.168.100.1/24
POOL_START=192.168.100.100
POOL_END=192.168.100.199
LEASE=86400
BR_DNS=""
NAT_EN=1
UPLINK=""
if [ -f "$CONF" ]; then
    while read -r line; do
        line=$(/bin/busybox printf '%s' "$line" | /bin/busybox tr -d '\r')
        case "$line" in ''|'#'*) continue ;; esac
        k=${line%%=*}
        [ "$k" = "$line" ] && continue
        v=${line#*=}
        case "$k" in
            name) [ -n "$v" ] && BR="$v" ;;
            addr) [ -n "$v" ] && ADDR="$v" ;;
            pool_start) [ -n "$v" ] && POOL_START="$v" ;;
            pool_end) [ -n "$v" ] && POOL_END="$v" ;;
            lease) [ -n "$v" ] && LEASE="$v" ;;
            dns) BR_DNS="$v" ;;
            nat) case "$v" in 0|off|no|false) NAT_EN=0 ;; *) NAT_EN=1 ;; esac ;;
            uplink) UPLINK="$v" ;;
        esac
    done < "$CONF"
fi
[ -n "$BR" ] || BR=br0
case "$BR" in
    ''|*[!A-Za-z0-9._-]*) echo "bridge: invalid name '$BR'" >&2; exit 2 ;;
esac
case "$ADDR" in
    */*) ;;
    *) echo "bridge: invalid addr '$ADDR'" >&2; exit 2 ;;
esac
HOST_IP=${ADDR%/*}
PREFIX=${ADDR#*/}
case "$PREFIX" in ''|*[!0-9]*) echo "bridge: invalid prefix '$PREFIX'" >&2; exit 2 ;; esac
if [ "$PREFIX" -lt 0 ] || [ "$PREFIX" -gt 32 ]; then echo "bridge: invalid prefix '$PREFIX'" >&2; exit 2; fi
OLDIFS=$IFS
IFS=.
set -- $HOST_IP
IFS=$OLDIFS
if [ "$#" -ne 4 ]; then echo "bridge: invalid host ip '$HOST_IP'" >&2; exit 2; fi
O1=$1; O2=$2; O3=$3; O4=$4
IP=$(( (O1 << 24) | (O2 << 16) | (O3 << 8) | O4 ))
if [ "$PREFIX" -eq 0 ]; then
    MASK=0
else
    MASK=$(( ((0xFFFFFFFF >> PREFIX) ^ 0xFFFFFFFF) & 0xFFFFFFFF ))
fi
NET=$(( IP & MASK ))
NETMASK="$(( (MASK >> 24) & 255 )).$(( (MASK >> 16) & 255 )).$(( (MASK >> 8) & 255 )).$(( MASK & 255 ))"
NETWORK="$(( (NET >> 24) & 255 )).$(( (NET >> 16) & 255 )).$(( (NET >> 8) & 255 )).$(( NET & 255 ))"
if ! /bin/busybox ip link show "$BR" >/dev/null 2>&1; then
    if ! /bin/busybox ip link add name "$BR" type bridge 2>/dev/null; then
        if ! /bin/busybox brctl addbr "$BR" 2>/dev/null; then
            echo "bridge: failed to create $BR (missing bridge module?)" >&2
            exit 1
        fi
    fi
    echo "bridge: created $BR"
fi
# Keep the bridge MAC stable across reboots.  Guests use this MAC as their
# default-gateway MAC; Windows NLA creates a new network profile (and shows
# the network discovery prompt) every boot if it changes.
/bin/busybox ip link set dev "$BR" address 02:5a:00:00:00:01 2>/dev/null || true
/bin/busybox ip link set dev "$BR" up 2>/dev/null || true
CUR_ADDR=$(/bin/busybox ip -4 addr show dev "$BR" 2>/dev/null | /bin/busybox awk '/inet /{print $2; exit}')
if [ "$CUR_ADDR" != "$ADDR" ]; then
    /bin/busybox ip addr flush dev "$BR" 2>/dev/null || true
    if ! /bin/busybox ip addr add "$ADDR" dev "$BR" 2>/dev/null; then
        echo "bridge: failed to assign $ADDR to $BR" >&2
        exit 1
    fi
    echo "bridge: assigned $ADDR to $BR"
fi
if [ -z "$BR_DNS" ]; then
    BR_DNS=$(/bin/busybox awk '/^nameserver/{printf "%s ",$2}' /etc/resolv.conf 2>/dev/null)
fi
[ -n "$BR_DNS" ] || BR_DNS=223.5.5.5
BR_DNS=$(/bin/busybox printf '%s' "$BR_DNS" | /bin/busybox tr ',' ' ')
PIDF=/run/udhcpd-$BR.pid
LEASE_FILE=/run/udhcpd-$BR.leases
UCONF=/run/udhcpd-$BR.conf
if [ -f "$PIDF" ]; then
    OLD=$(/bin/busybox cat "$PIDF" 2>/dev/null)
    [ -n "$OLD" ] && /bin/busybox kill "$OLD" 2>/dev/null || true
    /bin/busybox sleep 0.2
fi
/bin/busybox rm -f "$PIDF"
/bin/busybox touch "$LEASE_FILE"
cat > "$UCONF" <<EOF
start $POOL_START
end $POOL_END
interface $BR
lease_file $LEASE_FILE
pidfile $PIDF
opt subnet $NETMASK
opt router $HOST_IP
opt dns $BR_DNS
opt lease $LEASE
EOF
/bin/busybox udhcpd "$UCONF" > /run/udhcpd-$BR.log 2>&1 || true
echo "bridge: udhcpd started on $BR (addr=$ADDR pool=$POOL_START-$POOL_END dns=$BR_DNS)"
echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
if [ "$NAT_EN" = "1" ]; then
    if [ -z "$UPLINK" ] || [ "$UPLINK" = "auto" ]; then
        UPLINK="${ZVMM_UPLINK:-}"
        if [ -z "$UPLINK" ]; then
            UPLINK=$(/bin/busybox ip route 2>/dev/null | /bin/busybox awk '$1=="default"{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!=""){print $(i+1); exit}}')
        fi
    fi
    if [ -n "$UPLINK" ] && [ -x /usr/sbin/nft ]; then
        cat > /run/zvmm-nat.nft <<EOF
table ip zvmm_nat {
    chain postrouting {
        type nat hook postrouting priority 100; policy accept;
        oifname "$UPLINK" ip saddr $NETWORK/$PREFIX masquerade
    }
}
EOF
        /usr/sbin/nft delete table ip zvmm_nat 2>/dev/null || true
        if /usr/sbin/nft -f /run/zvmm-nat.nft 2>/dev/null; then
            echo "bridge: nat masquerade $NETWORK/$PREFIX -> $UPLINK"
        else
            echo "bridge: nft NAT setup failed" >&2
        fi
    else
        echo "bridge: NAT skipped (uplink='$UPLINK' nft_missing=1)"
    fi
else
    /usr/sbin/nft delete table ip zvmm_nat 2>/dev/null || true
    echo "bridge: NAT disabled"
fi
/bin/busybox ip link show "$BR" >/dev/null 2>&1
exit $?
BRIDGEUP
chmod +x "$R/usr/sbin/zvmm-bridge-up"

cat > "$R/sbin/init" <<'ROOTINIT'
#!/bin/busybox sh
/bin/busybox mount -t tmpfs tmpfs /run 2>/dev/null
/bin/busybox mount -t tmpfs tmpfs /tmp 2>/dev/null
printf 'nameserver 223.5.5.5\nnameserver 8.8.8.8\n' > /run/resolv.conf 2>/dev/null
rm -f /run/dhcp-ready 2>/dev/null
/bin/busybox mount -t proc proc /proc 2>/dev/null
/bin/busybox mount -t sysfs sysfs /sys 2>/dev/null
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
/bin/busybox mkdir -p /dev/pts /dev/shm
/bin/busybox grep -q 'devpts /dev/pts devpts' /proc/mounts 2>/dev/null || /bin/busybox mount -t devpts devpts /dev/pts -o gid=5,mode=620,ptmxmode=666 2>/dev/null
/bin/busybox grep -q 'tmpfs /dev/shm tmpfs' /proc/mounts 2>/dev/null || /bin/busybox mount -t tmpfs tmpfs /dev/shm 2>/dev/null
[ -e /dev/ptmx ] || /bin/busybox mknod /dev/ptmx c 5 2 2>/dev/null
/bin/busybox chmod 666 /dev/ptmx 2>/dev/null || true
/bin/busybox grep -q 'devpts /dev/pts devpts' /proc/mounts 2>/dev/null && echo "APPLIANCE: devpts mounted on /dev/pts"
/bin/busybox mkdir -p /mnt/usb
/bin/busybox mount -t tmpfs tmpfs /mnt/usb 2>/dev/null || true
/bin/busybox ip link set lo up 2>/dev/null || true
exec >/dev/console 2>&1
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/tmp
echo "APPLIANCE: init start: $(uname -a)"
SLOT=a
if /bin/busybox grep -q 'zvmm.partname=' /proc/cmdline; then
    case " $(cat /proc/cmdline) " in
        *" zvmm.partname=ZVMM_ROOT_B "*) SLOT=b ;;
        *) SLOT=a ;;
    esac
else
    SLOT=$(cat /etc/zvmm/slot 2>/dev/null || echo a)
fi
VERSION=$(cat /etc/zvmm/version 2>/dev/null || echo unknown)
echo "APPLIANCE: rootfs squashfs dm-verity ro slot=$SLOT version=$VERSION"
while read -r m; do
    [ -n "$m" ] || continue
    if /bin/busybox insmod "$m" 2>/dev/null; then
        echo "APPLIANCE: insmod ok $m"
    else
        echo "APPLIANCE: insmod FAILED $m"
    fi
done < /modules.load
echo "APPLIANCE: modules loaded (virtio/kvm/drm/virtiofs)"
# Mark current slot good on ESP for the boot manager (boot counter cleared).
mkdir -p /mnt/esp
ESP_DEV=""
for u in /sys/class/block/*/uevent; do
    if /bin/busybox grep -q '^PARTNAME=ZVMM_ESP$' "$u" 2>/dev/null; then
        d=${u%/uevent}
        n=${d##*/}
        if [ -b "/dev/$n" ]; then ESP_DEV="/dev/$n"; break; fi
    fi
done
if [ -n "$ESP_DEV" ] && /bin/busybox mount -t vfat "$ESP_DEV" /mnt/esp 2>/dev/null; then
    if [ -d /mnt/esp/EFI/zvmm ]; then
        /bin/busybox printf 'active=%s\npending=-\nremaining=000\n' "$SLOT" > /mnt/esp/EFI/zvmm/state.tmp
        /bin/busybox mv /mnt/esp/EFI/zvmm/state.tmp /mnt/esp/EFI/zvmm/state
        /bin/busybox sync
        echo "APPLIANCE: boot marked good on ESP active=$SLOT version=$VERSION"
    fi
else
    echo "APPLIANCE: no ZVMM_ESP partition to mount (old test layout)"
fi
mkdir -p /out /mnt/appdata
i=0
while [ $i -lt 10 ]; do
    if /bin/busybox mount -t virtiofs hostshare /out 2>/dev/null; then break; fi
    /bin/busybox sleep 0.2
    i=$((i+1))
done
if [ $i -ge 10 ]; then /bin/busybox mount -t tmpfs tmpfs /out 2>/dev/null; fi
echo "APPLIANCE: hostshare mount attempts=$i"
mkdir -p /run/disks
cp /disks/disk-*.img /run/disks/ 2>/dev/null || true
{
    echo "slot=$SLOT"
    echo "version=$VERSION"
    echo "rootfs=squashfs dm-verity ro"
} > /out/uki-slot.txt

MODE=boot
CFG=/etc/zvmm/uki.toml
DATA_DEV=""
for u in /sys/class/block/*/uevent; do
    if grep -q '^PARTNAME=ZVMM_DATA$' "$u" 2>/dev/null; then
        d=${u%/uevent}
        n=${d##*/}
        if [ -b "/dev/$n" ]; then DATA_DEV="/dev/$n"; break; fi
    fi
done
if [ -z "$DATA_DEV" ]; then
    for d in /dev/vdd /dev/vdc /dev/vdb; do
        if [ -b "$d" ] && /bin/busybox blkid "$d" 2>/dev/null | grep -q 'TYPE="ext4"'; then DATA_DEV="$d"; break; fi
    done
fi
FAST=0
KEEPALIVE=0
if [ -n "$DATA_DEV" ] && /bin/busybox mount -t ext4 "$DATA_DEV" /mnt/appdata 2>/dev/null; then
    [ -f /mnt/appdata/fast ] && FAST=1
    [ -f /mnt/appdata/keepalive ] && KEEPALIVE=1
    /bin/busybox mkdir -p /mnt/appdata/config /mnt/appdata/config/etc /mnt/appdata/share
    ALPINE_CFG=""
    if [ -f /mnt/appdata/config/zvmm.toml ]; then
        ALPINE_CFG=/mnt/appdata/config/zvmm.toml
    elif [ -f /mnt/appdata/config/uki-alpine.toml ]; then
        ALPINE_CFG=/mnt/appdata/config/uki-alpine.toml
    elif [ -f /mnt/appdata/uki-alpine.toml ]; then
        ALPINE_CFG=/mnt/appdata/uki-alpine.toml
    fi
    # migrate legacy config into ZVMM_DATA/config/zvmm.toml
    if [ ! -f /mnt/appdata/config/zvmm.toml ] && [ -f /mnt/appdata/uki-alpine.toml ]; then
        if /bin/busybox cp /mnt/appdata/uki-alpine.toml /mnt/appdata/config/zvmm.toml 2>/dev/null; then
            ALPINE_CFG=/mnt/appdata/config/zvmm.toml
            echo "APPLIANCE: migrated legacy uki-alpine.toml -> config/zvmm.toml"
        fi
    fi
    if [ -n "$ALPINE_CFG" ] && [ "$FAST" != 1 ]; then
        MODE=alpine
        CFG=$ALPINE_CFG
    fi
fi
case " $(cat /proc/cmdline) " in
    *" zvmm.keepalive=1 "*) KEEPALIVE=1 ;;
esac
echo "$MODE" > /out/uki-mode.txt
echo "APPLIANCE: fast=$FAST keepalive=$KEEPALIVE"
if [ "$MODE" = "alpine" ] && [ -n "$DATA_DEV" ]; then
    {
        echo "data_dev=$DATA_DEV"
        echo "host_marker=$(cat /mnt/appdata/host-marker.txt 2>/dev/null)"
        n=$(cat /mnt/appdata/boot-count 2>/dev/null || echo 0)
        n=$((n + 1))
        echo "$n" > /mnt/appdata/boot-count
        echo "boot_count=$n"
    } > /out/uki-data.txt
fi
echo "APPLIANCE: mode=$MODE config=$CFG"
# Optional /etc overrides from ZVMM_DATA/config/etc (tmpfs overlay; rootfs stays read-only).
if [ -n "$DATA_DEV" ] && [ -d /mnt/appdata/config/etc ]; then
    if [ -n "$(/bin/busybox ls -A /mnt/appdata/config/etc 2>/dev/null | /bin/busybox head -n 1)" ]; then
        /bin/busybox rm -rf /run/etc-orig
        /bin/busybox mkdir -p /run/etc-orig
        /bin/busybox cp -a /etc/. /run/etc-orig/ 2>/dev/null
        if /bin/busybox mount -t tmpfs tmpfs /etc; then
            /bin/busybox cp -a /run/etc-orig/. /etc/ 2>/dev/null
            /bin/busybox cp -a /mnt/appdata/config/etc/. /etc/ 2>/dev/null
            echo "APPLIANCE: applied /etc overlay from ZVMM_DATA/config/etc"
            if [ -f /etc/hostname ]; then
                /bin/busybox hostname -F /etc/hostname 2>/dev/null || true
            fi
        fi
    fi
fi
if [ -f /etc/hostname ]; then
    /bin/busybox hostname -F /etc/hostname 2>/dev/null || true
fi
echo "APPLIANCE: hostname=$(cat /proc/sys/kernel/hostname 2>/dev/null)"
ls -l /dev/kvm /dev/dri 2>&1 > /out/uki-dev.txt
cat /out/uki-dev.txt
# Bring up first non-lo interface with DHCP, then start the port-1234 debug server.
NETIF=""
for n in /sys/class/net/*; do
    b=${n##*/}
    case "$b" in lo) ;; *) NETIF="$b"; break ;; esac
done
if [ -n "$NETIF" ]; then
    /bin/busybox ip link set "$NETIF" up 2>/dev/null
    NET_MODE=dhcp; NET_ADDR=""; NET_GW=""; NET_DNS=""
    if [ -f /mnt/appdata/config/network.conf ]; then
        while IFS='=' read -r nk nv; do
            case "$nk" in
                mode) NET_MODE="$nv" ;;
                iface) [ -n "$nv" ] && NETIF="$nv" ;;
                addr) NET_ADDR="$nv" ;;
                gw) NET_GW="$nv" ;;
                dns) NET_DNS="$nv" ;;
            esac
        done < /mnt/appdata/config/network.conf
    fi
    if [ "$NET_MODE" = "static" ] && [ -n "$NET_ADDR" ]; then
        /bin/busybox ip link set dev "$NETIF" up 2>/dev/null
        /bin/busybox ip addr flush dev "$NETIF" 2>/dev/null
        /bin/busybox ip addr add "$NET_ADDR" dev "$NETIF" 2>/dev/null
        /bin/busybox ip link set dev "$NETIF" up 2>/dev/null
        [ -n "$NET_GW" ] && /bin/busybox ip route replace default via "$NET_GW" dev "$NETIF" 2>/dev/null
        if [ -n "$NET_DNS" ]; then
            : > /run/resolv.conf
            for _d in $(printf '%s' "$NET_DNS" | /bin/busybox tr ',' ' '); do echo "nameserver $_d" >> /run/resolv.conf; done
        else
            echo "nameserver 223.5.5.5" > /run/resolv.conf
        fi
        /bin/busybox touch /run/dhcp-ready
        echo "APPLIANCE: static network $NETIF $NET_ADDR gw=$NET_GW dns=$NET_DNS"
    else
        ( /bin/busybox udhcpc -i "$NETIF" -n -q -t 5 -T 1 -s /etc/udhcpc/default.script > /run/udhcpc.log 2>&1 & )
        echo "APPLIANCE: network interface=$NETIF dhcp started"
    fi
else
    echo "APPLIANCE: no network interface found"
fi
# Optional additional host interfaces managed by the network plugin (interfaces.conf).
IFCFG=/mnt/appdata/config/interfaces.conf
if [ -f "$IFCFG" ]; then
    if [ ! -f /run/udhcpc-noroute.script ]; then
        printf '%s\n' '#!/bin/busybox sh' 'case "$1" in' ' bound|renew)' '  if [ -n "$mask" ] && [ "${mask#*.}" = "$mask" ]; then /bin/busybox ip addr add "$ip/$mask" dev "$interface" 2>/dev/null || true; else /bin/busybox ifconfig "$interface" "$ip" netmask "${mask:-255.255.255.0}" up 2>/dev/null || true; fi' '  /bin/busybox ip link set "$interface" up 2>/dev/null || true ;;' 'esac' > /run/udhcpc-noroute.script
        /bin/busybox chmod +x /run/udhcpc-noroute.script
    fi
    IFNAMES=$(/bin/busybox sed -n 's/^if\.\([^.]*\)\.mode=.*/\1/p' "$IFCFG" | /bin/busybox sort -u)
    for _dev in $IFNAMES; do
        case "$_dev" in ""|*[!A-Za-z0-9._-]*) continue ;; esac
        [ "$_dev" = "$NETIF" ] && continue
        _mode=$(/bin/busybox grep "^if\.$_dev\.mode=" "$IFCFG" 2>/dev/null | /bin/busybox tail -1 | /bin/busybox cut -d= -f2-)
        _addr=$(/bin/busybox grep "^if\.$_dev\.addr=" "$IFCFG" 2>/dev/null | /bin/busybox tail -1 | /bin/busybox cut -d= -f2-)
        case "$_mode" in
            static)
                case "$_addr" in ""|*[!0-9./]*) ;; *) /bin/busybox ip link set dev "$_dev" up 2>/dev/null; /bin/busybox ip addr flush dev "$_dev" 2>/dev/null; /bin/busybox ip addr add "$_addr" dev "$_dev" 2>/dev/null; /bin/busybox ip link set dev "$_dev" up 2>/dev/null ;; esac
                ;;
            dhcp)
                /bin/busybox ip link set dev "$_dev" up 2>/dev/null
                ( /bin/busybox udhcpc -i "$_dev" -n -q -t 5 -T 1 -s /run/udhcpc-noroute.script > /run/udhcpc-$_dev.log 2>&1 & )
                ;;
        esac
    done
    echo "APPLIANCE: applied additional interfaces: $(printf '%s ' $IFNAMES)"
fi
# zvmm-debugd (port 1234) is enabled by default; the UI Debug button can still
# stop/start it on demand via zvmm_debugd_stop()/zvmm_debugd_start().
/usr/bin/zvmm-debugd --port 1234 > /run/zvmm-debugd.log 2>&1 &
echo "APPLIANCE: debugd started on port 1234"
# Dynamic plugin host: user-space plugins live on the persistent data disk.
/bin/busybox mkdir -p /run/zvmm /mnt/appdata/plugins /mnt/appdata/logs/plugins 2>/dev/null || true
/usr/bin/zvmm-plugind --plugins-dir /mnt/appdata/plugins --socket /run/zvmm/plugin.sock \
    --log-dir /mnt/appdata/logs/plugins > /run/zvmm-plugind.log 2>&1 &
PLUGIND_PID=$!
echo "APPLIANCE: plugind started pid=$PLUGIND_PID"


# up2k file server: disabled by default; started from UI (文件管理 -> 启动up2k-server)
echo "APPLIANCE: up2k fileserver disabled by default (start from file manager)"
# System D-Bus + Bluetooth daemon (for bluetoothctl/hciconfig) and wpa_supplicant runtime dir.
/bin/busybox mkdir -p /run/dbus /run/bluetooth /run/wpa_supplicant
/bin/busybox chown 101:101 /run/dbus 2>/dev/null || true
if [ -x /usr/bin/dbus-daemon ] && [ -x /usr/libexec/bluetooth/bluetoothd ]; then
    /usr/bin/dbus-daemon --system --fork > /out/uki-dbus-system.log 2>&1 || true
    /bin/busybox sleep 0.2
    /usr/libexec/bluetooth/bluetoothd -n > /out/uki-bluetoothd.log 2>&1 &
    echo "APPLIANCE: system dbus + bluetoothd started"
fi
# UI timing: UI is always started immediately; alpine snapshot is delayed so VMs can finish booting.
if [ "$MODE" = "alpine" ]; then
    UI_DUR=16000
    UI_SNAP=15000
elif [ "$FAST" = 1 ]; then
    UI_DUR=2000
    UI_SNAP=1500
else
    UI_DUR=7000
    UI_SNAP=6000
fi
if [ "$KEEPALIVE" = 1 ]; then
    UI_DUR=0
fi
# Pick DRM card: prefer real GPU (i915/xe/amdgpu/nouveau/radeon), then virtio_gpu, simpledrm, vkms.
DRM_CARD=""
DRM_DRV=""
for drv in i915 xe amdgpu nouveau radeon virtio_gpu simpledrm vkms; do
    for d in /sys/class/drm/card[0-9]*; do
        [ -d "$d" ] || continue
        case "$(basename "$d")" in card[0-9]|card[0-9][0-9]) ;; *) continue ;; esac
        cur=$(basename "$(readlink "$d/device/driver" 2>/dev/null)" 2>/dev/null)
        devpath=$(readlink "$d/device" 2>/dev/null)
        case "$devpath" in
            *vkms*|*faux*) cur=vkms ;;
            *simple-framebuffer*) cur=simpledrm ;;
            *virtio*) cur=virtio_gpu ;;
        esac
        [ "$cur" = "$drv" ] || continue
        hasmode=0
        for m in "$d"-*/modes; do
            [ -s "$m" ] && hasmode=1 && break
        done
        if [ "$hasmode" = 1 ]; then
            DRM_CARD="/dev/dri/$(basename "$d")"
            DRM_DRV="$cur"
            break 2
        fi
    done
done
[ -n "$DRM_CARD" ] || { DRM_CARD=/dev/dri/card0; DRM_DRV=fallback; }
phase() {
    read U _ < /proc/uptime 2>/dev/null || U=0
    echo "$1=$U" >> /out/uki-timing.txt 2>/dev/null
}
: > /out/uki-timing.txt
phase phase_start
# Keep the host CPU at full frequency: the UI compositor and QEMU (2D guest
# scanning/cursor updates) are latency-sensitive, and schedutil keeps this
# low-load appliance around 1.7 GHz instead of its 3.9 GHz ceiling.
for _g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    if [ -w "$_g" ]; then echo performance > "$_g" 2>/dev/null || true; fi
done
echo "APPLIANCE: using DRM card=$DRM_CARD driver=$DRM_DRV"
SCREEN_RES=1920x1080
CARD_BASE=${DRM_CARD##*/}
for m in /sys/class/drm/$CARD_BASE-*/modes; do
    [ -s "$m" ] || continue
    first=$(head -n 1 "$m" 2>/dev/null)
    case "$first" in [0-9]*x[0-9]*) SCREEN_RES=$first; break ;; esac
done
echo "APPLIANCE: screen_res=$SCREEN_RES"
FONT=/usr/share/fonts/zvmm/cjk.ttc
if [ -f /mnt/appdata/config/font.otf ]; then FONT=/mnt/appdata/config/font.otf
elif [ -f /mnt/appdata/config/font.ttf ]; then FONT=/mnt/appdata/config/font.ttf
elif [ -f /mnt/appdata/config/font.ttc ]; then FONT=/mnt/appdata/config/font.ttc
fi
echo "APPLIANCE: ui font=$FONT config=$CFG"
echo "APPLIANCE: starting UI first (drm=$DRM_CARD duration=$UI_DUR snap=$UI_SNAP)"
if [ "$UI_DUR" = "0" ]; then
    (
    while true; do
        /usr/bin/zvmm --run-dir /run/zvmm --drm "$DRM_CARD" --config "$CFG" --font "$FONT" \
            --duration-ms 0 --snapshot $UI_SNAP:/out/uki-ui.ppm > /out/uki-ui.log 2>&1
        echo "APPLIANCE: UI exited (rc=$?), restarting in 1s" >> /out/uki-ui.log
        /bin/busybox sleep 1
    done
    ) &
    UI_PID=$!
else
    /usr/bin/zvmm --run-dir /run/zvmm --drm "$DRM_CARD" --config "$CFG" --font "$FONT" \
        --duration-ms $UI_DUR --snapshot $UI_SNAP:/out/uki-ui.ppm > /out/uki-ui.log 2>&1 &
    UI_PID=$!
fi
i=0
while [ $i -lt 80 ]; do
    /bin/busybox grep -q 'zvmm: UI ready' /out/uki-ui.log 2>/dev/null && break
    kill -0 "$UI_PID" 2>/dev/null || break
    /bin/busybox sleep 0.1
    i=$((i+1))
done
phase ui_ready
echo "APPLIANCE: UI ready before VMM (waited=${i}x0.1s)"
# Ensure host DHCP DNS is written before VMM starts so QEMU slirp DNS has upstream nameservers
if [ -n "$NETIF" ]; then
    i=0
    while [ ! -f /run/dhcp-ready ] && [ $i -lt 50 ]; do
        /bin/busybox sleep 0.1
        i=$((i+1))
    done
    echo "APPLIANCE: dhcp wait=${i}x0.1s resolv=$(cat /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"
fi
# Virtual bridge + DHCP + NAT (reads ZVMM_DATA/config/bridge.conf if present).
if [ -x /usr/sbin/zvmm-bridge-up ]; then
    ZVMM_UPLINK="$NETIF" /usr/sbin/zvmm-bridge-up >> /out/uki-bridge.log 2>&1 || echo "APPLIANCE: virtual network setup failed (see /out/uki-bridge.log)"
    /bin/busybox tail -5 /out/uki-bridge.log > /out/uki-net.log 2>/dev/null || true
    echo "APPLIANCE: virtual network ready: $(/bin/busybox tail -3 /out/uki-bridge.log 2>/dev/null | /bin/busybox tr '\n' ' ')"
fi
# Start VMM only after UI is running; UI connects/retries in background.
/usr/bin/zvmm-vmm --config "$CFG" --screen-res "$SCREEN_RES" > /out/uki-vmm.log 2>&1 &
VMM_PID=$!
phase vmm_started
echo "APPLIANCE: VMM started after UI (pid=$VMM_PID)"
/bin/busybox sleep 0.3
i=0
while [ $i -lt 120 ]; do
    if /usr/bin/zvmmctl --run-dir /run/zvmm --timeout-ms 2000 ping > /out/uki-ping.txt 2>&1; then
        if [ "$(cat /out/uki-ping.txt)" = "ok" ]; then break; fi
    fi
    /bin/busybox sleep 0.25
    i=$((i+1))
done
phase vmm_ping
echo "APPLIANCE: vmm ping ready after attempts=$i"
/usr/bin/zvmmctl --run-dir /run/zvmm list > /out/uki-list-early.txt 2>&1
if [ "$KEEPALIVE" = 1 ]; then
    i=0
    while [ $i -lt 240 ]; do
        [ -f /out/uki-ui.ppm ] && break
        kill -0 "$UI_PID" 2>/dev/null || break
        /bin/busybox sleep 0.25
        i=$((i+1))
    done
    phase ui_snapshot
    echo "APPLIANCE: UI running in background pid=$UI_PID snapshot_wait=$i"
else
    wait "$UI_PID"
    UI_RC=$?
    phase ui_exit
    echo "APPLIANCE: UI exited rc=$UI_RC"
fi
if [ "$MODE" = "alpine" ]; then
    AUTOSTART=$(/bin/busybox grep -c 'autostart *= *true' "$CFG" 2>/dev/null || true)
    [ -n "$AUTOSTART" ] || AUTOSTART=1
    [ "$AUTOSTART" -ge 1 ] 2>/dev/null || AUTOSTART=1
    n=0
    i=0
    while [ $i -lt 400 ]; do
        n=0
        for j in 0 1 2 3 4 5 6 7 8; do
            f=/run/zvmm/logs/vm$j-serial.log
            if [ -f "$f" ] && grep -q 'login:' "$f"; then n=$((n+1)); fi
        done
        if [ "$n" -ge "$AUTOSTART" ]; then break; fi
        /bin/busybox sleep 0.25
        i=$((i+1))
    done
    phase alpine_login
    echo "APPLIANCE: alpine login prompts=$n (autostart=$AUTOSTART)"
fi
/usr/bin/zvmmctl --run-dir /run/zvmm list > /out/uki-list.txt 2>&1
cp /run/zvmm/logs/vm*-serial.log /out/ 2>/dev/null
cp /run/zvmm/logs/vm*.log /out/ 2>/dev/null
cp /run/zvmm/logs/dbus-*.log /out/ 2>/dev/null
dmesg > /out/uki-dmesg.txt 2>&1
grep -m1 -o 'vmx\|svm' /proc/cpuinfo > /out/uki-cpu.txt 2>&1
if [ "$KEEPALIVE" = 1 ]; then
    if [ "$MODE" = "alpine" ]; then
        # give cloud-init runcmd a moment to finish its shared-dir writes
        /bin/busybox sleep 3
        /bin/busybox sync
    fi
    phase init_done
    echo "APPLIANCE_INIT_DONE"
    echo "APPLIANCE: keepalive enabled, staying up (debugd on by default)"
    while true; do /bin/busybox sleep 3600; done
fi
/usr/bin/zvmmctl --run-dir /run/zvmm shutdown > /out/uki-shutdown.txt 2>&1
/bin/busybox sleep 1
phase init_done
echo "APPLIANCE_INIT_DONE"
/bin/busybox sync
/bin/busybox poweroff -f
while true; do /bin/busybox sleep 1; done
ROOTINIT
chmod +x "$R/sbin/init"

# ===================== minimal initramfs =====================
cp /usr/bin/busybox "$I/bin/busybox"
for app in sh mount umount insmod mkdir mknod sleep poweroff cat ls echo grep sed awk sync uname chroot readlink switch_root; do
    ln -sf busybox "$I/bin/$app"
done
mkdir -p "$I/usr/sbin"
cp /usr/sbin/veritysetup "$I/usr/sbin/veritysetup"
for lib in $(collect_libs /usr/bin/busybox /usr/sbin/veritysetup); do
    copy_lib "$I" "$lib"
done
# dm-verity modules
: > "$I/modules.load"
declare -A seen_i
for m in dm-verity usb-storage uas nvme usbhid evdev ahci nls_iso8859-1 nls_utf8; do
    while read -r kw path _rest; do
        [ "$kw" = "insmod" ] || continue
        [ -n "${seen_i[$path]:-}" ] && continue
        seen_i[$path]=1
        rel="${path#/lib/modules/$KVER/}"
        dst="$I/lib/modules/$KVER/${rel%.zst}"
        mkdir -p "$(dirname "$dst")"
        case "$path" in
            *.zst) zstd -d -q -c "$path" > "$dst" ;;
            *.xz) xz -d -c "$path" > "$dst" ;;
            *) cp "$path" "$dst" ;;
        esac
        echo "/lib/modules/$KVER/${rel%.zst}" >> "$I/modules.load"
    done < <(modprobe --show-depends "$m" 2>/dev/null || true)
done
[ -s "$I/modules.load" ] || { echo "no dm-verity modules collected" >&2; exit 1; }
cat > "$I/init" <<'INITRD'
#!/bin/busybox sh
/bin/busybox mount -t proc proc /proc 2>/dev/null
/bin/busybox mount -t sysfs sysfs /sys 2>/dev/null
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
/bin/busybox mkdir -p /dev/pts /dev/shm
/bin/busybox mount -t devpts devpts /dev/pts -o gid=5,mode=620,ptmxmode=666 2>/dev/null
/bin/busybox mount -t tmpfs tmpfs /dev/shm 2>/dev/null
[ -e /dev/ptmx ] || /bin/busybox mknod /dev/ptmx c 5 2 2>/dev/null
/bin/busybox chmod 666 /dev/ptmx 2>/dev/null || true
/bin/busybox mount -t tmpfs tmpfs /run 2>/dev/null
/bin/busybox mount -t tmpfs tmpfs /tmp 2>/dev/null
exec >/dev/console 2>&1
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

# ---- boot diagnostics configuration (from UKI cmdline) ----
BOOTLOG_DEV=""
BOOTLOG_PARTUUID=""
BOOT_KEEPALIVE=0
for tok in $(/bin/busybox cat /proc/cmdline); do
    case "$tok" in
        zvmm.bootlog_dev=*) BOOTLOG_DEV="${tok#zvmm.bootlog_dev=}" ;;
        zvmm.bootlog_partuuid=*) BOOTLOG_PARTUUID="${tok#zvmm.bootlog_partuuid=}" ;;
        zvmm.boot_keepalive=1) BOOT_KEEPALIVE=1 ;;
    esac
done

BOOTLOG=""
log_console() {
    /bin/busybox printf '%s\n' "$*" > /dev/console 2>/dev/null || true
    if [ -e /dev/tty0 ]; then
        /bin/busybox printf '%s\n' "$*" > /dev/tty0 2>/dev/null || true
    fi
}
log() {
    log_console "$*"
    if [ -n "$BOOTLOG" ]; then
        /bin/busybox printf '%s\n' "$*" >> "$BOOTLOG" 2>/dev/null || true
    fi
}

log_console "=== zvmm initramfs module load ==="
MODLOG=""
while read -r m; do
    [ -n "$m" ] || continue
    if /bin/busybox insmod "$m" 2>/dev/null; then
        line="insmod ok $m"
    else
        line="insmod FAILED $m"
    fi
    log_console "$line"
    MODLOG="$MODLOG$line
"
done < /modules.load
log_console "APPLIANCE: kernel/modules loaded (ahci/usb/nvme/dm-verity)"

if [ -z "$BOOTLOG_DEV" ] && [ -n "$BOOTLOG_PARTUUID" ]; then
    i=0
    while [ $i -lt 100 ]; do
        for u in /sys/class/block/*/uevent; do
            if grep -q "^PARTUUID=$BOOTLOG_PARTUUID$" "$u" 2>/dev/null; then
                d=${u%/uevent}
                nn=${d##*/}
                if [ -b "/dev/$nn" ]; then BOOTLOG_DEV="/dev/$nn"; break; fi
            fi
        done
        [ -n "$BOOTLOG_DEV" ] && break
        /bin/busybox sleep 0.1
        i=$((i+1))
    done
fi
if [ -n "$BOOTLOG_DEV" ]; then
    /bin/busybox mkdir -p /mnt/bootlog 2>/dev/null || true
    if /bin/busybox mount -t vfat -o rw "$BOOTLOG_DEV" /mnt/bootlog 2>/dev/null; then
        /bin/busybox mkdir -p /mnt/bootlog/EFI/zvmm 2>/dev/null || true
        if [ -f /mnt/bootlog/EFI/zvmm/boot.log ]; then
            /bin/busybox cp /mnt/bootlog/EFI/zvmm/boot.log /mnt/bootlog/EFI/zvmm/boot.prev.log 2>/dev/null || true
        fi
        BOOTLOG=/mnt/bootlog/EFI/zvmm/boot.log
        : > "$BOOTLOG" 2>/dev/null || true
    fi
fi

log "=== zvmm initramfs boot log ==="
if [ -n "$BOOTLOG" ]; then
    log "log file: /EFI/zvmm/boot.log (ESP $BOOTLOG_DEV)"
else
    log "log file: unavailable (log ESP mount failed or not configured)"
fi
log "cmdline: $(/bin/busybox cat /proc/cmdline)"
log "kernel: $(uname -a)"
log "bootlog_dev=$BOOTLOG_DEV bootlog_partuuid=$BOOTLOG_PARTUUID keepalive=$BOOT_KEEPALIVE"
log "module load:"
log "$MODLOG"
log "APPLIANCE: dm-verity modules loaded"
/bin/busybox mkdir -p /dev/mapper
[ -e /dev/mapper/control ] || /bin/busybox mknod /dev/mapper/control c 10 236 2>/dev/null || true

log "--- candidate block partitions ---"
for u in /sys/class/block/*/uevent; do
    n=${u%/uevent}
    n=${n##*/}
    case "$n" in
        loop*|ram*|dm-*) continue ;;
    esac
    pn=$(grep '^PARTNAME=' "$u" 2>/dev/null | sed 's/^PARTNAME=//')
    pu=$(grep '^PARTUUID=' "$u" 2>/dev/null | sed 's/^PARTUUID=//')
    if [ -n "$pn" ] || [ -n "$pu" ]; then
        log "  /dev/$n PARTNAME=$pn PARTUUID=$pu"
    fi
done
log "-------------------------------------"

ROOT_DEV=""
HASH_DEV=""
ROOT_PARTNAME=""
ROOT_HASH=""
HASH_OFFSET=0
for tok in $(/bin/busybox cat /proc/cmdline); do
    case "$tok" in
        zvmm.root_hash=*) ROOT_HASH="${tok#zvmm.root_hash=}" ;;
        zvmm.root_dev=*) ROOT_DEV="${tok#zvmm.root_dev=}" ;;
        zvmm.hash_dev=*) HASH_DEV="${tok#zvmm.hash_dev=}" ;;
        zvmm.partname=*) ROOT_PARTNAME="${tok#zvmm.partname=}" ;;
        zvmm.hash_offset=*) HASH_OFFSET="${tok#zvmm.hash_offset=}" ;;
    esac
done
log "root requested: partname=$ROOT_PARTNAME root_dev=$ROOT_DEV hash_dev=$HASH_DEV hash_offset=$HASH_OFFSET expected_hash=$ROOT_HASH"

verity_fail() {
    log ""
    log "=============================================="
    log "APPLIANCE BOOT FAILED"
    log "错误原因: $1"
    log "root_partname=$ROOT_PARTNAME"
    log "selected_root_dev=$ROOT_DEV hash_dev=$HASH_DEV"
    log "expected_root_hash=$ROOT_HASH hash_offset=$HASH_OFFSET"
    log "cmdline: $(/bin/busybox cat /proc/cmdline)"
    if [ -n "$BOOTLOG" ]; then
        log "启动日志已保存到启动盘 ESP: /EFI/zvmm/boot.log"
    else
        log "日志分区未挂载，错误仅显示在当前控制台"
    fi
    log "=============================================="
    /bin/busybox sync
    if [ "$BOOT_KEEPALIVE" = "1" ]; then
        log "系统保持运行（不自动关机），便于查看屏幕/日志；请手动断电或重启。"
        while true; do /bin/busybox sleep 3600; done
    fi
    log "APPLIANCE_VERITY_FAIL"
    /bin/busybox poweroff -f
    while true; do /bin/busybox sleep 1; done
}
[ -n "$ROOT_HASH" ] || verity_fail "missing zvmm.root_hash in cmdline"

# Locate root partition: explicit zvmm.root_dev (tests) or GPT partition name.
if [ -z "$ROOT_DEV" ]; then
    MATCHES=0
    i=0
    while [ $i -lt 150 ]; do
        for u in /sys/class/block/*/uevent; do
            if grep -q "^PARTNAME=$ROOT_PARTNAME$" "$u" 2>/dev/null; then
                d=${u%/uevent}
                nn=${d##*/}
                if [ -b "/dev/$nn" ]; then
                    MATCHES=$((MATCHES+1))
                    pu=$(grep '^PARTUUID=' "$u" 2>/dev/null | sed 's/^PARTUUID=//')
                    log "root candidate #$MATCHES: /dev/$nn (PARTNAME=$ROOT_PARTNAME PARTUUID=$pu)"
                    if [ -z "$ROOT_DEV" ]; then ROOT_DEV="/dev/$nn"; HASH_DEV="/dev/$nn"; fi
                fi
            fi
        done
        [ -n "$ROOT_DEV" ] && break
        /bin/busybox sleep 0.1
        i=$((i+1))
    done
    [ -n "$ROOT_DEV" ] || verity_fail "root partition $ROOT_PARTNAME not found"
    if [ "$MATCHES" -gt 1 ]; then
        log "WARNING: found $MATCHES partitions named $ROOT_PARTNAME; using first: $ROOT_DEV"
    fi
fi
[ -n "$HASH_DEV" ] || HASH_DEV="$ROOT_DEV"
log "APPLIANCE: verity root_dev=$ROOT_DEV hash_dev=$HASH_DEV hash_offset=$HASH_OFFSET part=$ROOT_PARTNAME"
i=0
while [ $i -lt 100 ]; do
    [ -b "$ROOT_DEV" ] && [ -b "$HASH_DEV" ] && break
    /bin/busybox sleep 0.1
    i=$((i+1))
done
[ -b "$ROOT_DEV" ] && [ -b "$HASH_DEV" ] || verity_fail "root/hash device not found ($ROOT_DEV / $HASH_DEV)"

if [ "$HASH_OFFSET" != "0" ]; then
    log "APPLIANCE: verity verify start (root_hash=$ROOT_HASH hash_offset=$HASH_OFFSET)"
    VERIFY_OUT=$(/usr/sbin/veritysetup verify --hash-offset="$HASH_OFFSET" "$ROOT_DEV" "$HASH_DEV" "$ROOT_HASH" 2>&1)
    VERIFY_RC=$?
    [ -n "$VERIFY_OUT" ] && log "$VERIFY_OUT"
    if [ $VERIFY_RC -eq 0 ]; then
        log "APPLIANCE: verity verify OK"
    else
        verity_fail "verity verify FAILED (exit=$VERIFY_RC, device=$ROOT_DEV, expected_hash=$ROOT_HASH, hash_offset=$HASH_OFFSET)"
    fi
    OPEN_OUT=$(/usr/sbin/veritysetup open --hash-offset="$HASH_OFFSET" "$ROOT_DEV" rootfs "$HASH_DEV" "$ROOT_HASH" 2>&1)
    OPEN_RC=$?
    [ -n "$OPEN_OUT" ] && log "$OPEN_OUT"
    if [ $OPEN_RC -ne 0 ]; then
        verity_fail "verity open failed (exit=$OPEN_RC)"
    fi
else
    log "APPLIANCE: verity verify start (root_hash=$ROOT_HASH)"
    VERIFY_OUT=$(/usr/sbin/veritysetup verify "$ROOT_DEV" "$HASH_DEV" "$ROOT_HASH" 2>&1)
    VERIFY_RC=$?
    [ -n "$VERIFY_OUT" ] && log "$VERIFY_OUT"
    if [ $VERIFY_RC -eq 0 ]; then
        log "APPLIANCE: verity verify OK"
    else
        verity_fail "verity verify FAILED (exit=$VERIFY_RC, device=$ROOT_DEV, expected_hash=$ROOT_HASH)"
    fi
    OPEN_OUT=$(/usr/sbin/veritysetup open "$ROOT_DEV" rootfs "$HASH_DEV" "$ROOT_HASH" 2>&1)
    OPEN_RC=$?
    [ -n "$OPEN_OUT" ] && log "$OPEN_OUT"
    if [ $OPEN_RC -ne 0 ]; then
        verity_fail "verity open failed (exit=$OPEN_RC)"
    fi
fi
if [ ! -b /dev/mapper/rootfs ] && [ -r /sys/block/dm-0/dev ]; then
    dmdev=$(/bin/busybox cat /sys/block/dm-0/dev)
    /bin/busybox mknod /dev/mapper/rootfs b "${dmdev%:*}" "${dmdev#*:}" 2>/dev/null || true
fi
log "APPLIANCE: dm-verity device ready"
/bin/busybox mkdir -p /root
MOUNT_OUT=$(/bin/busybox mount -t squashfs -o ro /dev/mapper/rootfs /root 2>&1)
MOUNT_RC=$?
[ -n "$MOUNT_OUT" ] && log "$MOUNT_OUT"
if [ $MOUNT_RC -ne 0 ]; then
    verity_fail "mount verity rootfs failed (exit=$MOUNT_RC)"
fi
log "APPLIANCE: verity rootfs mounted (squashfs, read-only)"
/bin/busybox mkdir -p /root/proc /root/sys /root/dev /root/run /root/tmp /root/out /root/mnt
/bin/busybox mount --move /proc /root/proc
/bin/busybox mount --move /sys /root/sys
/bin/busybox mount --move /dev /root/dev
/bin/busybox mount --move /run /root/run
log "APPLIANCE: initramfs boot OK, handing off to /sbin/init"
/bin/busybox sync
if [ -n "$BOOTLOG" ]; then /bin/busybox umount /mnt/bootlog 2>/dev/null || true; fi
exec /bin/busybox chroot /root /sbin/init
INITRD
chmod +x "$I/init"

# ===================== squashfs + dm-verity (A/B slots) =====================
pad4096() {
    local f="$1" sz pad
    sz=$(stat -c%s "$f")
    pad=$(( (4096 - (sz % 4096)) % 4096 ))
    [ "$pad" = 0 ] || truncate -s $((sz + pad)) "$f"
}
build_slot() {
    local slot="$1"
    local sqsh="$OUT/rootfs-$slot.sqsh"
    local hash="$OUT/rootfs-$slot.hash"
    printf '%s' "$slot" > "$R/etc/zvmm/slot"
    rm -f "$sqsh" "$hash"
    mksquashfs "$R" "$sqsh" -noappend -comp gzip -all-root -quiet >/dev/null
    pad4096 "$sqsh"
    local out rh
    out=$(veritysetup format "$sqsh" "$hash")
    rh=$(printf '%s\n' "$out" | awk '/Root hash:/{print $3}')
    [ -n "$rh" ] || { echo "veritysetup format failed for slot $slot" >&2; exit 1; }
    printf '%s\n' "$rh" > "$OUT/rootfs-$slot.roothash"
    ROOT_HASHES[$slot]="$rh"
}
declare -A ROOT_HASHES
build_slot a
build_slot b
echo "SLOT_A_HASH=${ROOT_HASHES[a]}"
echo "SLOT_B_HASH=${ROOT_HASHES[b]}"
printf '%s' "a" > "$R/etc/zvmm/slot"

# ===================== initramfs + UKIs (A/B) =====================
( cd "$I" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 ) > "$OUT/initramfs.img"
printf 'APPLIANCE: initramfs size %s\n' "$(du -h "$OUT/initramfs.img" | awk '{print $1}')"
ukify build --linux="$KERNEL" --initrd="$OUT/initramfs.img" \
    --cmdline="console=ttyS0 rdinit=/init loglevel=4 zvmm.root_hash=${ROOT_HASHES[a]} zvmm.root_dev=/dev/vdb zvmm.hash_dev=/dev/vdc" \
    --stub="$STUB" --output="$OUT/zvmm-uki-a.efi" >/dev/null
ukify build --linux="$KERNEL" --initrd="$OUT/initramfs.img" \
    --cmdline="console=ttyS0 rdinit=/init loglevel=4 zvmm.root_hash=${ROOT_HASHES[b]} zvmm.root_dev=/dev/vdb zvmm.hash_dev=/dev/vdc" \
    --stub="$STUB" --output="$OUT/zvmm-uki-b.efi" >/dev/null
cp "$OUT/zvmm-uki-a.efi" "$OUT/zvmm-uki.efi"

make_esp() {
    local img="$1" efi="$2"
    rm -f "$img"
    truncate -s 160M "$img"
    mkfs.vfat -F 32 "$img" >/dev/null
    mmd -i "$img" ::/EFI ::/EFI/BOOT
    mcopy -i "$img" "$efi" ::/EFI/BOOT/BOOTX64.EFI
}
make_esp "$OUT/esp.img" "$OUT/zvmm-uki.efi"
make_esp "$OUT/esp-b.img" "$OUT/zvmm-uki-b.efi"
echo "built: $(du -h "$OUT/rootfs-a.sqsh" | awk '{print $1}') rootfs-a, $(du -h "$OUT/zvmm-uki-a.efi" | awk '{print $1}') UKI-a, $(du -h "$OUT/initramfs.img" | awk '{print $1}') initramfs"
