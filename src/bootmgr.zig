// zvmm-bootmgr: tiny UEFI boot manager for A/B slots with boot counter + fallback.
// Installed as \EFI\BOOT\BOOTX64.EFI on the appliance ESP.
// Reads \EFI\zvmm\state (fixed 33 bytes):
//   active=a\npending=-\nremaining=000\n
//   - active: slot that last booted successfully (marked good by rootfs init)
//   - pending: slot to try next (or '-' for none)
//   - remaining: attempts left for pending slot; decremented before each try.
// On pending slot success, rootfs init writes active=<slot>, pending=-, remaining=000.
// On pending slot failure (kernel/initramfs verity failure -> poweroff), next boot
// retries until remaining hits 0, then falls back to active slot and clears pending.
const std = @import("std");
const uefi = std.os.uefi;

const state_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\zvmm\\state");
const uki_a_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\zvmm\\uki-a.efi");
const uki_b_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\zvmm\\uki-b.efi");

var path_buf: [4096]u8 = undefined;

fn print(comptime msg: []const u8) void {
    const lit = std.unicode.utf8ToUtf16LeStringLiteral(msg);
    if (uefi.system_table.con_out) |out| _ = out.outputString(lit) catch {};
}

fn printSlot(comptime prefix: []const u8, slot: u8) void {
    print(prefix);
    var s = [2]u16{ slot, 0 };
    if (uefi.system_table.con_out) |out| _ = out.outputString(@ptrCast(&s)) catch {};
}

const State = struct {
    active: u8 = 'a',
    pending: u8 = 0,
    remaining: u32 = 0,
};

fn parseState(text: []const u8) State {
    var st = State{};
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "active=")) {
            const v = line["active=".len..];
            if (v.len > 0 and (v[0] == 'a' or v[0] == 'b')) st.active = v[0];
        } else if (std.mem.startsWith(u8, line, "pending=")) {
            const v = line["pending=".len..];
            if (v.len > 0 and (v[0] == 'a' or v[0] == 'b')) st.pending = v[0] else st.pending = 0;
        } else if (std.mem.startsWith(u8, line, "remaining=")) {
            st.remaining = std.fmt.parseInt(u32, line["remaining=".len..], 10) catch 0;
        }
    }
    return st;
}

fn renderState(st: State) [33]u8 {
    var buf: [33]u8 = undefined;
    @memcpy(buf[0..7], "active=");
    buf[7] = st.active;
    buf[8] = '\n';
    @memcpy(buf[9..17], "pending=");
    buf[17] = if (st.pending == 0) '-' else st.pending;
    buf[18] = '\n';
    @memcpy(buf[19..29], "remaining=");
    const r: u32 = @min(st.remaining, 999);
    buf[29] = '0' + @as(u8, @intCast(r / 100));
    buf[30] = '0' + @as(u8, @intCast((r / 10) % 10));
    buf[31] = '0' + @as(u8, @intCast(r % 10));
    buf[32] = '\n';
    return buf;
}

fn readState(root: *uefi.protocol.File) State {
    const f = root.open(state_path, .read, .{}) catch return State{};
    defer f.close() catch {};
    var buf: [128]u8 = undefined;
    const n = f.read(&buf) catch return State{};
    return parseState(buf[0..n]);
}

fn writeState(root: *uefi.protocol.File, st: State) !void {
    const text = renderState(st);
    const f = try root.open(state_path, .read_write_create, .{ .archive = true });
    defer f.close() catch {};
    try f.setPosition(0);
    _ = try f.write(&text);
    try f.flush();
}

fn bootSlot(bs: *uefi.tables.BootServices, devpath: *const uefi.protocol.DevicePath, slot: u8) bool {
    const u16_path = if (slot == 'b') uki_b_path else uki_a_path;
    var fba = std.heap.FixedBufferAllocator.init(&path_buf);
    const dp = devpath.createFileDevicePath(fba.allocator(), u16_path[0..u16_path.len]) catch {
        print("zvmm bootmgr: device path alloc failed\r\n");
        return false;
    };
    const image = bs.loadImage(false, uefi.handle, .{ .device_path = dp }) catch |err| {
        printSlot("zvmm bootmgr: load slot ", slot);
        switch (err) {
            error.SecurityViolation => print(" failed: security violation\r\n"),
            error.NotFound => print(" failed: not found\r\n"),
            error.LoadError => print(" failed: load error\r\n"),
            else => print(" failed\r\n"),
        }
        return false;
    };
    printSlot("zvmm bootmgr: starting slot ", slot);
    print("\r\n");
    _ = bs.startImage(image) catch {
        printSlot("zvmm bootmgr: start slot ", slot);
        print(" failed\r\n");
        return false;
    };
    // Kernel stub should never return; if it does, treat as failure.
    printSlot("zvmm bootmgr: image slot ", slot);
    print(" returned\r\n");
    _ = bs.unloadImage(image) catch {};
    return false;
}

pub fn main() uefi.Status {
    const bs = uefi.system_table.boot_services orelse {
        print("zvmm bootmgr: no boot services\r\n");
        return .unsupported;
    };
    const loaded = (bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) catch null) orelse {
        print("zvmm bootmgr: no LoadedImage protocol\r\n");
        return .unsupported;
    };
    const device_handle = loaded.device_handle orelse uefi.handle;
    const devpath = (bs.handleProtocol(uefi.protocol.DevicePath, device_handle) catch null) orelse {
        print("zvmm bootmgr: no DevicePath on ESP handle\r\n");
        return .unsupported;
    };
    const sfs = (bs.handleProtocol(uefi.protocol.SimpleFileSystem, device_handle) catch null) orelse {
        print("zvmm bootmgr: no SimpleFileSystem on ESP handle\r\n");
        return .unsupported;
    };
    const root = sfs.openVolume() catch {
        print("zvmm bootmgr: open ESP volume failed\r\n");
        return .device_error;
    };

    var st = readState(root);
    print("zvmm bootmgr: state active=");
    printSlot("", st.active);
    print(" pending=");
    if (st.pending == 0) print("-") else printSlot("", st.pending);
    print(" remaining=");
    printNum(st.remaining);
    print("\r\n");

    var target: u8 = st.active;
    var attempted_pending = false;
    if (st.pending != 0) {
        if (st.remaining > 0) {
            target = st.pending;
            st.remaining -= 1;
            attempted_pending = true;
            writeState(root, st) catch {};
            printSlot("zvmm bootmgr: trying pending slot ", target);
            print(" (attempts left=");
            printNum(st.remaining);
            print(")\r\n");
        } else {
            printSlot("zvmm bootmgr: pending slot ", st.pending);
            print(" exhausted, falling back to active slot\r\n");
            st.pending = 0;
            st.remaining = 0;
            writeState(root, st) catch {};
        }
    }

    if (bootSlot(bs, devpath, target)) return .success;

    if (attempted_pending and target != st.active) {
        print("zvmm bootmgr: pending slot failed, falling back to active slot\r\n");
        st.pending = 0;
        st.remaining = 0;
        writeState(root, st) catch {};
        if (bootSlot(bs, devpath, st.active)) return .success;
    }
    print("zvmm bootmgr: all boot attempts failed\r\n");
    return .load_error;
}

fn printNum(v: u32) void {
    var tmp: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch return;
    var w: [16]u16 = undefined;
    if (s.len > w.len - 1) return;
    for (s, 0..) |ch, i| w[i] = ch;
    w[s.len] = 0;
    if (uefi.system_table.con_out) |out| _ = out.outputString(@ptrCast(&w)) catch {};
}
