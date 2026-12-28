#!/bin/bash
# Build the animator boot sector and create one raw 512-byte "guest disk" per VM.
set -euo pipefail
RUN_DIR="${1:-/tmp/zvmm}"
COUNT="${2:-9}"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$RUN_DIR"
as --32 -o "$RUN_DIR/anim.o" "$HERE/anim.S"
ld -m elf_i386 -Ttext 0x7c00 --oformat binary -o "$RUN_DIR/anim.bin" "$RUN_DIR/anim.o"
python3 - "$RUN_DIR" "$COUNT" <<'PY'
import sys
run_dir, count = sys.argv[1], int(sys.argv[2])
binpath = run_dir + "/anim.bin"
raw = open(binpath, "rb").read()
assert len(raw) <= 512, len(raw)
colors = [0x01, 0x02, 0x04, 0x05, 0x06, 0x09, 0x0A, 0x0C, 0x0E]
for i in range(count):
    d = bytearray(raw)
    d[0xF0] = colors[i % len(colors)]
    d = bytes(d).ljust(510, b"\x00") + b"\x55\xaa"
    with open(f"{run_dir}/disk-{i}.img", "wb") as f:
        f.write(d)
print(f"created {count} guest disks in {run_dir}")
PY
