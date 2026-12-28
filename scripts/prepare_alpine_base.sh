#!/bin/bash
# Ensure the patched Alpine cloud base image exists.
# The original cloud image boots via Limine with a 10s menu timeout; we patch
# /limine/limine.conf on the FAT EFI partition to timeout: 1 for fast boots.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
URL="${ALPINE_URL:-https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/cloud/alpine-3.25.1-x86_64-cloudinit-r0.qcow2}"
ORIG="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-r0.qcow2"
PATCHED="$ROOT/images/alpine-3.25.1-x86_64-cloudinit-zvmm.qcow2"

if [ -f "$PATCHED" ]; then
    echo "patched base exists: $PATCHED"
    exit 0
fi
mkdir -p "$ROOT/images"
if [ ! -f "$ORIG" ]; then
    echo "downloading $URL"
    curl -L --retry 2 -o "$ORIG" "$URL"
fi
cp "$ORIG" "$PATCHED"
modprobe nbd 2>/dev/null || true
MNT="$(mktemp -d)"
qemu-nbd --connect=/dev/nbd0 --format=qcow2 "$PATCHED"
sleep 0.3
mount -t vfat /dev/nbd0p1 "$MNT"
sed -i 's/^timeout: 10/timeout: 1/' "$MNT/limine/limine.conf"
sync
umount "$MNT"
rmdir "$MNT"
qemu-nbd --disconnect /dev/nbd0 >/dev/null
echo "patched base created: $PATCHED"
