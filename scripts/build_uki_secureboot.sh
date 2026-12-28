#!/bin/bash
# Build Secure Boot artifacts for the zvmm UKI:
#   keys/db.{key,crt} (self-signed test cert), zvmm-uki.signed.efi,
#   OVMF_VARS.secboot.fd (PK/KEK/db enrolled + SecureBootEnable=ON),
#   esp-sb.img (BOOTX64.EFI = signed UKI), esp-unsigned.img (unsigned, for negative test)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-/tmp/zvmm-uki}"
[ -f "$OUT/zvmm-uki.efi" ] || "$ROOT/scripts/build_uki.sh" "$OUT"
for t in sbsign sbverify virt-fw-vars openssl mkfs.vfat mmd mcopy; do
    command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 1; }
done
KEYS="$OUT/keys"
mkdir -p "$KEYS"
if [ ! -f "$KEYS/db.key" ] || [ ! -f "$KEYS/db.crt" ]; then
    openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "$KEYS/db.key" -out "$KEYS/db.crt" -days 3650 \
        -subj "/CN=zvmm Secure Boot db/" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,digitalSignature,keyCertSign,cRLSign" \
        -addext "extendedKeyUsage=codeSigning" 2>/dev/null
fi
sbsign --key "$KEYS/db.key" --cert "$KEYS/db.crt" \
    --output "$OUT/zvmm-uki.signed.efi" "$OUT/zvmm-uki.efi" >/dev/null 2>&1
sbverify --cert "$KEYS/db.crt" "$OUT/zvmm-uki.signed.efi" >/dev/null
if sbverify --cert "$KEYS/db.crt" "$OUT/zvmm-uki.efi" >/dev/null 2>&1; then
    echo "error: unsigned UKI unexpectedly verifies" >&2; exit 1
fi
virt-fw-vars --input /usr/share/OVMF/OVMF_VARS_4M.fd --output "$OUT/OVMF_VARS.secboot.fd" \
    --set-pk-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --add-kek-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --add-db-cert 11111111-2222-3333-4444-555555555555 "$KEYS/db.crt" \
    --sb >/dev/null
make_esp() {
    local img="$1" efi="$2"
    rm -f "$img"
    truncate -s 160M "$img"
    mkfs.vfat -F 32 "$img" >/dev/null
    mmd -i "$img" ::/EFI ::/EFI/BOOT
    mcopy -i "$img" "$efi" ::/EFI/BOOT/BOOTX64.EFI
}
make_esp "$OUT/esp-sb.img" "$OUT/zvmm-uki.signed.efi"
make_esp "$OUT/esp-unsigned.img" "$OUT/zvmm-uki.efi"
echo "Secure Boot artifacts ready in $OUT: signed UKI, OVMF_VARS.secboot.fd, esp-sb.img, esp-unsigned.img"
