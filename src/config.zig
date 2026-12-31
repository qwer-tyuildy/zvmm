// Minimal TOML-subset parser for zvmm configuration files.
// Supported: [system], [[vm]] tables, key = "string" | integer | bool |
// array of strings, memory sizes like "512M"; comments start with '#'.
const std = @import("std");

pub const VideoMode = enum { vga, virtio_2d, virtio_gl, virtio_gl_pci };
pub const NetworkMode = enum { none, user, tap };
pub const NicMode = enum { virtio, e1000 };
pub const Role = enum { vm, admin };
pub const DiskIf = enum { ide, virtio, scsi };

pub const MAX_VMS: usize = 32;
pub const MAX_SHARES: usize = 4;
pub const MAX_EXTRA_ARGS: usize = 32;
pub const MAX_HOSTFWD: usize = 8;

pub const VmConfig = struct {
    name: []const u8 = "",
    memory_bytes: u64 = 256 * 1024 * 1024,
    vcpus: u32 = 1,
    video: VideoMode = .vga,
    disk: ?[]const u8 = null,
    disk_if: DiskIf = .ide,
    cdrom: ?[]const u8 = null,
    autostart: bool = false,
    grid: bool = true,
    evictable: bool = false,
    role: Role = .vm,
    control_port: bool = false,
    serial: bool = false,
    network: NetworkMode = .none,
    nic: NicMode = .virtio,
    flip_x: bool = false,
    flip_y: bool = false,
    usb_buses: ?[]const u8 = null,
    audio: ?[]const u8 = null,
    hyperv: bool = false,
    overlay_cursor: bool = false,
    hostfwd: [MAX_HOSTFWD]?[]const u8 = @splat(null),
    hostfwd_count: usize = 0,
    shares: [MAX_SHARES]?[]const u8 = @splat(null),
    share_count: usize = 0,
    extra_args: [MAX_EXTRA_ARGS]?[]const u8 = @splat(null),
    extra_arg_count: usize = 0,
};

pub const SystemConfig = struct {
    run_dir: []const u8 = "/tmp/zvmm",
    memory_budget: u64 = 48 * 1024 * 1024 * 1024,
    qemu: []const u8 = "qemu-system-x86_64",
    dbus_daemon: []const u8 = "dbus-daemon",
    virtiofsd: []const u8 = "/usr/libexec/virtiofsd",
    bridge: []const u8 = "",
    share_dir: []const u8 = "",
    share_tag: []const u8 = "share",
    accel: []const u8 = "kvm",
};

pub const Config = struct {
    system: SystemConfig = .{},
    vms: []VmConfig = &.{},
};

pub const ParseError = error{
    InvalidSyntax,
    InvalidValue,
    MissingName,
    DuplicateName,
    TooManyVms,
    OutOfMemory,
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    var esc = false;
    for (line, 0..) |ch, i| {
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (ch == '\\') {
                esc = true;
            } else if (ch == '"') {
                in_str = false;
            }
        } else if (ch == '"') {
            in_str = true;
        } else if (ch == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn parseQuoted(ally: std.mem.Allocator, s: []const u8) ParseError![]const u8 {
    const t = trim(s);
    if (t.len < 2 or t[0] != '"' or t[t.len - 1] != '"') return error.InvalidSyntax;
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    var i: usize = 1;
    while (i + 1 < t.len) : (i += 1) {
        var ch = t[i];
        if (ch == '\\' and i + 2 <= t.len - 1) {
            i += 1;
            ch = switch (t[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '"' => '"',
                '\\' => '\\',
                else => t[i],
            };
        }
        if (n >= buf.len) return error.InvalidValue;
        buf[n] = ch;
        n += 1;
    }
    return ally.dupe(u8, buf[0..n]) catch return error.OutOfMemory;
}

fn parseBool(s: []const u8) ParseError!bool {
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return error.InvalidValue;
}

fn parseMemory(s_in: []const u8) ParseError!u64 {
    var s = trim(s_in);
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    if (s.len == 0) return error.InvalidValue;
    var mult: u64 = 1;
    const last = s[s.len - 1];
    if (last == 'K' or last == 'k') {
        mult = 1024;
        s = s[0 .. s.len - 1];
    } else if (last == 'M' or last == 'm') {
        mult = 1024 * 1024;
        s = s[0 .. s.len - 1];
    } else if (last == 'G' or last == 'g') {
        mult = 1024 * 1024 * 1024;
        s = s[0 .. s.len - 1];
    }
    const base = std.fmt.parseInt(u64, s, 10) catch return error.InvalidValue;
    return base * mult;
}

fn parseU32(s_in: []const u8) ParseError!u32 {
    var s = trim(s_in);
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
    return std.fmt.parseInt(u32, s, 10) catch error.InvalidValue;
}

fn parseStringList(ally: std.mem.Allocator, s_in: []const u8, out: []?[]const u8, count: *usize) ParseError!void {
    const s = trim(s_in);
    if (s.len < 2 or s[0] != '[' or s[s.len - 1] != ']') return error.InvalidSyntax;
    count.* = 0;
    var i: usize = 1;
    const end = s.len - 1;
    while (i < end) {
        while (i < end and (s[i] == ' ' or s[i] == '\t' or s[i] == ',')) i += 1;
        if (i >= end) break;
        if (s[i] != '"') return error.InvalidSyntax;
        const start = i;
        i += 1;
        var esc = false;
        while (i < end) : (i += 1) {
            if (esc) {
                esc = false;
            } else if (s[i] == '\\') {
                esc = true;
            } else if (s[i] == '"') {
                i += 1;
                break;
            }
        }
        if (i > end or s[i - 1] != '"') return error.InvalidSyntax;
        if (count.* >= out.len) return error.InvalidValue;
        out[count.*] = try parseQuoted(ally, s[start..i]);
        count.* += 1;
    }
}

fn parseVideo(s_in: []const u8) ParseError!VideoMode {
    const s = trim(s_in);
    if (s.len >= 2 and s[0] == '"') {
        const v = parseQuotedForCompare(s);
        if (std.mem.eql(u8, v, "vga")) return .vga;
        if (std.mem.eql(u8, v, "virtio-2d")) return .virtio_2d;
        if (std.mem.eql(u8, v, "virtio-gl")) return .virtio_gl;
        if (std.mem.eql(u8, v, "virtio-gl-pci")) return .virtio_gl_pci;
        return error.InvalidValue;
    }
    if (std.mem.eql(u8, s, "vga")) return .vga;
    if (std.mem.eql(u8, s, "virtio-2d")) return .virtio_2d;
    if (std.mem.eql(u8, s, "virtio-gl")) return .virtio_gl;
    if (std.mem.eql(u8, s, "virtio-gl-pci")) return .virtio_gl_pci;
    return error.InvalidValue;
}

// Compare helper that strips surrounding quotes (no escapes needed for enum values).
fn parseQuotedForCompare(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 48) return false;
    for (s) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_')) return false;
    }
    return true;
}

pub fn parse(ally: std.mem.Allocator, text: []const u8) ParseError!Config {
    var cfg = Config{};
    var vm_buf: [MAX_VMS]VmConfig = undefined;
    var vm_count: usize = 0;
    var section: enum { none, system, vm } = .none;
    var cur: VmConfig = .{};

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = trim(stripComment(raw_line));
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "[[")) {
            if (!std.mem.eql(u8, line, "[[vm]]")) return error.InvalidSyntax;
            if (section == .vm) {
                if (vm_count >= MAX_VMS) return error.TooManyVms;
                vm_buf[vm_count] = cur;
                vm_count += 1;
            }
            cur = .{};
            section = .vm;
            continue;
        }
        if (line[0] == '[') {
            if (section == .vm) {
                if (vm_count >= MAX_VMS) return error.TooManyVms;
                vm_buf[vm_count] = cur;
                vm_count += 1;
            }
            section = .none;
            if (std.mem.eql(u8, line, "[system]")) {
                section = .system;
            } else {
                return error.InvalidSyntax;
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidSyntax;
        const key = trim(line[0..eq]);
        const val = trim(line[eq + 1 ..]);

        switch (section) {
            .system => {
                if (std.mem.eql(u8, key, "run_dir")) {
                    cfg.system.run_dir = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "memory_budget")) {
                    cfg.system.memory_budget = try parseMemory(val);
                } else if (std.mem.eql(u8, key, "qemu")) {
                    cfg.system.qemu = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "dbus_daemon")) {
                    cfg.system.dbus_daemon = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "virtiofsd")) {
                    cfg.system.virtiofsd = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "bridge")) {
                    cfg.system.bridge = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "share_dir")) {
                    cfg.system.share_dir = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "share_tag")) {
                    cfg.system.share_tag = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "accel")) {
                    cfg.system.accel = try parseQuoted(ally, val);
                } else {
                    std.debug.print("config: ignoring unknown [system] key '{s}'\n", .{key});
                }
            },
            .vm => {
                if (std.mem.eql(u8, key, "name")) {
                    cur.name = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "memory")) {
                    cur.memory_bytes = try parseMemory(val);
                } else if (std.mem.eql(u8, key, "vcpus")) {
                    cur.vcpus = try parseU32(val);
                } else if (std.mem.eql(u8, key, "video")) {
                    cur.video = try parseVideo(val);
                } else if (std.mem.eql(u8, key, "disk")) {
                    cur.disk = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "disk_if")) {
                    const s = parseQuotedForCompare(val);
                    if (std.mem.eql(u8, s, "ide")) cur.disk_if = .ide else if (std.mem.eql(u8, s, "virtio")) cur.disk_if = .virtio else if (std.mem.eql(u8, s, "scsi") or std.mem.eql(u8, s, "virtio-scsi")) cur.disk_if = .scsi else return error.InvalidValue;
                } else if (std.mem.eql(u8, key, "cdrom")) {
                    cur.cdrom = try parseQuoted(ally, val);
                } else if (std.mem.eql(u8, key, "autostart")) {
                    cur.autostart = try parseBool(val);
                } else if (std.mem.eql(u8, key, "grid")) {
                    cur.grid = try parseBool(val);
                } else if (std.mem.eql(u8, key, "evictable")) {
                    cur.evictable = try parseBool(val);
                } else if (std.mem.eql(u8, key, "role")) {
                    const s = parseQuotedForCompare(val);
                    if (std.mem.eql(u8, s, "vm")) cur.role = .vm else if (std.mem.eql(u8, s, "admin")) cur.role = .admin else return error.InvalidValue;
                } else if (std.mem.eql(u8, key, "control_port")) {
                    cur.control_port = try parseBool(val);
                } else if (std.mem.eql(u8, key, "serial")) {
                    cur.serial = try parseBool(val);
                } else if (std.mem.eql(u8, key, "network")) {
                    const s = parseQuotedForCompare(val);
                    if (std.mem.eql(u8, s, "none")) cur.network = .none else if (std.mem.eql(u8, s, "user")) cur.network = .user else if (std.mem.eql(u8, s, "tap")) cur.network = .tap else return error.InvalidValue;
                } else if (std.mem.eql(u8, key, "nic")) {
                    const s = parseQuotedForCompare(val);
                    if (std.mem.eql(u8, s, "virtio")) cur.nic = .virtio else if (std.mem.eql(u8, s, "e1000")) cur.nic = .e1000 else return error.InvalidValue;
                } else if (std.mem.eql(u8, key, "flip_x")) {
                    cur.flip_x = try parseBool(val);
                } else if (std.mem.eql(u8, key, "flip_y")) {
                    cur.flip_y = try parseBool(val);
                } else if (std.mem.eql(u8, key, "usb_buses")) {
                    cur.usb_buses = if (val.len > 0 and val[0] == '"') try parseQuoted(ally, val) else ally.dupe(u8, trim(val)) catch return error.OutOfMemory;
                } else if (std.mem.eql(u8, key, "audio")) {
                    cur.audio = if (val.len > 0 and val[0] == '"') try parseQuoted(ally, val) else ally.dupe(u8, trim(val)) catch return error.OutOfMemory;
                } else if (std.mem.eql(u8, key, "hyperv")) {
                    cur.hyperv = try parseBool(val);
                } else if (std.mem.eql(u8, key, "overlay_cursor")) {
                    cur.overlay_cursor = try parseBool(val);
                } else if (std.mem.eql(u8, key, "hostfwd")) {
                    var tmp: [MAX_HOSTFWD]?[]const u8 = @splat(null);
                    var n: usize = 0;
                    try parseStringList(ally, val, &tmp, &n);
                    cur.hostfwd_count = n;
                    for (0..n) |i| cur.hostfwd[i] = tmp[i];
                } else if (std.mem.eql(u8, key, "shares")) {
                    var tmp: [MAX_SHARES]?[]const u8 = @splat(null);
                    var n: usize = 0;
                    try parseStringList(ally, val, &tmp, &n);
                    cur.share_count = n;
                    for (0..n) |i| cur.shares[i] = tmp[i];
                } else if (std.mem.eql(u8, key, "extra_args")) {
                    var tmp: [MAX_EXTRA_ARGS]?[]const u8 = @splat(null);
                    var n: usize = 0;
                    try parseStringList(ally, val, &tmp, &n);
                    cur.extra_arg_count = n;
                    for (0..n) |i| cur.extra_args[i] = tmp[i];
                } else {
                    std.debug.print("config: ignoring unknown [[vm]] key '{s}'\n", .{key});
                }
            },
            .none => return error.InvalidSyntax,
        }
    }
    if (section == .vm) {
        if (vm_count >= MAX_VMS) return error.TooManyVms;
        vm_buf[vm_count] = cur;
        vm_count += 1;
    }

    for (vm_buf[0..vm_count], 0..) |vm, i| {
        if (vm.name.len == 0) return error.MissingName;
        if (!validName(vm.name)) return error.InvalidValue;
        if (vm.memory_bytes < 32 * 1024 * 1024 or vm.memory_bytes > 1024 * 1024 * 1024 * 1024) return error.InvalidValue;
        if (vm.vcpus == 0 or vm.vcpus > 64) return error.InvalidValue;
        for (vm_buf[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, vm.name)) return error.DuplicateName;
        }
    }
    cfg.vms = ally.dupe(VmConfig, vm_buf[0..vm_count]) catch return error.OutOfMemory;
    return cfg;
}
