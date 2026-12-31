#!/bin/bash
# Compile bundled core plugins (C SDK plugins + Zig libvterm terminal) into DEST/<id>/.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:?usage: build_plugins.sh DEST_DIR}"
SRC="$ROOT/scripts/plugin-examples"
CC="${ZIG:-zig}"
mkdir -p "$DEST"
VTMP=""
cleanup() { [ -n "$VTMP" ] && rm -rf "$VTMP"; }
trap cleanup EXIT

for d in "$SRC"/*/; do
    [ -d "$d" ] || continue
    id="$(basename "$d")"
    [ -f "$d/plugin.toml" ] || continue
    mkdir -p "$DEST/$id/bin"
    cp "$d/plugin.toml" "$DEST/$id/plugin.toml"
    if [ -f "$d/src/main.zig" ]; then
        # Zig plugin with vendored libvterm + zvt shim (currently: terminal)
        if [ -z "$VTMP" ]; then
            VTMP="$(mktemp -d)"
            for f in "$ROOT"/third_party/libvterm/src/{vterm,parser,state,screen,pen,encoding,keyboard,mouse,unicode}.c \
                     "$ROOT/third_party/libvterm/zvt_shim.c"; do
                "$CC" cc -target x86_64-linux-musl -O2 -I "$ROOT/third_party/libvterm/include" \
                    -c "$f" -o "$VTMP/$(basename "$f" .c).o"
            done
        fi
        "$CC" build-exe -target x86_64-linux-musl -O ReleaseSmall -fstrip \
            "$d/src/main.zig" "$VTMP"/*.o -lc -femit-bin="$DEST/$id/bin/run"
        chmod +x "$DEST/$id/bin/run"
    elif [ -f "$d/src/plugin.c" ]; then
        "$CC" cc -target x86_64-linux-musl -static -Os -s -I "$ROOT/sdk" \
            "$d/src/plugin.c" "$ROOT/sdk/zvmm_ui.c" -o "$DEST/$id/bin/run"
        chmod +x "$DEST/$id/bin/run"
    elif [ -f "$d/bin/run.sh" ]; then
        cp "$d/bin/run.sh" "$DEST/$id/bin/run"
        chmod +x "$DEST/$id/bin/run"
    fi
    echo "plugin $id -> $DEST/$id"
done
