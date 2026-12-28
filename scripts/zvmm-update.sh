#!/bin/busybox sh
# Stage an A/B rootfs+UKI update bundle to the inactive slot.
# Bundle (tar.gz): meta, rootfs.part, uki.efi
# Usage: zvmm-update <bundle.tar.gz>
set -e
BUNDLE="${1:?usage: zvmm-update <bundle.tar.gz>}"
TMP=/tmp/zvmm-update
/bin/busybox rm -rf "$TMP"
/bin/busybox mkdir -p "$TMP"
if ! /bin/busybox tar -xzf "$BUNDLE" -C "$TMP"; then
    echo "update: extract failed"
    exit 1
fi
if [ ! -f "$TMP/meta" ] || [ ! -f "$TMP/rootfs.part" ] || [ ! -f "$TMP/uki.efi" ]; then
    echo "update: bundle missing meta/rootfs.part/uki.efi"
    exit 1
fi
SLOT=""
VERSION=""
SHA_ROOTFS=""
SHA_UKI=""
. "$TMP/meta"
case "$SLOT" in
    a|b) ;;
    *) echo "update: invalid slot '$SLOT' in meta"; exit 1 ;;
esac
[ -n "$SHA_ROOTFS" ] && [ -n "$SHA_UKI" ] || { echo "update: missing hashes in meta"; exit 1; }

CUR=a
if /bin/busybox grep -q 'zvmm.partname=ZVMM_ROOT_B' /proc/cmdline; then CUR=b; fi
if [ "$SLOT" = "$CUR" ]; then
    echo "update: target slot $SLOT is currently active (active=$CUR); refusing"
    exit 1
fi

GOT=$(/bin/busybox sha256sum "$TMP/rootfs.part" | /bin/busybox awk '{print $1}')
if [ "$GOT" != "$SHA_ROOTFS" ]; then
    echo "update: rootfs.part sha256 mismatch (got $GOT expected $SHA_ROOTFS)"
    exit 1
fi
GOTU=$(/bin/busybox sha256sum "$TMP/uki.efi" | /bin/busybox awk '{print $1}')
if [ "$GOTU" != "$SHA_UKI" ]; then
    echo "update: uki.efi sha256 mismatch (got $GOTU expected $SHA_UKI)"
    exit 1
fi

MAX_ROOT_BYTES=536870912
SIZE=$(/bin/busybox stat -c %s "$TMP/rootfs.part")
if [ "$SIZE" -gt "$MAX_ROOT_BYTES" ]; then
    echo "update: rootfs.part too large ($SIZE > 512MiB)"
    exit 1
fi

case "$SLOT" in
    a) PARTNAME=ZVMM_ROOT_A ;;
    b) PARTNAME=ZVMM_ROOT_B ;;
esac

find_part() {
    p="$1"
    for u in /sys/class/block/*/uevent; do
        if /bin/busybox grep -q "^PARTNAME=$p$" "$u" 2>/dev/null; then
            d=${u%/uevent}
            n=${d##*/}
            if [ -b "/dev/$n" ]; then
                echo "/dev/$n"
                return 0
            fi
        fi
    done
    return 1
}

DEV=$(find_part "$PARTNAME" || true)
if [ -z "$DEV" ]; then
    echo "update: target partition $PARTNAME not found"
    exit 1
fi
echo "update: writing $DEV ($PARTNAME) from $TMP/rootfs.part ($SIZE bytes)"
if ! /bin/busybox dd if="$TMP/rootfs.part" of="$DEV" bs=1M 2>/dev/null; then
    echo "update: dd to $DEV failed"
    exit 1
fi
/bin/busybox sync

# Ensure ESP is mounted at /mnt/esp (rootfs init normally leaves it mounted)
if [ ! -d /mnt/esp/EFI/zvmm ]; then
    /bin/busybox mkdir -p /mnt/esp
    ESP_DEV=$(find_part ZVMM_ESP || true)
    if [ -n "$ESP_DEV" ]; then
        /bin/busybox mount -t vfat "$ESP_DEV" /mnt/esp 2>/dev/null || true
    fi
fi
if [ ! -d /mnt/esp/EFI/zvmm ]; then
    echo "update: ESP /mnt/esp/EFI/zvmm not available"
    exit 1
fi
if ! /bin/busybox cp "$TMP/uki.efi" "/mnt/esp/EFI/zvmm/uki-$SLOT.efi"; then
    echo "update: failed to copy uki-$SLOT.efi to ESP"
    exit 1
fi
/bin/busybox printf 'active=%s\npending=%s\nremaining=002\n' "$CUR" "$SLOT" > /mnt/esp/EFI/zvmm/state.tmp
/bin/busybox mv /mnt/esp/EFI/zvmm/state.tmp /mnt/esp/EFI/zvmm/state
/bin/busybox sync
echo "update: staged slot=$SLOT version=$VERSION (active=$CUR pending=$SLOT remaining=2); reboot to try"
