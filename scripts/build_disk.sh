#!/bin/bash
# Build a dd-able UEFI disk image (GPT):
#   p1 ZVMM_ESP   160MiB  FAT32: /EFI/BOOT/BOOTX64.EFI = signed A/B boot manager,
#                                /EFI/zvmm/uki-{a,b}.efi, state, db.cer
#   p2 ZVMM_ROOT_A ROOT_MIB (default 512MiB) squashfs + dm-verity hash tree appended
#   p3 ZVMM_ROOT_B ROOT_MIB (default 512MiB) squashfs + dm-verity hash tree appended
#   p4 ZVMM_DATA  DATA_MIB (default 2048MiB) ext4 rw (Alpine base/overlays/seeds/config/share)
# Usage: build_disk.sh [out_img]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-/tmp/zvmm-uki}"
OUT_IMG="${1:-$ROOT/images/zvmm-disk.img}"
# Partition sizes (MiB): rootfs slots hold GPU drivers + firmware (~240MiB squashfs).
ROOT_MIB="${ROOT_MIB:-512}"
DATA_MIB="${DATA_MIB:-2048}"
ESP_MIB=160
KVER="${KVER:-$(uname -r)}"
KERNEL="${KERNEL:-/boot/vmlinuz-$KVER}"
STUB="${STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"
for t in sgdisk mkfs.vfat mmd mcopy ukify sbsign sbverify openssl virt-fw-vars resize2fs e2fsck tune2fs debugfs; do
    command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }
done

# 1) Ensure UKI/rootfs artifacts and Alpine appdata exist
if [ ! -f "$OUT_DIR/rootfs-a.sqsh" ] || [ ! -f "$OUT_DIR/initramfs.img" ] || [ ! -f "$OUT_DIR/rootfs-a.hash" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT_DIR"
fi
if [ ! -f "$OUT_DIR/appdata.img" ]; then
    "$ROOT/scripts/make_uki_appdata.sh" "$OUT_DIR/appdata.img" >/dev/null
fi

for b in zvmm-bootmgr.efi zvmm-debugd; do
    [ -x "$ROOT/zig-out/bin/$b" ] || { echo "missing zig-out/bin/$b: build first with zig build -Drelease=true" >&2; exit 1; }
done

# 2) Test signing key + OVMF Secure Boot vars (same self-signed test cert)
KEYS="$OUT_DIR/keys"
mkdir -p "$KEYS"
if [ ! -f "$KEYS/db.key" ] || [ ! -f "$KEYS/db.crt" ]; then
    openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "$KEYS/db.key" -out "$KEYS/db.crt" -days 3650 \
        -subj "/CN=zvmm Secure Boot db/" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,digitalSignature,keyCertSign,cRLSign" \
        -addext "extendedKeyUsage=codeSigning" 2>/dev/null
fi
virt-fw-vars --input /usr/share/OVMF/OVMF_VARS_4M.fd --output "$OUT_DIR/OVMF_VARS.secboot.fd" \
    --set-pk-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --add-kek-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --add-db-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --sb >/dev/null
mkdir -p "$ROOT/images"
cp "$KEYS/db.crt" "$ROOT/images/zvmm-db.crt"
openssl x509 -in "$KEYS/db.crt" -outform DER -out "$ROOT/images/zvmm-db.cer"

# 3) Build disk-mode UKIs (partition name + appended hash offset in cmdline)
rhA=$(cat "$OUT_DIR/rootfs-a.roothash")
rhB=$(cat "$OUT_DIR/rootfs-b.roothash")
offA=$(stat -c%s "$OUT_DIR/rootfs-a.sqsh")
offB=$(stat -c%s "$OUT_DIR/rootfs-b.sqsh")
[ $((offA % 4096)) = 0 ] && [ $((offB % 4096)) = 0 ] || { echo "rootfs squashfs not 4K aligned" >&2; exit 1; }
ukify build --linux="$KERNEL" --initrd="$OUT_DIR/initramfs.img" \
    --cmdline="console=ttyS0 rdinit=/init loglevel=4 zvmm.root_hash=$rhA zvmm.partname=ZVMM_ROOT_A zvmm.hash_offset=$offA" \
    --stub="$STUB" --output="$OUT_DIR/disk-uki-a.unsigned.efi" >/dev/null
ukify build --linux="$KERNEL" --initrd="$OUT_DIR/initramfs.img" \
    --cmdline="console=ttyS0 rdinit=/init loglevel=4 zvmm.root_hash=$rhB zvmm.partname=ZVMM_ROOT_B zvmm.hash_offset=$offB" \
    --stub="$STUB" --output="$OUT_DIR/disk-uki-b.unsigned.efi" >/dev/null
sbsign --key "$KEYS/db.key" --cert "$KEYS/db.crt" --output "$OUT_DIR/disk-uki-a.efi" "$OUT_DIR/disk-uki-a.unsigned.efi" >/dev/null 2>&1
sbsign --key "$KEYS/db.key" --cert "$KEYS/db.crt" --output "$OUT_DIR/disk-uki-b.efi" "$OUT_DIR/disk-uki-b.unsigned.efi" >/dev/null 2>&1
sbverify --cert "$KEYS/db.crt" "$OUT_DIR/disk-uki-a.efi" >/dev/null
sbverify --cert "$KEYS/db.crt" "$OUT_DIR/disk-uki-b.efi" >/dev/null
# Boot manager as BOOTX64.EFI (signed so Secure Boot can verify it, then it loads signed UKIs)
sbsign --key "$KEYS/db.key" --cert "$KEYS/db.crt" --output "$OUT_DIR/bootmgr.signed.efi" "$ROOT/zig-out/bin/zvmm-bootmgr.efi" >/dev/null 2>&1
sbverify --cert "$KEYS/db.crt" "$OUT_DIR/bootmgr.signed.efi" >/dev/null

# 4) Partition images
# rootfs partitions: squashfs data at 0, verity hash tree appended at offset = size(squashfs)
for s in a b; do
    part="$OUT_DIR/rootfs-$s.part"
    cat "$OUT_DIR/rootfs-$s.sqsh" "$OUT_DIR/rootfs-$s.hash" > "$part"
    if [ "$(stat -c%s "$part")" -gt $((ROOT_MIB * 1024 * 1024)) ]; then echo "rootfs-$s too large for ${ROOT_MIB}MiB partition" >&2; exit 1; fi
    truncate -s ${ROOT_MIB}M "$part"
done
# data partition: grow appdata ext4 to 1024MiB, label ZVMM_DATA
DATA_PART="$OUT_DIR/data-part.img"
cp "$OUT_DIR/appdata.img" "$DATA_PART"
truncate -s ${DATA_MIB}M "$DATA_PART"
e2fsck -f -y "$DATA_PART" >/dev/null 2>&1 || true
resize2fs "$DATA_PART" >/dev/null
tune2fs -L ZVMM_DATA "$DATA_PART" >/dev/null
# real appliance stays up after UI starts (debug port + hotkeys remain available)
KEEP_EMPTY="$(mktemp)"
debugfs -w -R "write $KEEP_EMPTY keepalive" "$DATA_PART" >/dev/null 2>&1 || { echo "failed to add keepalive marker to data partition" >&2; rm -f "$KEEP_EMPTY"; exit 1; }
rm -f "$KEEP_EMPTY"

# 5) ESP image (FAT32, label ZVMM_ESP)
ESP_IMG="$OUT_DIR/esp-disk.img"
rm -f "$ESP_IMG"
truncate -s 160M "$ESP_IMG"
mkfs.vfat -F 32 -n ZVMM_ESP "$ESP_IMG" >/dev/null
mmd -i "$ESP_IMG" ::/EFI ::/EFI/BOOT ::/EFI/zvmm
mcopy -i "$ESP_IMG" "$OUT_DIR/bootmgr.signed.efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$ESP_IMG" "$OUT_DIR/disk-uki-a.efi" ::/EFI/zvmm/uki-a.efi
mcopy -i "$ESP_IMG" "$OUT_DIR/disk-uki-b.efi" ::/EFI/zvmm/uki-b.efi
mcopy -i "$ESP_IMG" "$ROOT/images/zvmm-db.cer" ::/EFI/zvmm/db.cer
STATE_TMP="$(mktemp)"
printf 'active=a\npending=-\nremaining=000\n' > "$STATE_TMP"
[ "$(wc -c < "$STATE_TMP")" = 33 ] || { echo "bad state template size" >&2; exit 1; }
mcopy -i "$ESP_IMG" "$STATE_TMP" ::/EFI/zvmm/state
rm -f "$STATE_TMP"

# 6) Assemble GPT disk image (1MiB aligned)
mkdir -p "$(dirname "$OUT_IMG")"
rm -f "$OUT_IMG"
TOTAL_MIB=$((1 + ESP_MIB + 2 * ROOT_MIB + DATA_MIB + 15))
truncate -s ${TOTAL_MIB}M "$OUT_IMG"
sgdisk -o \
    -n 1:2048:+${ESP_MIB}M -t 1:EF00 -c 1:"ZVMM_ESP" \
    -n 2:0:+${ROOT_MIB}M   -t 2:8300 -c 2:"ZVMM_ROOT_A" \
    -n 3:0:+${ROOT_MIB}M   -t 3:8300 -c 3:"ZVMM_ROOT_B" \
    -n 4:0:+${DATA_MIB}M   -t 4:8300 -c 4:"ZVMM_DATA" \
    "$OUT_IMG" >/dev/null
OFF_ESP=1
OFF_A=$((OFF_ESP + ESP_MIB))
OFF_B=$((OFF_A + ROOT_MIB))
OFF_DATA=$((OFF_B + ROOT_MIB))
dd if="$ESP_IMG" of="$OUT_IMG" bs=1M seek=$OFF_ESP conv=notrunc status=none
dd if="$OUT_DIR/rootfs-a.part" of="$OUT_IMG" bs=1M seek=$OFF_A conv=notrunc status=none
dd if="$OUT_DIR/rootfs-b.part" of="$OUT_IMG" bs=1M seek=$OFF_B conv=notrunc status=none
dd if="$DATA_PART" of="$OUT_IMG" bs=1M seek=$OFF_DATA conv=notrunc status=none
sync
chmod 644 "$OUT_IMG"
sha256sum "$OUT_IMG" > "$OUT_IMG.sha256"
echo "disk image ready: $OUT_IMG ($(du -h "$OUT_IMG" | awk '{print $1}'))"
echo "  GPT: ZVMM_ESP(${ESP_MIB}M) ZVMM_ROOT_A(${ROOT_MIB}M) ZVMM_ROOT_B(${ROOT_MIB}M) ZVMM_DATA(${DATA_MIB}M ext4 rw)"
echo "  slot A hash_offset=$offA  slot B hash_offset=$offB"
echo "  Secure Boot test cert: $ROOT/images/zvmm-db.crt / .cer (enroll in firmware or disable Secure Boot on real HW)"
