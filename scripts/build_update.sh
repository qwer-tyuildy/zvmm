#!/bin/bash
# Build a signed A/B update bundle for zvmm appliance:
#   meta, rootfs.part (squashfs + verity hash), uki.efi  -> tar.gz
# Usage: build_update.sh --slot a|b --version v2 [--out FILE] [--broken]
# Requires prior build_uki.sh artifacts in OUT_DIR (rootfs-build, initramfs.img, keys/).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${OUT_DIR:-/tmp/zvmm-uki}"
KVER="${KVER:-$(uname -r)}"
KERNEL="${KERNEL:-/boot/vmlinuz-$KVER}"
STUB="${STUB:-/usr/lib/systemd/boot/efi/linuxx64.efi.stub}"
SLOT=""
VERSION=""
OUT=""
BROKEN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --slot) SLOT="$2"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --broken) BROKEN=1; shift ;;
        *) echo "usage: $0 --slot a|b --version VER [--out FILE] [--broken]" >&2; exit 2 ;;
    esac
done
case "$SLOT" in a|b) ;; *) echo "invalid --slot '$SLOT'" >&2; exit 2 ;; esac
[ -n "$VERSION" ] || { echo "missing --version" >&2; exit 2; }
[ -f "$KERNEL" ] && [ -f "$STUB" ] || { echo "missing kernel/stub" >&2; exit 1; }
for t in mksquashfs veritysetup ukify sbsign openssl sha256sum; do
    command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }
done
if [ ! -d "$OUT_DIR/rootfs-build" ] || [ ! -f "$OUT_DIR/initramfs.img" ]; then
    "$ROOT/scripts/build_uki.sh" "$OUT_DIR"
fi
R="$OUT_DIR/rootfs-build"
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
WORK="$(mktemp -d)"
cleanup() {
    cp "$WORK/slot.orig" "$R/etc/zvmm/slot" 2>/dev/null || true
    cp "$WORK/version.orig" "$R/etc/zvmm/version" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT
cp "$R/etc/zvmm/slot" "$WORK/slot.orig"
cp "$R/etc/zvmm/version" "$WORK/version.orig"
printf '%s' "$SLOT" > "$R/etc/zvmm/slot"
printf '%s\n' "$VERSION" > "$R/etc/zvmm/version"
mksquashfs "$R" "$WORK/rootfs.sqsh" -noappend -comp gzip -all-root -quiet >/dev/null
sz=$(stat -c%s "$WORK/rootfs.sqsh")
pad=$(( (4096 - (sz % 4096)) % 4096 ))
[ "$pad" = 0 ] || truncate -s $((sz + pad)) "$WORK/rootfs.sqsh"
HASH_OFFSET=$(stat -c%s "$WORK/rootfs.sqsh")
out=$(veritysetup format "$WORK/rootfs.sqsh" "$WORK/rootfs.hash")
ROOT_HASH=$(printf '%s\n' "$out" | awk '/Root hash:/{print $3}')
[ -n "$ROOT_HASH" ] || { echo "veritysetup format failed" >&2; exit 1; }
cat "$WORK/rootfs.sqsh" "$WORK/rootfs.hash" > "$WORK/rootfs.part"
MAX_ROOT_MIB="${ROOT_MIB:-512}"
if [ "$(stat -c%s "$WORK/rootfs.part")" -gt $((MAX_ROOT_MIB * 1024 * 1024)) ]; then
    echo "rootfs.part exceeds ${MAX_ROOT_MIB}MiB partition" >&2; exit 1
fi
case "$SLOT" in a) PARTNAME=ZVMM_ROOT_A ;; b) PARTNAME=ZVMM_ROOT_B ;; esac
CMDLINE_HASH="$ROOT_HASH"
if [ "$BROKEN" = 1 ]; then
    CMDLINE_HASH="0000000000000000000000000000000000000000000000000000000000000000"
fi
ukify build --linux="$KERNEL" --initrd="$OUT_DIR/initramfs.img" \
    --cmdline="console=ttyS0 rdinit=/init loglevel=4 zvmm.root_hash=$CMDLINE_HASH zvmm.partname=$PARTNAME zvmm.hash_offset=$HASH_OFFSET" \
    --stub="$STUB" --output="$WORK/uki.unsigned.efi" >/dev/null
sbsign --key "$KEYS/db.key" --cert "$KEYS/db.crt" --output "$WORK/uki.efi" "$WORK/uki.unsigned.efi" >/dev/null 2>&1
SHA_ROOTFS=$(sha256sum "$WORK/rootfs.part" | awk '{print $1}')
SHA_UKI=$(sha256sum "$WORK/uki.efi" | awk '{print $1}')
cat > "$WORK/meta" <<META
SLOT=$SLOT
VERSION=$VERSION
PARTNAME=$PARTNAME
HASH_OFFSET=$HASH_OFFSET
ROOT_HASH=$CMDLINE_HASH
REAL_ROOT_HASH=$ROOT_HASH
SHA_ROOTFS=$SHA_ROOTFS
SHA_UKI=$SHA_UKI
BROKEN=$BROKEN
META
[ -n "$OUT" ] || OUT="$OUT_DIR/update-$SLOT-$VERSION.tar.gz"
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
tar -C "$WORK" -czf "$OUT" meta rootfs.part uki.efi
sha256sum "$OUT" > "$OUT.sha256"
echo "update bundle ready: $OUT"
echo "  slot=$SLOT version=$VERSION partname=$PARTNAME hash_offset=$HASH_OFFSET broken=$BROKEN"
echo "  root_hash=$CMDLINE_HASH"
echo "  sha256_rootfs=$SHA_ROOTFS sha256_uki=$SHA_UKI"
