// zvmm-vmm: VM lifecycle manager daemon.
// - loads config (TOML subset), spawns private dbus-daemon + QEMU per VM
// - QMP control (mouse_set, reset, quit), memory budget admission + LRU eviction
// - control socket (text lines) for zvmm UI and zvmmctl
// - config hot reload (stat polling; apply diffs)
// - admin VM plumbing: virtio-serial control port + virtiofs shares
const std = @import("std");
const c = @import("c");
const config = @import("config.zig");

const MAX_CLIENTS: usize = 16;
const MAX_ARGS: usize = 96;
const MAX_USB_DEVS: usize = 16;

const VmState = enum { stopped, starting, running, stopping, crashed };

fn stateName(s: VmState) []const u8 {
    return switch (s) {
        .stopped => "stopped",
        .starting => "starting",
        .running => "running",
        .stopping => "stopping",
        .crashed => "crashed",
    };
}

const UsbAttached = struct {
    key_buf: [64]u8 = undefined,
    key_len: u8 = 0,
    addr: u32 = 0,
    id_buf: [24]u8 = undefined,
    id_len: u8 = 0,
};

const VmRt = struct {
    cfg: config.VmConfig,
    name: [:0]const u8,
    state: VmState = .stopped,
    qemu_pid: c.pid_t = 0,
    dbus_pid: c.pid_t = 0,
    qmp_fd: c_int = -1,
    qmp_acc: [8192]u8 = undefined,
    qmp_len: usize = 0,
    fs_pids: [config.MAX_SHARES + 1]c.pid_t = @splat(0),
    ctl_fd: c_int = -1,
    last_used_ms: i64 = 0,
    usb_devs: [MAX_USB_DEVS]UsbAttached = @splat(.{}),
    usb_count: usize = 0,
    last_usb_scan_ms: i64 = 0,
};

const Client = struct {
    fd: c_int = -1,
    subscribed: bool = false,
    is_admin: bool = false,
    admin_for: i32 = -1,
    buf: [4096]u8 = undefined,
    len: usize = 0,
};

const Vmm = struct {
    arena: std.mem.Allocator,
    config_path: [:0]const u8,
    cfg: config.Config,
    vms: []VmRt,
    vm_count: usize = 0,
    run_dir: []const u8,
    listen_fd: c_int = -1,
    clients: []Client,
    current_focus_buf: [64]u8 = @splat(0),
    current_focus_len: usize = 0,
    last_cfg_mtime: i64 = 0,
    last_cfg_nsec: i64 = 0,
    last_cfg_size: i64 = 0,
    last_reload_check_ms: i64 = 0,
    quit_requested: bool = false,
    screen_w: u32 = 0,
    screen_h: u32 = 0,
};

var g_stop_requested: bool = false;
var g_usb_seq: u32 = 0;

fn onSignal(sig: c_int) callconv(.c) void {
    _ = sig;
    g_stop_requested = true;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.tv_nsec)), 1_000_000);
}

fn sleepMs(ms: u32) void {
    _ = c.usleep(ms * 1000);
}

fn pathZ(vmm: *Vmm, comptime fmt: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(vmm.arena, fmt, args, 0) catch @panic("oom");
}

fn writeAllFd(fd: c_int, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn readFileAlloc(ally: std.mem.Allocator, path_z: [*:0]const u8) ?[]u8 {
    const f = c.fopen(path_z, "rb") orelse return null;
    defer _ = c.fclose(f);
    _ = c.fseek(f, 0, c.SEEK_END);
    const size = c.ftell(f);
    if (size < 0 or size > 1024 * 1024) return null;
    _ = c.fseek(f, 0, c.SEEK_SET);
    const buf = ally.alloc(u8, @intCast(size)) catch return null;
    const n = c.fread(buf.ptr, 1, buf.len, f);
    return buf[0..n];
}

// ---------- client / event helpers ----------

fn writeClient(cv: *Client, data: []const u8) void {
    if (cv.fd >= 0) writeAllFd(cv.fd, data);
}

fn broadcast(vmm: *Vmm, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    for (vmm.clients) |*cv| {
        if (cv.fd >= 0 and cv.subscribed) writeClient(cv, msg);
    }
}

fn setState(vmm: *Vmm, idx: usize, st: VmState) void {
    if (idx >= vmm.vm_count) return;
    if (vmm.vms[idx].state == st) return;
    vmm.vms[idx].state = st;
    broadcast(vmm, "event vm {s} {s}\n", .{ vmm.vms[idx].cfg.name, stateName(st) });
}

fn removeClientByFd(vmm: *Vmm, fd: c_int) void {
    for (vmm.clients) |*cv| {
        if (cv.fd == fd) {
            _ = c.close(cv.fd);
            cv.fd = -1;
            cv.subscribed = false;
            cv.is_admin = false;
            cv.admin_for = -1;
            cv.len = 0;
            return;
        }
    }
}

fn addClientFd(vmm: *Vmm, fd: c_int, is_admin: bool, admin_for: i32) bool {
    for (vmm.clients) |*cv| {
        if (cv.fd < 0) {
            cv.fd = fd;
            cv.subscribed = false;
            cv.is_admin = is_admin;
            cv.admin_for = admin_for;
            cv.len = 0;
            return true;
        }
    }
    return false;
}

// ---------- QMP ----------

fn qmpReadLine(vm: *VmRt, out: []u8, timeout_ms: i32) ?[]const u8 {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (std.mem.indexOfScalar(u8, vm.qmp_acc[0..vm.qmp_len], '\n')) |nl| {
            var line = vm.qmp_acc[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            const copy_len = @min(out.len, line.len);
            @memcpy(out[0..copy_len], line[0..copy_len]);
            const rest = vm.qmp_len - (nl + 1);
            if (rest > 0) {
                std.mem.copyForwards(u8, vm.qmp_acc[0..rest], vm.qmp_acc[nl + 1 .. vm.qmp_len]);
            }
            vm.qmp_len = rest;
            return out[0..copy_len];
        }
        if (vm.qmp_len >= vm.qmp_acc.len) {
            vm.qmp_len = 0;
            return null;
        }
        const remain = deadline - nowMs();
        if (remain <= 0) return null;
        var pfd: c.struct_pollfd = .{ .fd = vm.qmp_fd, .events = c.POLLIN, .revents = 0 };
        const pr = c.poll(&pfd, 1, @intCast(remain));
        if (pr <= 0) return null;
        const n = c.zvmm_read(vm.qmp_fd, @ptrCast(&vm.qmp_acc[vm.qmp_len]), @intCast(vm.qmp_acc.len - vm.qmp_len));
        if (n == -2) continue;
        if (n <= 0) return null;
        vm.qmp_len += @intCast(n);
    }
}

fn qmpSend(vm: *VmRt, line: []const u8) bool {
    if (vm.qmp_fd < 0) return false;
    var buf: [1024]u8 = undefined;
    if (line.len + 1 > buf.len) return false;
    @memcpy(buf[0..line.len], line);
    buf[line.len] = '\n';
    writeAllFd(vm.qmp_fd, buf[0 .. line.len + 1]);
    return true;
}

fn qmpCall(vm: *VmRt, cmd: []const u8, out: []u8, timeout_ms: i32) ?[]const u8 {
    if (!qmpSend(vm, cmd)) return null;
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        const line = qmpReadLine(vm, out, @intCast(@max(1, deadline - nowMs()))) orelse return null;
        if (std.mem.indexOf(u8, line, "\"return\"") != null or std.mem.indexOf(u8, line, "\"error\"") != null) {
            return line;
        }
        // ignore async events / greeting
    }
    return null;
}

fn qmpActivateTablet(vm: *VmRt) void {
    var resp: [4096]u8 = undefined;
    const r = qmpCall(vm, "{\"execute\":\"query-mice\"}", &resp, 2000) orelse return;
    if (std.mem.indexOf(u8, r, "\"error\"") != null) return;
    const abs_pos = std.mem.indexOf(u8, r, "\"absolute\": true") orelse return;
    const idx_pos = std.mem.lastIndexOf(u8, r[0..abs_pos], "\"index\":") orelse return;
    var i = idx_pos + "\"index\":".len;
    while (i < r.len and (r[i] == ' ' or r[i] == '\t')) i += 1;
    const start = i;
    while (i < r.len and r[i] >= '0' and r[i] <= '9') i += 1;
    if (i == start) return;
    const idx = std.fmt.parseInt(u32, r[start..i], 10) catch return;
    var cmd_buf: [256]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "{{\"execute\":\"human-monitor-command\",\"arguments\":{{\"command-line\":\"mouse_set {d}\"}}}}", .{idx}) catch return;
    var resp2: [1024]u8 = undefined;
    _ = qmpCall(vm, cmd, &resp2, 2000);
    std.debug.print("[vmm] {s}: activated absolute pointer (mouse_set {d})\n", .{ vm.cfg.name, idx });
}

fn qmpDrain(vm: *VmRt) void {
    if (vm.qmp_fd < 0) return;
    while (true) {
        if (vm.qmp_len >= vm.qmp_acc.len) vm.qmp_len = 0;
        const n = c.zvmm_read(vm.qmp_fd, @ptrCast(&vm.qmp_acc[vm.qmp_len]), @intCast(vm.qmp_acc.len - vm.qmp_len));
        if (n <= 0) break;
        vm.qmp_len += @intCast(n);
    }
    // pull complete lines out and log SHUTDOWN etc.
    while (std.mem.indexOfScalar(u8, vm.qmp_acc[0..vm.qmp_len], '\n')) |nl| {
        const line = vm.qmp_acc[0..nl];
        if (std.mem.indexOf(u8, line, "\"event\"") != null and std.mem.indexOf(u8, line, "SHUTDOWN") != null) {
            std.debug.print("[vmm] {s}: qmp event SHUTDOWN\n", .{vm.cfg.name});
        }
        const rest = vm.qmp_len - (nl + 1);
        if (rest > 0) std.mem.copyForwards(u8, vm.qmp_acc[0..rest], vm.qmp_acc[nl + 1 .. vm.qmp_len]);
        vm.qmp_len = rest;
    }
}

// ---------- USB hotplug ----------

fn usbParseLine(line: []const u8, bus_s: *[]const u8, addr: *u32, port_s: *[]const u8) bool {
    var b: []const u8 = "";
    var a: []const u8 = "";
    var p: []const u8 = "";
    var tok = std.mem.tokenizeAny(u8, line, " \t");
    while (tok.next()) |t| {
        if (std.mem.startsWith(u8, t, "bus=")) b = t[4..]
        else if (std.mem.startsWith(u8, t, "addr=")) a = t[5..]
        else if (std.mem.startsWith(u8, t, "port=")) p = t[5..];
    }
    if (b.len == 0 or a.len == 0 or p.len == 0) return false;
    const av = std.fmt.parseInt(u32, a, 10) catch return false;
    bus_s.* = b;
    addr.* = av;
    port_s.* = p;
    return true;
}

fn usbMakeKey(buf: *[64]u8, bus_s: []const u8, port_s: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf[0..], "{s}/{s}", .{ bus_s, port_s }) catch null;
}

fn usbFind(vm: *VmRt, key: []const u8) ?usize {
    for (0..vm.usb_count) |i| {
        const e = &vm.usb_devs[i];
        if (std.mem.eql(u8, e.key_buf[0..e.key_len], key)) return i;
    }
    return null;
}

fn usbRemove(vm: *VmRt, idx: usize) void {
    const last = vm.usb_count - 1;
    if (idx != last) vm.usb_devs[idx] = vm.usb_devs[last];
    vm.usb_count = last;
}

fn usbRecord(vm: *VmRt, key: []const u8, addr: u32) ?[]const u8 {
    if (vm.usb_count >= MAX_USB_DEVS) return null;
    const e = &vm.usb_devs[vm.usb_count];
    const kl = @min(key.len, e.key_buf.len);
    @memcpy(e.key_buf[0..kl], key[0..kl]);
    e.key_len = @intCast(kl);
    e.addr = addr;
    g_usb_seq +%= 1;
    if (g_usb_seq == 0) g_usb_seq = 1;
    const id = std.fmt.bufPrint(e.id_buf[0..], "zvusb_{d}", .{g_usb_seq}) catch return null;
    e.id_len = @intCast(id.len);
    vm.usb_count += 1;
    return e.id_buf[0..e.id_len];
}

fn usbScanOnBus(text: []const u8, key: []const u8) bool {
    var lit = std.mem.splitScalar(u8, text, '\n');
    while (lit.next()) |line| {
        if (line.len == 0) continue;
        var bs: []const u8 = "";
        var addr: u32 = 0;
        var ps: []const u8 = "";
        if (!usbParseLine(line, &bs, &addr, &ps)) continue;
        var kb: [64]u8 = undefined;
        const k = usbMakeKey(&kb, bs, ps) orelse continue;
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

fn qmpUsbDel(vm: *VmRt, id: []const u8) void {
    var cmdbuf: [256]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmdbuf, "{{\"execute\":\"device_del\",\"arguments\":{{\"id\":\"{s}\"}}}}", .{id}) catch return;
    var resp: [2048]u8 = undefined;
    if (qmpCall(vm, cmd, &resp, 1000)) |r| {
        if (std.mem.indexOf(u8, r, "\"error\"") != null) {
            std.debug.print("[vmm] {s}: usb del {s} failed: {s}\n", .{ vm.cfg.name, id, r });
        }
    } else {
        std.debug.print("[vmm] {s}: usb del {s} timeout\n", .{ vm.cfg.name, id });
    }
}

fn qmpUsbAdd(vm: *VmRt, id: []const u8, bus: u32, addr: u32) bool {
    // Use hostdevice instead of hostbus/hostaddr: a running QEMU's libusb
    // device cache can stay stale after a device re-enumerates on the same
    // port, while opening /dev/bus/usb/BBB/DDD directly always sees the new
    // device.
    var pathbuf: [48]u8 = undefined;
    const node = std.fmt.bufPrint(&pathbuf, "/dev/bus/usb/{d:0>3}/{d:0>3}", .{ bus, addr }) catch return false;
    var cmdbuf: [512]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmdbuf, "{{\"execute\":\"device_add\",\"arguments\":{{\"driver\":\"usb-host\",\"id\":\"{s}\",\"bus\":\"xhci0.0\",\"hostdevice\":\"{s}\"}}}}", .{ id, node }) catch return false;
    var resp: [2048]u8 = undefined;
    const r = qmpCall(vm, cmd, &resp, 2000) orelse {
        std.debug.print("[vmm] {s}: usb add {s} timeout\n", .{ vm.cfg.name, id });
        return false;
    };
    if (std.mem.indexOf(u8, r, "\"error\"") != null) {
        std.debug.print("[vmm] {s}: usb add {s} failed: {s}\n", .{ vm.cfg.name, id, r });
        return false;
    }
    return true;
}

fn usbHotplugTick(vmm: *Vmm) void {
    const now = nowMs();
    for (0..vmm.vm_count) |vi| {
        const vm = &vmm.vms[vi];
        if (vm.state != .running or vm.qmp_fd < 0) continue;
        const raw = vm.cfg.usb_buses orelse continue;
        const buses = std.mem.trim(u8, raw, " \t");
        if (buses.len == 0 or buses.len >= 63) continue;
        if (now - vm.last_usb_scan_ms < 500) continue;
        vm.last_usb_scan_ms = now;
        var bz: [64]u8 = @splat(0);
        @memcpy(bz[0..buses.len], buses);
        var ubuf: [2048]u8 = @splat(0);
        const n = c.zvmm_usb_host_scan(@ptrCast(&bz), @ptrCast(&ubuf), ubuf.len);
        if (n < 0) continue;
        const ulen = std.mem.indexOfScalar(u8, ubuf[0..], 0) orelse ubuf.len;
        const text = ubuf[0..ulen];

        // remove unplugged devices
        var idx: usize = 0;
        while (idx < vm.usb_count) {
            const e = &vm.usb_devs[idx];
            var keybuf: [64]u8 = undefined;
            const klen: usize = e.key_len;
            @memcpy(keybuf[0..klen], e.key_buf[0..klen]);
            if (!usbScanOnBus(text, keybuf[0..klen])) {
                var idbuf: [24]u8 = undefined;
                const ilen: usize = e.id_len;
                @memcpy(idbuf[0..ilen], e.id_buf[0..ilen]);
                std.debug.print("[vmm] {s}: usb unplug {s}\n", .{ vm.cfg.name, keybuf[0..klen] });
                qmpUsbDel(vm, idbuf[0..ilen]);
                usbRemove(vm, idx);
                continue;
            }
            idx += 1;
        }

        // add newly inserted devices (or replace a device on the same port)
        var lit = std.mem.splitScalar(u8, text, '\n');
        while (lit.next()) |line| {
            if (line.len == 0) continue;
            var bs: []const u8 = "";
            var addr: u32 = 0;
            var ps: []const u8 = "";
            if (!usbParseLine(line, &bs, &addr, &ps)) continue;
            const bus_num = std.fmt.parseInt(u32, bs, 10) catch continue;
            var kb: [64]u8 = undefined;
            const key = usbMakeKey(&kb, bs, ps) orelse continue;
            if (usbFind(vm, key)) |ei| {
                if (vm.usb_devs[ei].addr == addr) continue;
                var idbuf: [24]u8 = undefined;
                const ilen: usize = vm.usb_devs[ei].id_len;
                @memcpy(idbuf[0..ilen], vm.usb_devs[ei].id_buf[0..ilen]);
                std.debug.print("[vmm] {s}: usb replace {s}\n", .{ vm.cfg.name, key });
                qmpUsbDel(vm, idbuf[0..ilen]);
                usbRemove(vm, ei);
            }
            if (vm.usb_count >= MAX_USB_DEVS) continue;
            const id = usbRecord(vm, key, addr) orelse continue;
            if (qmpUsbAdd(vm, id, bus_num, addr)) {
                std.debug.print("[vmm] {s}: usb hotplug {s} bus={d} addr={d}\n", .{ vm.cfg.name, key, bus_num, addr });
            } else {
                vm.usb_count -= 1;
            }
        }
    }
}

// ---------- process management ----------

fn addArgS(ally: std.mem.Allocator, argv: *[MAX_ARGS]?[*:0]u8, argc: *usize, s: []const u8) void {
    if (argc.* + 1 < argv.len) {
        const z = ally.dupeSentinel(u8, s, 0) catch return;
        argv[argc.*] = z.ptr;
        argc.* += 1;
    }
}

fn addArgFmt(vmm: *Vmm, argv: *[MAX_ARGS]?[*:0]u8, argc: *usize, comptime fmt: []const u8, args: anytype) void {
    const s = pathZ(vmm, fmt, args);
    addArgS(vmm.arena, argv, argc, s);
}

fn waitForPath(path_z: [*:0]const u8, timeout_ms: u32) bool {
    var waited: u32 = 0;
    while (waited < timeout_ms) : (waited += 20) {
        if (c.zvmm_path_exists(path_z) == 1) return true;
        sleepMs(20);
    }
    return c.zvmm_path_exists(path_z) == 1;
}

fn killAndReap(pid: c.pid_t) void {
    if (pid <= 0) return;
    _ = c.zvmm_kill(pid, c.SIGTERM);
    var waited: u32 = 0;
    while (waited < 500) : (waited += 20) {
        var st: c_int = 0;
        const r = c.waitpid(pid, &st, c.WNOHANG);
        if (r == pid or r < 0) return;
        sleepMs(20);
    }
    _ = c.zvmm_kill(pid, c.SIGKILL);
    var st: c_int = 0;
    _ = c.waitpid(pid, &st, 0);
}

fn cleanupRemnants(vmm: *Vmm, idx: usize) void {
    const vm = &vmm.vms[idx];
    if (vm.dbus_pid > 0) {
        killAndReap(vm.dbus_pid);
        vm.dbus_pid = 0;
    }
    for (0..vm.fs_pids.len) |s| {
        if (vm.fs_pids[s] > 0) {
            killAndReap(vm.fs_pids[s]);
            vm.fs_pids[s] = 0;
        }
    }
    if (vm.ctl_fd >= 0) {
        removeClientByFd(vmm, vm.ctl_fd);
        vm.ctl_fd = -1;
    }
}

fn spawnDbus(vmm: *Vmm, vm: *VmRt, bus_z: [:0]const u8) c.pid_t {
    const log = pathZ(vmm, "{s}/logs/dbus-{s}.log", .{ vmm.run_dir, vm.cfg.name });
    _ = c.unlink(bus_z.ptr);
    var argv: [MAX_ARGS]?[*:0]u8 = @splat(null);
    var argc: usize = 0;
    addArgS(vmm.arena, &argv, &argc, vmm.cfg.system.dbus_daemon);
    addArgS(vmm.arena, &argv, &argc, "--session");
    addArgFmt(vmm, &argv, &argc, "--address=unix:path={s}", .{bus_z});
    addArgS(vmm.arena, &argv, &argc, "--nofork");
    addArgS(vmm.arena, &argv, &argc, "--nopidfile");
    const pid = c.zvmm_spawn(@ptrCast(&argv), log.ptr);
    if (pid <= 0) return 0;
    if (!waitForPath(bus_z.ptr, 2000)) {
        std.debug.print("[vmm] {s}: dbus socket did not appear at {s}\n", .{ vm.cfg.name, bus_z });
        killAndReap(pid);
        return 0;
    }
    sleepMs(30);
    return pid;
}

const ShareSpec = struct { tag: []const u8, dir: []const u8 };

fn parseShare(spec: []const u8) ?ShareSpec {
    const pos = std.mem.indexOfScalar(u8, spec, ':') orelse return null;
    if (pos == 0 or pos + 1 >= spec.len) return null;
    return .{ .tag = spec[0..pos], .dir = spec[pos + 1 ..] };
}

fn spawnVirtiofsd(vmm: *Vmm, vm: *VmRt, share_idx: usize, spec: ShareSpec, sock_z: [:0]const u8) c.pid_t {
    const log = pathZ(vmm, "{s}/logs/virtiofsd-{s}-{d}.log", .{ vmm.run_dir, vm.cfg.name, share_idx });
    _ = c.unlink(sock_z.ptr);
    var argv: [MAX_ARGS]?[*:0]u8 = @splat(null);
    var argc: usize = 0;
    addArgS(vmm.arena, &argv, &argc, vmm.cfg.system.virtiofsd);
    addArgS(vmm.arena, &argv, &argc, "--shared-dir");
    addArgFmt(vmm, &argv, &argc, "{s}", .{spec.dir});
    addArgS(vmm.arena, &argv, &argc, "--socket-path");
    addArgFmt(vmm, &argv, &argc, "{s}", .{sock_z});
    addArgS(vmm.arena, &argv, &argc, "--sandbox=none");
    addArgS(vmm.arena, &argv, &argc, "--seccomp=none");
    addArgS(vmm.arena, &argv, &argc, "--cache=auto");
    const pid = c.zvmm_spawn(@ptrCast(&argv), log.ptr);
    if (pid <= 0) return 0;
    if (!waitForPath(sock_z.ptr, 2000)) {
        std.debug.print("[vmm] {s}: virtiofsd socket did not appear at {s}\n", .{ vm.cfg.name, sock_z });
        killAndReap(pid);
        return 0;
    }
    return pid;
}

fn diskFormat(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".qcow2")) return "qcow2";
    return "raw";
}

fn writeFile(path_z: [*:0]const u8, data: []const u8, mode: c.mode_t) bool {
    const f = c.fopen(path_z, "wb") orelse return false;
    defer _ = c.fclose(f);
    _ = c.fwrite(data.ptr, 1, data.len, f);
    _ = c.chmod(path_z, mode);
    return true;
}

fn validIfaceName(s: []const u8) bool {
    if (s.len == 0 or s.len > 15) return false;
    for (s) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.')) return false;
    }
    return true;
}

fn makeMac(ally: std.mem.Allocator, name: []const u8) [:0]const u8 {
    var h: u32 = 2166136261;
    for (name) |ch| {
        h ^= @as(u32, ch);
        h *%= 16777619;
    }
    const b0: u8 = @intCast((h >> 16) & 0xFF);
    const b1: u8 = @intCast((h >> 8) & 0xFF);
    const b2: u8 = @intCast(h & 0xFF);
    return std.fmt.allocPrintSentinel(ally, "52:54:00:{x:0>2}:{x:0>2}:{x:0>2}", .{ b0, b1, b2 }, 0) catch @panic("oom");
}

fn tapName(ally: std.mem.Allocator, name: []const u8) [:0]const u8 {
    var buf: [16]u8 = undefined;
    const prefix = "zvmm-";
    var len: usize = 0;
    for (prefix) |ch| {
        buf[len] = ch;
        len += 1;
    }
    var h: u32 = 2166136261;
    for (name) |ch| {
        h ^= @as(u32, ch);
        h *%= 16777619;
    }
    if (prefix.len + name.len <= 15) {
        for (name) |ch| {
            buf[len] = ch;
            len += 1;
        }
    } else {
        const keep = @min(name.len, 15 - prefix.len - 5);
        for (name[0..keep]) |ch| {
            buf[len] = ch;
            len += 1;
        }
        buf[len] = '-';
        len += 1;
        const tail = std.fmt.bufPrint(buf[len..], "{x:0>4}", .{h & 0xFFFF}) catch @panic("oom");
        len += tail.len;
    }
    return ally.dupeSentinel(u8, buf[0..len], 0) catch @panic("oom");
}

fn validShareTag(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-')) return false;
    }
    return true;
}

fn prepareSharedDir(vmm: *Vmm) bool {
    if (vmm.cfg.system.share_dir.len == 0) return true;
    if (!validShareTag(vmm.cfg.system.share_tag)) {
        std.debug.print("[vmm] invalid share_tag '{s}'\n", .{vmm.cfg.system.share_tag});
        return false;
    }
    const sd = pathZ(vmm, "{s}", .{vmm.cfg.system.share_dir});
    if (c.zvmm_mkdir_p(sd.ptr) != 0) {
        std.debug.print("[vmm] failed to create shared dir {s}\n", .{sd});
        return false;
    }
    return true;
}

fn writeIfupScript(vmm: *Vmm) bool {
    const bridge = vmm.cfg.system.bridge;
    if (bridge.len > 0 and !validIfaceName(bridge)) {
        std.debug.print("[vmm] invalid bridge name '{s}'\n", .{bridge});
        return false;
    }
    const ifup_z = pathZ(vmm, "{s}/zvmm-ifup.sh", .{vmm.run_dir});
    var script_buf: [512]u8 = undefined;
    const script_s = if (bridge.len > 0)
        (std.fmt.bufPrint(&script_buf, "#!/bin/sh\nif [ -x /usr/sbin/zvmm-bridge-up ]; then /usr/sbin/zvmm-bridge-up {s} >/dev/null 2>&1 || true; fi\nip link set dev \"$1\" master {s} up\n", .{ bridge, bridge }) catch "")
    else
        "#!/bin/sh\nip link set dev \"$1\" up\n";
    return writeFile(ifup_z.ptr, script_s, 0o755);
}

fn startVm(vmm: *Vmm, idx: usize) !void {
    if (idx >= vmm.vm_count) return error.UnknownVm;
    const vm = &vmm.vms[idx];
    if (vm.state == .running or vm.state == .starting) return;
    const budget = vmm.cfg.system.memory_budget;
    if (vm.cfg.memory_bytes > budget) return error.BudgetExceeded;

    // memory budget admission with LRU eviction of evictable VMs
    while (memUsed(vmm) + vm.cfg.memory_bytes > budget) {
        const victim = pickVictim(vmm, idx) orelse return error.BudgetExceeded;
        std.debug.print("[vmm] evict {s} (memory budget {d}MB, need {d}MB, used {d}MB)\n", .{
            vmm.vms[victim].cfg.name, budget >> 20, vm.cfg.memory_bytes >> 20, memUsed(vmm) >> 20,
        });
        stopVm(vmm, victim);
    }

    setState(vmm, idx, .starting);
    vm.usb_count = 0;
    vm.last_usb_scan_ms = 0;
    std.debug.print("[vmm] start {s}\n", .{vm.cfg.name});
    if (vm.cfg.network == .tap) {
        const tap_clean = tapName(vmm.arena, vm.cfg.name);
        _ = c.zvmm_tap_cleanup(tap_clean.ptr);
    }

    const bus_z = pathZ(vmm, "{s}/bus/{s}.sock", .{ vmm.run_dir, vm.cfg.name });
    const qmp_z = pathZ(vmm, "{s}/qmp/{s}.sock", .{ vmm.run_dir, vm.cfg.name });
    const qemu_log = pathZ(vmm, "{s}/logs/{s}.log", .{ vmm.run_dir, vm.cfg.name });
    const ctl_z = pathZ(vmm, "{s}/admin/{s}-ctl.sock", .{ vmm.run_dir, vm.cfg.name });
    _ = c.unlink(qmp_z.ptr);
    _ = c.unlink(ctl_z.ptr);

    const dbus_pid = spawnDbus(vmm, vm, bus_z);
    if (dbus_pid <= 0) {
        setState(vmm, idx, .crashed);
        return error.SpawnFailed;
    }
    vm.dbus_pid = dbus_pid;

    // virtiofs shares: optional global shared dir (all VMs) + per-VM shares
    var share_socks: [config.MAX_SHARES + 1]?[:0]const u8 = @splat(null);
    var share_specs: [config.MAX_SHARES + 1]?ShareSpec = @splat(null);
    var share_total: usize = 0;
    if (vmm.cfg.system.share_dir.len > 0) {
        const tag = if (vmm.cfg.system.share_tag.len > 0) vmm.cfg.system.share_tag else "share";
        share_specs[0] = .{ .tag = tag, .dir = vmm.cfg.system.share_dir };
        share_total = 1;
    }
    for (0..vm.cfg.share_count) |ci| {
        const spec_raw = vm.cfg.shares[ci] orelse continue;
        const spec = parseShare(spec_raw) orelse {
            std.debug.print("[vmm] {s}: invalid share spec '{s}' (expected tag:/path)\n", .{ vm.cfg.name, spec_raw });
            continue;
        };
        if (share_total >= share_specs.len) {
            std.debug.print("[vmm] {s}: too many shares, ignoring '{s}'\n", .{ vm.cfg.name, spec_raw });
            break;
        }
        share_specs[share_total] = spec;
        share_total += 1;
    }
    for (0..share_total) |si| {
        const spec = share_specs[si].?;
        const sock_z = pathZ(vmm, "{s}/virtiofsd/{s}-{d}.sock", .{ vmm.run_dir, vm.cfg.name, si });
        const fs_pid = spawnVirtiofsd(vmm, vm, si, spec, sock_z);
        if (fs_pid <= 0) {
            std.debug.print("[vmm] {s}: failed to start virtiofsd for share '{s}:{s}'\n", .{ vm.cfg.name, spec.tag, spec.dir });
            cleanupRemnants(vmm, idx);
            setState(vmm, idx, .crashed);
            return error.SpawnFailed;
        }
        vm.fs_pids[si] = fs_pid;
        share_socks[si] = sock_z;
    }

    var argv: [MAX_ARGS]?[*:0]u8 = @splat(null);
    var argc: usize = 0;
    addArgS(vmm.arena, &argv, &argc, vmm.cfg.system.qemu);
    addArgS(vmm.arena, &argv, &argc, "-name");
    addArgFmt(vmm, &argv, &argc, "{s}", .{vm.cfg.name});
    var accel_s: []const u8 = vmm.cfg.system.accel;
    if (std.mem.eql(u8, accel_s, "auto")) {
        accel_s = if (c.zvmm_path_exists("/dev/kvm") == 1) "kvm" else "tcg";
    }
    if (!std.mem.eql(u8, accel_s, "kvm") and !std.mem.eql(u8, accel_s, "tcg")) {
        accel_s = "kvm";
    }
    addArgS(vmm.arena, &argv, &argc, "-M");
    addArgFmt(vmm, &argv, &argc, "pc,accel={s}", .{accel_s});
    addArgS(vmm.arena, &argv, &argc, "-cpu");
    if (vm.cfg.hyperv and std.mem.eql(u8, accel_s, "kvm")) {
        addArgS(vmm.arena, &argv, &argc, "host,hv_relaxed,hv_vapic,hv_spinlocks=0x1fff,hv_time,hv_reset,hv_vpindex,hv_runtime,hv_vendor_id=Microsoft Hv");
    } else {
        addArgS(vmm.arena, &argv, &argc, if (std.mem.eql(u8, accel_s, "kvm")) "host" else "max");
    }
    addArgS(vmm.arena, &argv, &argc, "-m");
    addArgFmt(vmm, &argv, &argc, "{d}", .{vm.cfg.memory_bytes >> 20});
    if (vmm.cfg.system.share_dir.len > 0 or vm.cfg.share_count > 0) {
        // virtiofs (vhost-user-fs) requires guest RAM backed by shared memfd.
        addArgS(vmm.arena, &argv, &argc, "-object");
        addArgFmt(vmm, &argv, &argc, "memory-backend-memfd,id=mem,size={d}M,share=on", .{vm.cfg.memory_bytes >> 20});
        addArgS(vmm.arena, &argv, &argc, "-numa");
        addArgS(vmm.arena, &argv, &argc, "node,memdev=mem");
    }
    addArgS(vmm.arena, &argv, &argc, "-smp");
    if (vm.cfg.vcpus > 1) {
        addArgFmt(vmm, &argv, &argc, "{d},sockets=1,cores={d},threads=1", .{ vm.cfg.vcpus, vm.cfg.vcpus });
    } else {
        addArgFmt(vmm, &argv, &argc, "{d}", .{vm.cfg.vcpus});
    }
    addArgS(vmm.arena, &argv, &argc, "-nodefaults");

    switch (vm.cfg.video) {
        .vga => {
            addArgS(vmm.arena, &argv, &argc, "-vga");
            addArgS(vmm.arena, &argv, &argc, "std");
            addArgFmt(vmm, &argv, &argc, "dbus,addr=unix:path={s}", .{bus_z});
        },
        .virtio_2d => {
            addArgS(vmm.arena, &argv, &argc, "-device");
            if (vmm.screen_w > 0 and vmm.screen_h > 0) {
                addArgFmt(vmm, &argv, &argc, "virtio-gpu-pci,xres={d},yres={d}", .{ vmm.screen_w, vmm.screen_h });
            } else {
                addArgS(vmm.arena, &argv, &argc, "virtio-gpu-pci");
            }
            addArgFmt(vmm, &argv, &argc, "dbus,addr=unix:path={s}", .{bus_z});
        },
        .virtio_gl => {
            // virtio-vga-gl keeps VGA compatibility (so guests without a
            // virtio-gpu WDDM/VirGL driver, e.g. Windows 7, still get a
            // display) while exposing VirtIO-GPU 3D/virgl via OpenGL.
            addArgS(vmm.arena, &argv, &argc, "-device");
            if (vmm.screen_w > 0 and vmm.screen_h > 0) {
                addArgFmt(vmm, &argv, &argc, "virtio-vga-gl,xres={d},yres={d}", .{ vmm.screen_w, vmm.screen_h });
            } else {
                addArgS(vmm.arena, &argv, &argc, "virtio-vga-gl");
            }
            addArgFmt(vmm, &argv, &argc, "dbus,addr=unix:path={s},gl=on", .{bus_z});
        },
        .virtio_gl_pci => {
            // Native Linux guests (direct kernel boot): headless virtio-gpu
            // PCI device with virgl OpenGL + Venus Vulkan (blob resources)
            // exposed through the host GPU, avoiding VGA fallback.
            addArgS(vmm.arena, &argv, &argc, "-device");
            if (vmm.screen_w > 0 and vmm.screen_h > 0) {
                addArgFmt(vmm, &argv, &argc, "virtio-gpu-gl-pci,xres={d},yres={d},hostmem=256M,blob=true,venus=on", .{ vmm.screen_w, vmm.screen_h });
            } else {
                addArgS(vmm.arena, &argv, &argc, "virtio-gpu-gl-pci,hostmem=256M,blob=true,venus=on");
            }
            addArgFmt(vmm, &argv, &argc, "dbus,addr=unix:path={s},gl=on", .{bus_z});
        },
    }
    // display arg must be preceded by "-display"
    // insert it correctly: we appended the value; build with -display properly below
    // (patch: we appended value without "-display"; easiest is to reconstruct by
    //  pushing "-display" before value; do it via a second array)
    // -- rebuild display part: pop the last value and push two args
    {
        const disp_val = argv[argc - 1];
        argc -= 1;
        addArgS(vmm.arena, &argv, &argc, "-display");
        argv[argc] = disp_val;
        argc += 1;
    }

    // Keep the legacy UHCI controller (and its PCI slot) for compatibility;
    // the pointer tablet is attached to the high-speed xHCI controller below.
    addArgS(vmm.arena, &argv, &argc, "-usb");

    // Optional host ALSA sound card mapped to guest as Intel HDA duplex codec.
    if (vm.cfg.audio) |audio_raw| {
        const a = std.mem.trim(u8, audio_raw, " \t");
        if (a.len > 0 and !std.mem.eql(u8, a, "none") and !std.mem.eql(u8, a, "off") and
            !std.mem.eql(u8, a, "0") and !std.mem.eql(u8, a, "false")) {
            var dev_src: []const u8 = a;
            if (std.mem.eql(u8, a, "alsa") or std.mem.eql(u8, a, "on") or std.mem.eql(u8, a, "true") or std.mem.eql(u8, a, "1")) {
                dev_src = "plughw:0,0";
            }
            var ebuf: [256]u8 = undefined;
            var eu: usize = 0;
            for (dev_src) |ch| {
                if (ch == ',') {
                    if (eu + 2 <= ebuf.len) {
                        ebuf[eu] = ','; ebuf[eu + 1] = ','; eu += 2;
                    }
                } else if (eu < ebuf.len) {
                    ebuf[eu] = ch; eu += 1;
                }
            }
            const dev = ebuf[0..eu];
            addArgS(vmm.arena, &argv, &argc, "-audiodev");
            addArgFmt(vmm, &argv, &argc, "alsa,id=aud0,out.dev={s},in.dev={s}", .{ dev, dev });
            addArgS(vmm.arena, &argv, &argc, "-device");
            addArgS(vmm.arena, &argv, &argc, "intel-hda");
            addArgS(vmm.arena, &argv, &argc, "-device");
            addArgS(vmm.arena, &argv, &argc, "hda-duplex,audiodev=aud0");
            std.debug.print("[vmm] {s}: audio=alsa dev={s}\n", .{ vm.cfg.name, dev_src });
        }
    }

    switch (vm.cfg.network) {
        .none => {},
        .user => {
            var nd_buf: [1024]u8 = undefined;
            const pre = std.fmt.bufPrint(&nd_buf, "user,id=n0", .{}) catch "";
            var used: usize = pre.len;
            for (0..vm.cfg.hostfwd_count) |fi| {
                const hf = vm.cfg.hostfwd[fi] orelse continue;
                const part = std.fmt.bufPrint(nd_buf[used..], ",hostfwd={s}", .{hf}) catch break;
                used += part.len;
            }
            addArgS(vmm.arena, &argv, &argc, "-netdev");
            addArgS(vmm.arena, &argv, &argc, nd_buf[0..used]);
            addArgS(vmm.arena, &argv, &argc, "-device");
            const mac = makeMac(vmm.arena, vm.cfg.name);
            if (vm.cfg.nic == .e1000) {
                addArgFmt(vmm, &argv, &argc, "e1000,netdev=n0,mac={s}", .{mac});
            } else {
                addArgFmt(vmm, &argv, &argc, "virtio-net-pci,netdev=n0,mac={s}", .{mac});
            }
        },
        .tap => {
            const tap = tapName(vmm.arena, vm.cfg.name);
            addArgS(vmm.arena, &argv, &argc, "-netdev");
            if (vmm.cfg.system.bridge.len > 0) {
                addArgFmt(vmm, &argv, &argc, "tap,id=n0,ifname={s},script={s}/zvmm-ifup.sh,downscript=no,vhost=on", .{ tap, vmm.run_dir });
            } else {
                addArgFmt(vmm, &argv, &argc, "tap,id=n0,ifname={s},script=no,downscript=no,vhost=on", .{tap});
            }
            addArgS(vmm.arena, &argv, &argc, "-device");
            const mac = makeMac(vmm.arena, vm.cfg.name);
            if (vm.cfg.nic == .e1000) {
                addArgFmt(vmm, &argv, &argc, "e1000,netdev=n0,mac={s}", .{mac});
            } else {
                addArgFmt(vmm, &argv, &argc, "virtio-net-pci,netdev=n0,mac={s}", .{mac});
            }
        },
    }

    if (vm.cfg.disk) |disk| {
        if (vm.cfg.disk_if == .ide) {
            addArgFmt(vmm, &argv, &argc, "file={s},format={s},if=ide,index=0,media=disk", .{ disk, diskFormat(disk) });
            // need -drive prefix before it
            const last = argv[argc - 1];
            argc -= 1;
            addArgS(vmm.arena, &argv, &argc, "-drive");
            argv[argc] = last;
            argc += 1;
        } else if (vm.cfg.disk_if == .scsi) {
            addArgS(vmm.arena, &argv, &argc, "-drive");
            addArgFmt(vmm, &argv, &argc, "file={s},format={s},if=none,id=disk0,cache=none,aio=native", .{ disk, diskFormat(disk) });
            addArgS(vmm.arena, &argv, &argc, "-device");
            addArgS(vmm.arena, &argv, &argc, "virtio-scsi-pci,id=scsi0");
            addArgS(vmm.arena, &argv, &argc, "-device");
            addArgS(vmm.arena, &argv, &argc, "scsi-hd,drive=disk0,bus=scsi0.0");
        } else {
            addArgS(vmm.arena, &argv, &argc, "-drive");
            addArgFmt(vmm, &argv, &argc, "file={s},format={s},if=none,id=disk0,cache=none,aio=native", .{ disk, diskFormat(disk) });
            addArgS(vmm.arena, &argv, &argc, "-device");
            addArgS(vmm.arena, &argv, &argc, "virtio-blk-pci,drive=disk0");
        }
    }
    if (vm.cfg.cdrom) |cd| {
        addArgS(vmm.arena, &argv, &argc, "-drive");
        addArgFmt(vmm, &argv, &argc, "file={s},media=cdrom,readonly=on", .{cd});
    }

    if (vm.cfg.serial) {
        addArgS(vmm.arena, &argv, &argc, "-chardev");
        addArgFmt(vmm, &argv, &argc, "file,id=serial0,path={s}/logs/{s}-serial.log,append=on", .{ vmm.run_dir, vm.cfg.name });
        addArgS(vmm.arena, &argv, &argc, "-serial");
        addArgS(vmm.arena, &argv, &argc, "chardev:serial0");
    }

    addArgS(vmm.arena, &argv, &argc, "-qmp");
    addArgFmt(vmm, &argv, &argc, "unix:{s},server=on,wait=off", .{qmp_z});

    if (vm.cfg.control_port) {
        addArgS(vmm.arena, &argv, &argc, "-chardev");
        addArgFmt(vmm, &argv, &argc, "socket,id=zvmmctl,path={s},server=on,wait=off", .{ctl_z});
        addArgS(vmm.arena, &argv, &argc, "-device");
        addArgS(vmm.arena, &argv, &argc, "virtio-serial-pci");
        addArgS(vmm.arena, &argv, &argc, "-device");
        addArgS(vmm.arena, &argv, &argc, "virtserialport,chardev=zvmmctl,name=zvmmctl");
    }

    for (0..share_total) |si| {
        if (share_socks[si] == null) continue;
        const spec = share_specs[si].?;
        addArgS(vmm.arena, &argv, &argc, "-chardev");
        addArgFmt(vmm, &argv, &argc, "socket,id=fs{d},path={s}", .{ si, share_socks[si].? });
        addArgS(vmm.arena, &argv, &argc, "-device");
        addArgFmt(vmm, &argv, &argc, "vhost-user-fs-pci,chardev=fs{d},tag={s}", .{ si, spec.tag });
    }

    // Dedicated high-speed xHCI controller placed after all existing PCI
    // devices so their PCI addresses (and Windows NIC identity) stay
    // unchanged.  usb-tablet uses its high-speed descriptor here (1ms HID
    // polling interval instead of 10ms on legacy full-speed UHCI); the same
    // controller also hosts runtime USB passthrough devices.
    addArgS(vmm.arena, &argv, &argc, "-device");
    addArgS(vmm.arena, &argv, &argc, "qemu-xhci,id=xhci0");
    addArgS(vmm.arena, &argv, &argc, "-device");
    addArgS(vmm.arena, &argv, &argc, "usb-tablet,bus=xhci0.0");

    // Optional host USB devices mapped by bus CSV (e.g. "7,8").
    // The xHCI controller is present even when no device is attached yet,
    // allowing usbHotplugTick() to add/remove usb-host devices via QMP.
    if (vm.cfg.usb_buses) |buses_raw| {
        const buses = std.mem.trim(u8, buses_raw, " \t");
        if (buses.len > 0 and buses.len < 63) {
            var bz: [64]u8 = @splat(0);
            @memcpy(bz[0..buses.len], buses);
            var ubuf: [2048]u8 = @splat(0);
            const n = c.zvmm_usb_host_scan(@ptrCast(&bz), @ptrCast(&ubuf), ubuf.len);
            if (n >= 0) {
                if (n > 0) {
                    const ulen = std.mem.indexOfScalar(u8, ubuf[0..], 0) orelse ubuf.len;
                    var lit = std.mem.splitScalar(u8, ubuf[0..ulen], '\n');
                    while (lit.next()) |line| {
                        if (line.len == 0) continue;
                        var bus_s: []const u8 = "";
                        var port_s: []const u8 = "";
                        var addr: u32 = 0;
                        if (!usbParseLine(line, &bus_s, &addr, &port_s)) continue;
                        var kb: [64]u8 = undefined;
                        const key = usbMakeKey(&kb, bus_s, port_s) orelse continue;
                        const id = usbRecord(vm, key, addr) orelse continue;
                        addArgS(vmm.arena, &argv, &argc, "-device");
                        addArgFmt(vmm, &argv, &argc, "usb-host,id={s},bus=xhci0.0,hostbus={s},hostaddr={d}", .{ id, bus_s, addr });
                        std.debug.print("[vmm] {s}: usb-host {s} bus={s} addr={d}\n", .{ vm.cfg.name, key, bus_s, addr });
                    }
                }
            } else {
                std.debug.print("[vmm] {s}: invalid usb_buses '{s}'\n", .{ vm.cfg.name, buses });
            }
        }
    }

    for (0..vm.cfg.extra_arg_count) |ai| {
        if (vm.cfg.extra_args[ai]) |a| addArgFmt(vmm, &argv, &argc, "{s}", .{a});
    }

    const qpid = c.zvmm_spawn(@ptrCast(&argv), qemu_log.ptr);
    if (qpid <= 0) {
        std.debug.print("[vmm] {s}: failed to spawn qemu\n", .{vm.cfg.name});
        cleanupRemnants(vmm, idx);
        setState(vmm, idx, .crashed);
        return error.SpawnFailed;
    }
    vm.qemu_pid = qpid;

    const fd = c.zvmm_connect_unix(qmp_z.ptr, 4000);
    if (fd < 0) {
        std.debug.print("[vmm] {s}: failed to connect QMP at {s}\n", .{ vm.cfg.name, qmp_z });
        killAndReap(qpid);
        vm.qemu_pid = 0;
        cleanupRemnants(vmm, idx);
        setState(vmm, idx, .crashed);
        return error.QmpFailed;
    }
    vm.qmp_fd = fd;
    vm.qmp_len = 0;
    _ = c.zvmm_set_nonblock(fd);

    var linebuf: [2048]u8 = undefined;
    _ = qmpReadLine(vm, &linebuf, 2000); // greeting
    if (qmpCall(vm, "{\"execute\":\"qmp_capabilities\"}", &linebuf, 2000) == null) {
        std.debug.print("[vmm] {s}: QMP capabilities handshake failed\n", .{vm.cfg.name});
        _ = c.close(vm.qmp_fd);
        vm.qmp_fd = -1;
        killAndReap(qpid);
        vm.qemu_pid = 0;
        cleanupRemnants(vmm, idx);
        setState(vmm, idx, .crashed);
        return error.QmpFailed;
    }
    qmpActivateTablet(vm);

    if (vm.cfg.control_port) {
        const cfd = c.zvmm_connect_unix(ctl_z.ptr, 2000);
        if (cfd >= 0) {
            _ = c.zvmm_set_nonblock(cfd);
            if (addClientFd(vmm, cfd, true, @intCast(idx))) {
                vm.ctl_fd = cfd;
                std.debug.print("[vmm] {s}: admin control port connected\n", .{vm.cfg.name});
            } else {
                _ = c.close(cfd);
            }
        } else {
            std.debug.print("[vmm] {s}: warning: could not connect admin control chardev\n", .{vm.cfg.name});
        }
    }

    vm.last_used_ms = nowMs();
    setState(vmm, idx, .running);
    std.debug.print("[vmm] {s} running (qemu pid {d})\n", .{ vm.cfg.name, qpid });
}

fn stopVm(vmm: *Vmm, idx: usize) void {
    if (idx >= vmm.vm_count) return;
    const vm = &vmm.vms[idx];
    if (vm.state == .stopped or vm.state == .crashed) {
        cleanupRemnants(vmm, idx);
        setState(vmm, idx, .stopped);
        return;
    }
    std.debug.print("[vmm] stop {s}\n", .{vm.cfg.name});
    setState(vmm, idx, .stopping);

    if (vm.ctl_fd >= 0) {
        removeClientByFd(vmm, vm.ctl_fd);
        vm.ctl_fd = -1;
    }
    if (vm.qmp_fd >= 0) {
        _ = qmpSend(vm, "{\"execute\":\"quit\"}");
        _ = c.close(vm.qmp_fd);
        vm.qmp_fd = -1;
    }
    vm.qmp_len = 0;

    if (vm.qemu_pid > 0) {
        const pid = vm.qemu_pid;
        var dead = false;
        var waited: u32 = 0;
        while (waited < 400) : (waited += 20) {
            var st: c_int = 0;
            const r = c.waitpid(pid, &st, c.WNOHANG);
            if (r == pid or r < 0) {
                dead = true;
                break;
            }
            sleepMs(20);
        }
        if (!dead) {
            _ = c.zvmm_kill(pid, c.SIGTERM);
            waited = 0;
            while (waited < 300) : (waited += 20) {
                var st: c_int = 0;
                const r = c.waitpid(pid, &st, c.WNOHANG);
                if (r == pid or r < 0) {
                    dead = true;
                    break;
                }
                sleepMs(20);
            }
        }
        if (!dead) {
            _ = c.zvmm_kill(pid, c.SIGKILL);
            var st: c_int = 0;
            _ = c.waitpid(pid, &st, 0);
        }
        vm.qemu_pid = 0;
    }
    if (vm.cfg.network == .tap) {
        const tap_clean = tapName(vmm.arena, vm.cfg.name);
        _ = c.zvmm_tap_cleanup(tap_clean.ptr);
    }
    cleanupRemnants(vmm, idx);
    setState(vmm, idx, .stopped);
}

fn memUsed(vmm: *Vmm) u64 {
    var total: u64 = 0;
    for (vmm.vms[0..vmm.vm_count]) |*vm| {
        if (vm.state == .running or vm.state == .starting) total += vm.cfg.memory_bytes;
    }
    return total;
}

fn pickVictim(vmm: *Vmm, requesting_idx: usize) ?usize {
    var best: ?usize = null;
    var best_time: i64 = std.math.maxInt(i64);
    for (vmm.vms[0..vmm.vm_count], 0..) |*vm, i| {
        if (i == requesting_idx) continue;
        if (vm.state != .running) continue;
        if (!vm.cfg.evictable) continue;
        if (vm.cfg.role == .admin) continue;
        if (vmm.current_focus_len > 0 and std.mem.eql(u8, vmm.current_focus_buf[0..vmm.current_focus_len], vm.cfg.name)) continue;
        if (vm.last_used_ms < best_time) {
            best_time = vm.last_used_ms;
            best = i;
        }
    }
    return best;
}

fn findVm(vmm: *Vmm, name: []const u8) ?usize {
    for (0..vmm.vm_count) |i| {
        if (std.mem.eql(u8, vmm.vms[i].cfg.name, name)) return i;
    }
    return null;
}

fn reapChildren(vmm: *Vmm) void {
    while (true) {
        var status: c_int = 0;
        const pid = c.zvmm_waitpid_nohang(-1, &status);
        if (pid <= 0) break;
        for (0..vmm.vm_count) |i| {
            const vm = &vmm.vms[i];
            if (vm.qemu_pid == pid) {
                vm.qemu_pid = 0;
                if (vm.qmp_fd >= 0) {
                    _ = c.close(vm.qmp_fd);
                    vm.qmp_fd = -1;
                }
                if (vm.state == .running or vm.state == .starting) {
                    const normal_exit = (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
                    cleanupRemnants(vmm, i);
                    if (normal_exit) {
                        // guest powered itself off (ACPI) -> clean stop, not a crash
                        std.debug.print("[vmm] {s}: guest powered off\n", .{vm.cfg.name});
                        setState(vmm, i, .stopped);
                    } else {
                        std.debug.print("[vmm] {s}: qemu exited unexpectedly (status=0x{x})\n", .{ vm.cfg.name, @as(u32, @bitCast(status)) });
                        setState(vmm, i, .crashed);
                    }
                }
            } else if (vm.dbus_pid == pid) {
                vm.dbus_pid = 0;
            } else {
                for (0..vm.fs_pids.len) |s| {
                    if (vm.fs_pids[s] == pid) vm.fs_pids[s] = 0;
                }
            }
        }
    }
}

// ---------- config loading / reload ----------

fn statConfig(vmm: *Vmm) bool {
    var st: c.struct_stat = undefined;
    if (c.stat(vmm.config_path.ptr, &st) != 0) return false;
    const mtime: i64 = @intCast(st.st_mtim.tv_sec);
    const nsec: i64 = @intCast(st.st_mtim.tv_nsec);
    const size: i64 = @intCast(st.st_size);
    const changed = mtime != vmm.last_cfg_mtime or nsec != vmm.last_cfg_nsec or size != vmm.last_cfg_size;
    vmm.last_cfg_mtime = mtime;
    vmm.last_cfg_nsec = nsec;
    vmm.last_cfg_size = size;
    return changed;
}

fn vmRestartFieldsEqual(a: config.VmConfig, b: config.VmConfig) bool {
    if (a.memory_bytes != b.memory_bytes or a.vcpus != b.vcpus or a.video != b.video) return false;
    if (a.disk_if != b.disk_if or a.control_port != b.control_port or a.role != b.role or a.serial != b.serial) return false;
    if (a.network != b.network or a.nic != b.nic or a.hostfwd_count != b.hostfwd_count) return false;
    if (!strOptEq(a.usb_buses, b.usb_buses) or !strOptEq(a.audio, b.audio)) return false;
    for (0..a.hostfwd_count) |i| {
        if (!strOptEq(a.hostfwd[i], b.hostfwd[i])) return false;
    }
    if (!strOptEq(a.disk, b.disk) or !strOptEq(a.cdrom, b.cdrom)) return false;
    if (a.share_count != b.share_count or a.extra_arg_count != b.extra_arg_count) return false;
    for (0..a.share_count) |i| {
        if (!strOptEq(a.shares[i], b.shares[i])) return false;
    }
    for (0..a.extra_arg_count) |i| {
        if (!strOptEq(a.extra_args[i], b.extra_args[i])) return false;
    }
    return true;
}

fn strOptEq(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn readAndParseConfig(vmm: *Vmm, ally: std.mem.Allocator) config.ParseError!config.Config {
    const text = readFileAlloc(ally, vmm.config_path.ptr) orelse return error.InvalidSyntax;
    return config.parse(ally, text);
}

fn applyReload(vmm: *Vmm) !void {
    // parse with a fresh allocator/arena; strings live on (never freed)
    var reload_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const ral = reload_arena.allocator();
    const new_cfg = readAndParseConfig(vmm, ral) catch |e| {
        std.debug.print("[vmm] reload failed: config parse error ({s}); keeping previous config\n", .{@errorName(e)});
        return e;
    };

    std.debug.print("[vmm] reload: {d} VMs, budget={d}MB\n", .{ new_cfg.vms.len, new_cfg.system.memory_budget >> 20 });
    if (new_cfg.system.share_dir.len > 0 and !validShareTag(new_cfg.system.share_tag)) {
        std.debug.print("[vmm] reload rejected: invalid share_tag\n", .{});
        return error.InvalidConfig;
    }
    if (new_cfg.system.bridge.len > 0 and !validIfaceName(new_cfg.system.bridge)) {
        std.debug.print("[vmm] reload rejected: invalid bridge name\n", .{});
        return error.InvalidConfig;
    }
    if (new_cfg.system.memory_budget == 0) {
        std.debug.print("[vmm] reload rejected: zero memory budget\n", .{});
        return error.InvalidConfig;
    }

    // 1) remove VMs that disappeared
    var i: usize = 0;
    while (i < vmm.vm_count) {
        const name = vmm.vms[i].cfg.name;
        var found = false;
        for (new_cfg.vms) |nc| {
            if (std.mem.eql(u8, nc.name, name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            stopVm(vmm, i);
            var j = i;
            while (j + 1 < vmm.vm_count) : (j += 1) {
                vmm.vms[j] = vmm.vms[j + 1];
            }
            vmm.vm_count -= 1;
            std.debug.print("[vmm] reload: removed {s}\n", .{name});
        } else {
            i += 1;
        }
    }

    // 2) update existing or add new VMs
    const old_share_dir = vmm.cfg.system.share_dir;
    const old_share_tag = vmm.cfg.system.share_tag;
    vmm.cfg.system = new_cfg.system;
    const share_changed = !std.mem.eql(u8, old_share_dir, vmm.cfg.system.share_dir) or !std.mem.eql(u8, old_share_tag, vmm.cfg.system.share_tag);
    if (!writeIfupScript(vmm)) {
        std.debug.print("[vmm] reload: warning: failed to refresh ifup script\n", .{});
    }
    if (!prepareSharedDir(vmm)) {
        std.debug.print("[vmm] reload: invalid shared dir config\n", .{});
        return error.InvalidConfig;
    }
    for (new_cfg.vms) |nc| {
        if (findVm(vmm, nc.name)) |idx| {
            const vm = &vmm.vms[idx];
            const was_running = vm.state == .running or vm.state == .starting;
            const was_autostart = vm.cfg.autostart;
            const restart_needed = !vmRestartFieldsEqual(vm.cfg, nc) or (share_changed and was_running);
            vm.cfg = nc;
            if (restart_needed) {
                std.debug.print("[vmm] reload: {s} restart (launch config changed)\n", .{nc.name});
                stopVm(vmm, idx);
                if (was_running) {
                    startVm(vmm, idx) catch |e| {
                        std.debug.print("[vmm] reload: failed to restart {s}: {s}\n", .{ nc.name, @errorName(e) });
                    };
                }
            } else if (nc.autostart and !was_autostart and !was_running) {
                startVm(vmm, idx) catch |e| {
                    std.debug.print("[vmm] reload: failed to start {s}: {s}\n", .{ nc.name, @errorName(e) });
                };
            }
        } else {
            if (vmm.vm_count >= vmm.vms.len) {
                std.debug.print("[vmm] reload: too many VMs, ignoring {s}\n", .{nc.name});
                continue;
            }
            const idx = vmm.vm_count;
            vmm.vms[idx] = .{
                .cfg = nc,
                .name = vmm.arena.dupeSentinel(u8, nc.name, 0) catch @panic("oom"),
            };
            vmm.vm_count += 1;
            std.debug.print("[vmm] reload: added {s}\n", .{nc.name});
            if (nc.autostart) {
                startVm(vmm, idx) catch |e| {
                    std.debug.print("[vmm] reload: failed to start {s}: {s}\n", .{ nc.name, @errorName(e) });
                };
            }
        }
    }
    vmm.cfg.vms = new_cfg.vms;
    std.debug.print("[vmm] reload applied\n", .{});
    broadcast(vmm, "event reload\n", .{});
}

// ---------- control protocol ----------

fn sendLine(cv: *Client, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeClient(cv, msg);
}

fn handleCommand(vmm: *Vmm, cv: *Client, line: []const u8) void {
    var toks = std.mem.tokenizeAny(u8, line, " \t\r");
    const cmd = toks.next() orelse return;
    const arg = toks.next();

    if (std.mem.eql(u8, cmd, "ping")) {
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "subscribe")) {
        cv.subscribed = true;
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "list")) {
        for (vmm.vms[0..vmm.vm_count]) |*vm| {
            const mem_mb = vm.cfg.memory_bytes >> 20;
            sendLine(cv, "vm {s} {s} {d} {d} {d} {s} {d} {s}/bus/{s}.sock {d} {d}\n", .{
                vm.cfg.name,
                stateName(vm.state),
                mem_mb,
                @as(u8, if (vm.cfg.autostart) 1 else 0),
                @as(u8, if (vm.cfg.grid) 1 else 0),
                if (vm.cfg.role == .admin) "admin" else "vm",
                @as(u8, if (vm.cfg.evictable) 1 else 0),
                vmm.run_dir,
                vm.cfg.name,
                @as(u8, if (vm.cfg.flip_x) 1 else 0),
                @as(u8, if (vm.cfg.flip_y) 1 else 0),
            });
        }
        sendLine(cv, "end\n", .{});
    } else if (std.mem.eql(u8, cmd, "start")) {
        const name = arg orelse {
            sendLine(cv, "err missing-vm-name\n", .{});
            return;
        };
        const idx = findVm(vmm, name) orelse {
            sendLine(cv, "err unknown-vm\n", .{});
            return;
        };
        if (vmm.vms[idx].state == .running or vmm.vms[idx].state == .starting) {
            sendLine(cv, "ok\n", .{});
            return;
        }
        startVm(vmm, idx) catch |e| {
            sendLine(cv, "err {s}\n", .{@errorName(e)});
            return;
        };
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "stop")) {
        const name = arg orelse {
            sendLine(cv, "err missing-vm-name\n", .{});
            return;
        };
        const idx = findVm(vmm, name) orelse {
            sendLine(cv, "err unknown-vm\n", .{});
            return;
        };
        stopVm(vmm, idx);
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "reset")) {
        const name = arg orelse {
            sendLine(cv, "err missing-vm-name\n", .{});
            return;
        };
        const idx = findVm(vmm, name) orelse {
            sendLine(cv, "err unknown-vm\n", .{});
            return;
        };
        const vm = &vmm.vms[idx];
        if (vm.state != .running or vm.qmp_fd < 0) {
            sendLine(cv, "err not-running\n", .{});
            return;
        }
        var resp: [1024]u8 = undefined;
        if (qmpCall(vm, "{\"execute\":\"system_reset\"}", &resp, 2000)) |r| {
            if (std.mem.indexOf(u8, r, "\"error\"") != null) {
                sendLine(cv, "err qmp-error\n", .{});
            } else {
                sendLine(cv, "ok\n", .{});
            }
        } else {
            sendLine(cv, "err qmp-timeout\n", .{});
        }
    } else if (std.mem.eql(u8, cmd, "focus")) {
        const name = arg orelse {
            sendLine(cv, "err missing-vm-name\n", .{});
            return;
        };
        vmm.current_focus_len = @min(name.len, vmm.current_focus_buf.len);
        @memcpy(vmm.current_focus_buf[0..vmm.current_focus_len], name[0..vmm.current_focus_len]);
        if (findVm(vmm, name)) |idx| {
            vmm.vms[idx].last_used_ms = nowMs();
        }
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "reload")) {
        applyReload(vmm) catch {
            sendLine(cv, "err reload-failed\n", .{});
            return;
        };
        sendLine(cv, "ok\n", .{});
    } else if (std.mem.eql(u8, cmd, "shutdown")) {
        sendLine(cv, "ok\n", .{});
        vmm.quit_requested = true;
    } else {
        sendLine(cv, "err unknown-command\n", .{});
    }
}

fn processClientData(vmm: *Vmm, cv: *Client) void {
    while (cv.fd >= 0) {
        if (cv.len >= cv.buf.len) {
            cv.len = 0;
        }
        const n = c.zvmm_read(cv.fd, @ptrCast(&cv.buf[cv.len]), @intCast(cv.buf.len - cv.len));
        if (n == -2) return; // EAGAIN: no more data right now
        if (n <= 0) {
            removeClientByFd(vmm, cv.fd);
            return;
        }
        cv.len += @intCast(n);
        while (std.mem.indexOfScalar(u8, cv.buf[0..cv.len], '\n')) |nl| {
            var line = cv.buf[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            var tmp: [1024]u8 = undefined;
            const l = @min(line.len, tmp.len);
            @memcpy(tmp[0..l], line[0..l]);
            const rest = cv.len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, cv.buf[0..rest], cv.buf[nl + 1 .. cv.len]);
            cv.len = rest;
            handleCommand(vmm, cv, tmp[0..l]);
            if (cv.fd < 0) return; // should not happen for commands, safety
        }
    }
}

fn loadConfigInitial(vmm: *Vmm) config.ParseError!void {
    const cfg = try readAndParseConfig(vmm, vmm.arena);
    vmm.cfg = cfg;
    var st: c.struct_stat = undefined;
    if (c.stat(vmm.config_path.ptr, &st) == 0) {
        vmm.last_cfg_mtime = @intCast(st.st_mtim.tv_sec);
        vmm.last_cfg_nsec = @intCast(st.st_mtim.tv_nsec);
        vmm.last_cfg_size = @intCast(st.st_size);
    }
    vmm.vm_count = 0;
    for (cfg.vms) |vc| {
        if (vmm.vm_count >= vmm.vms.len) break;
        vmm.vms[vmm.vm_count] = .{
            .cfg = vc,
            .name = vmm.arena.dupeSentinel(u8, vc.name, 0) catch @panic("oom"),
        };
        vmm.vm_count += 1;
    }
}

fn usage() void {
    std.debug.print("usage: zvmm-vmm --config <path> [--run-dir <dir>]\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var config_path: ?[]const u8 = null;
    var run_dir_override: ?[]const u8 = null;
    var screen_w: u32 = 0;
    var screen_h: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            config_path = args[i];
        } else if (std.mem.eql(u8, a, "--run-dir") and i + 1 < args.len) {
            i += 1;
            run_dir_override = args[i];
        } else if (std.mem.eql(u8, a, "--screen-res") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], 'x');
            const ws = it.next() orelse "0";
            const hs = it.next() orelse "0";
            screen_w = std.fmt.parseInt(u32, ws, 10) catch 0;
            screen_h = std.fmt.parseInt(u32, hs, 10) catch 0;
        } else {
            std.debug.print("[vmm] ignoring unknown arg {s}\n", .{a});
        }
    }
    const cfg_path = config_path orelse {
        usage();
        return error.MissingConfig;
    };

    _ = c.signal(c.SIGINT, onSignal);
    _ = c.signal(c.SIGTERM, onSignal);
    _ = c.signal(c.SIGPIPE, c.SIG_IGN);

    const vmm = try arena.create(Vmm);
    vmm.* = .{
        .arena = arena,
        .config_path = try arena.dupeSentinel(u8, cfg_path, 0),
        .cfg = .{},
        .vms = try arena.alloc(VmRt, config.MAX_VMS),
        .run_dir = "",
        .screen_w = screen_w,
        .screen_h = screen_h,
        .clients = try arena.alloc(Client, MAX_CLIENTS),
    };
    for (vmm.clients) |*cl| cl.* = .{ .fd = -1 };
    for (vmm.vms) |*vm| vm.* = .{ .cfg = .{}, .name = "" };

    loadConfigInitial(vmm) catch |e| {
        std.debug.print("[vmm] failed to load config {s}: {s}\n", .{ cfg_path, @errorName(e) });
        return e;
    };
    if (run_dir_override) |rd| {
        vmm.run_dir = try arena.dupe(u8, rd);
    } else {
        vmm.run_dir = try arena.dupe(u8, vmm.cfg.system.run_dir);
    }

    // create run dir tree
    const dirs = [_][:0]u8{
        pathZ(vmm, "{s}", .{vmm.run_dir}),
        pathZ(vmm, "{s}/bus", .{vmm.run_dir}),
        pathZ(vmm, "{s}/qmp", .{vmm.run_dir}),
        pathZ(vmm, "{s}/logs", .{vmm.run_dir}),
        pathZ(vmm, "{s}/virtiofsd", .{vmm.run_dir}),
        pathZ(vmm, "{s}/admin", .{vmm.run_dir}),
    };
    for (dirs) |d| {
        if (c.zvmm_mkdir_p(d.ptr) != 0) {
            std.debug.print("[vmm] failed to create directory {s}\n", .{d});
            return error.MkdirFailed;
        }
    }

    if (!writeIfupScript(vmm)) {
        std.debug.print("[vmm] failed to write ifup script\n", .{});
        return error.WriteFailed;
    }
    if (!prepareSharedDir(vmm)) {
        return error.InvalidConfig;
    }

    const sock_z = pathZ(vmm, "{s}/zvmm-vmm.sock", .{vmm.run_dir});
    vmm.listen_fd = c.zvmm_listen_unix(sock_z.ptr, 16);
    if (vmm.listen_fd < 0) {
        std.debug.print("[vmm] failed to listen on {s}\n", .{sock_z});
        return error.ListenFailed;
    }

    std.debug.print("[vmm] loaded {s}: {d} VMs, budget={d}MB, run_dir={s}\n", .{
        cfg_path, vmm.vm_count, vmm.cfg.system.memory_budget >> 20, vmm.run_dir,
    });

    // autostart
    for (0..vmm.vm_count) |idx| {
        if (vmm.vms[idx].cfg.autostart) {
            startVm(vmm, idx) catch |e| {
                std.debug.print("[vmm] autostart {s} failed: {s}\n", .{ vmm.vms[idx].cfg.name, @errorName(e) });
            };
        }
    }

    vmm.last_reload_check_ms = nowMs();

    while (!vmm.quit_requested and !g_stop_requested) {
        var pfds: [MAX_CLIENTS + 40]c.struct_pollfd = undefined;
        var nfds: usize = 0;
        pfds[nfds] = .{ .fd = vmm.listen_fd, .events = c.POLLIN, .revents = 0 };
        nfds += 1;
        var client_pfd_idx: [MAX_CLIENTS]usize = @splat(std.math.maxInt(usize));
        for (vmm.clients, 0..) |cl, ci| {
            if (cl.fd >= 0 and nfds < pfds.len) {
                client_pfd_idx[ci] = nfds;
                pfds[nfds] = .{ .fd = cl.fd, .events = c.POLLIN, .revents = 0 };
                nfds += 1;
            }
        }
        var qmp_pfd_idx: [config.MAX_VMS]usize = @splat(std.math.maxInt(usize));
        for (0..vmm.vm_count) |vi| {
            const vm = &vmm.vms[vi];
            if (vm.qmp_fd >= 0 and nfds < pfds.len) {
                qmp_pfd_idx[vi] = nfds;
                pfds[nfds] = .{ .fd = vm.qmp_fd, .events = c.POLLIN, .revents = 0 };
                nfds += 1;
            }
        }

        const pr = c.poll(&pfds, @intCast(nfds), 50);
        if (pr > 0) {
            if ((pfds[0].revents & c.POLLIN) != 0) {
                while (true) {
                    const cfd = c.accept(vmm.listen_fd, null, null);
                    if (cfd < 0) break;
                    _ = c.zvmm_set_nonblock(cfd);
                    if (!addClientFd(vmm, cfd, false, -1)) {
                        _ = c.close(cfd);
                    }
                }
            }
            for (vmm.clients, 0..) |*cl, ci| {
                if (cl.fd >= 0 and client_pfd_idx[ci] != std.math.maxInt(usize) and (pfds[client_pfd_idx[ci]].revents & (c.POLLIN | c.POLLHUP | c.POLLERR)) != 0) {
                    processClientData(vmm, cl);
                }
            }
            for (0..vmm.vm_count) |vi| {
                const vm = &vmm.vms[vi];
                if (vm.qmp_fd >= 0 and qmp_pfd_idx[vi] != std.math.maxInt(usize) and (pfds[qmp_pfd_idx[vi]].revents & (c.POLLIN | c.POLLHUP | c.POLLERR)) != 0) {
                    qmpDrain(vm);
                }
            }
        }

        reapChildren(vmm);
        usbHotplugTick(vmm);
        const now = nowMs();
        if (now - vmm.last_reload_check_ms >= 250) {
            vmm.last_reload_check_ms = now;
            if (statConfig(vmm)) {
                applyReload(vmm) catch {};
            }
        }
    }

    std.debug.print("[vmm] shutting down\n", .{});
    gracefulShutdownAll(vmm, shutdownGraceMs());
    _ = c.close(vmm.listen_fd);
    _ = c.unlink(sock_z.ptr);
}

/// How long guests may take to power off after an ACPI power-button press
/// before they are stopped forcibly (ZVMM_SHUTDOWN_GRACE_MS, default 15 s).
fn shutdownGraceMs() i64 {
    if (c.getenv("ZVMM_SHUTDOWN_GRACE_MS")) |e| {
        const v = std.fmt.parseInt(i64, std.mem.span(e), 10) catch 0;
        if (v > 0) return v;
    }
    return 15000;
}

/// Shut every running VM down the clean way: press the guest's ACPI power
/// button (QMP system_powerdown) so the guest flushes its filesystems, wait
/// for QEMU to exit, and only then fall back to the forced stop path.
fn gracefulShutdownAll(vmm: *Vmm, timeout_ms: i64) void {
    var pending: usize = 0;
    for (0..vmm.vm_count) |i| {
        const vm = &vmm.vms[i];
        if (vm.state != .running and vm.state != .starting) continue;
        if (vm.qmp_fd >= 0) {
            setState(vmm, i, .stopping);
            if (qmpSend(vm, "{\"execute\":\"system_powerdown\"}")) {
                std.debug.print("[vmm] {s}: ACPI power-down requested\n", .{vm.cfg.name});
                pending += 1;
            }
        }
    }
    if (pending > 0) {
        const deadline = nowMs() + timeout_ms;
        while (nowMs() < deadline) {
            for (0..vmm.vm_count) |i| {
                if (vmm.vms[i].qmp_fd >= 0) qmpDrain(&vmm.vms[i]);
            }
            reapChildren(vmm);
            var alive = false;
            for (0..vmm.vm_count) |i| {
                if (vmm.vms[i].qemu_pid > 0) alive = true;
            }
            if (!alive) break;
            sleepMs(100);
        }
    }
    for (0..vmm.vm_count) |i| {
        const vm = &vmm.vms[i];
        if (vm.qemu_pid > 0 and (vm.state == .running or vm.state == .starting or vm.state == .stopping)) {
            if (pending > 0 and vm.state == .stopping) {
                std.debug.print("[vmm] {s}: guest did not power off within {d}ms, forcing stop\n", .{ vm.cfg.name, timeout_ms });
            }
            stopVm(vmm, i);
        } else if (vm.qemu_pid == 0 and vm.state == .stopping) {
            cleanupRemnants(vmm, i);
            setState(vmm, i, .stopped);
        } else if (vm.state == .running or vm.state == .starting) {
            stopVm(vmm, i);
        }
    }
}
