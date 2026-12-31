// zvmm-plugind: dynamic user-space plugin host for zvmm.
// Plugins live on the persistent data disk (/mnt/appdata/plugins/<id>/)
// with a plugin.toml manifest and an executable entry.  The rootfs only
// carries this generic host, so adding a new plugin never requires a
// firmware update.
//
// UI/CLI protocol (Unix socket, line based):
//   ping                       -> ok / PONG|zvmm-plugind
//   list                       -> ok / PLUGIN|... lines / END
//   reload                     -> ok / MSG|reloaded N plugins
//   run|ID|ACTION              -> ok / OUT|text   (or err / ERR|text)
//   enable|ID / disable|ID     -> ok / MSG|...
//   logs|ID                    -> ok / OUT|text
//
// Plugin executable contract: run as a child process with cwd = plugin dir,
// env ZVMM_PLUGIN_ID/ACTION/DIR/HOST_VERSION, JSON request on stdin and free
// text (or JSON containing "output") on stdout/stderr.  v1 supports
// on-demand action plugins; long-running services/events are phase 2.
const std = @import("std");

extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn socket(domain: c_int, socket_type: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const SockaddrUn, addrlen: c_uint) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, addrlen: ?*anyopaque) c_int;
extern "c" fn accept4(fd: c_int, addr: ?*anyopaque, addrlen: ?*anyopaque, flags: c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(stream: *anyopaque) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, n: usize, stream: *anyopaque) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, n: usize, stream: *anyopaque) usize;
extern "c" fn fseek(stream: *anyopaque, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *anyopaque) c_long;
extern "c" fn open(path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn opendir(path: [*:0]const u8) ?*anyopaque;
extern "c" fn readdir(dir: *anyopaque) ?*Dirent;
extern "c" fn closedir(dir: *anyopaque) c_int;
extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;

const SockaddrUn = extern struct { family: u16, path: [108]u8 };
const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short };
const Timespec = extern struct { sec: i64, nsec: i64 };
const Dirent = extern struct {
    ino: u64,
    off: u64,
    reclen: u16,
    dtype: u8,
    name: [256]u8,
};

const SEEK_SET: c_int = 0;
const SEEK_END: c_int = 2;
const O_RDONLY: c_int = 0;
const O_WRONLY: c_int = 1;
const O_CREAT: c_int = 64;
const O_TRUNC: c_int = 512;
const O_APPEND: c_int = 1024;
const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const SOCK_NONBLOCK: c_int = 0x800;
const POLLIN: c_short = 1;
const POLLERR: c_short = 8;
const POLLHUP: c_short = 16;
const SIGKILL: c_int = 9;
const SIGPIPE: c_int = 13;
const CLOCK_MONOTONIC: c_int = 1;
const HOST_VERSION = "v60";
const MAX_PLUGINS: usize = 24;
const MAX_BUTTONS: usize = 6;
const MAX_MANIFEST: usize = 65536;
const MAX_OUTPUT: usize = 16384;
const ACTION_TIMEOUT_MS: i64 = 30000;

var g_plugins_dir: [256]u8 = undefined;
var g_plugins_dir_len: usize = 0;
var g_log_dir: [256]u8 = undefined;
var g_log_dir_len: usize = 0;

const Button = struct {
    id: [40]u8 = @splat(0),
    id_len: usize = 0,
    label: [96]u8 = @splat(0),
    label_len: usize = 0,
    style: [16]u8 = @splat(0),
    style_len: usize = 0,
};

const PluginStatus = enum { ready, disabled, failed };

const Plugin = struct {
    dir: [64]u8 = @splat(0),
    dir_len: usize = 0,
    id: [40]u8 = @splat(0),
    id_len: usize = 0,
    name: [96]u8 = @splat(0),
    name_len: usize = 0,
    version: [24]u8 = @splat(0),
    version_len: usize = 0,
    entry: [160]u8 = @splat(0),
    entry_len: usize = 0,
    category: [32]u8 = @splat(0),
    category_len: usize = 0,
    icon: [24]u8 = @splat(0),
    icon_len: usize = 0,
    desc: [200]u8 = @splat(0),
    desc_len: usize = 0,
    buttons: [MAX_BUTTONS]Button = @splat(Button{}),
    button_count: usize = 0,
    status: PluginStatus = .failed,
    err_msg: [160]u8 = @splat(0),
    err_len: usize = 0,
    ui_enabled: bool = false,
    ui_title: [80]u8 = @splat(0),
    ui_title_len: usize = 0,
    ui_width: u32 = 760,
    ui_height: u32 = 540,
};

var g_plugins: [MAX_PLUGINS]Plugin = undefined;
var g_plugin_count: usize = 0;

fn nowMs() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

fn writeAll(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = write(fd, data.ptr + off, data.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn cstr(buf: []u8) [*:0]const u8 {
    return @ptrCast(buf.ptr);
}

fn copyStr(dst: []u8, len_out: *usize, s: []const u8) void {
    const n = @min(dst.len, s.len);
    @memcpy(dst[0..n], s[0..n]);
    len_out.* = n;
}

fn strOf(buf: []const u8, len: usize) []const u8 {
    return buf[0..@min(len, buf.len)];
}

fn readFile(path: [*:0]const u8, buf: []u8) ?usize {
    const f = fopen(path, "rb") orelse return null;
    defer _ = fclose(f);
    _ = fseek(f, 0, SEEK_END);
    const sz = ftell(f);
    if (sz < 0) return null;
    _ = fseek(f, 0, SEEK_SET);
    const want = @min(@as(usize, @intCast(sz)), buf.len);
    const n = fread(buf.ptr, 1, want, f);
    return n;
}

fn trimSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn stripQuotes(s: []const u8) []const u8 {
    var t = trimSpace(s);
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') t = t[1 .. t.len - 1];
    return t;
}

fn sanitize(dst: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    for (src) |ch| {
        if (n + 1 >= dst.len) break;
        if (ch == '|' or ch == '\n' or ch == '\r' or ch == '\t') {
            if (n + 3 >= dst.len) break;
            dst[n] = ' ';
            dst[n + 1] = '/';
            dst[n + 2] = ' ';
            n += 3;
        } else if (ch < 0x20) {
            dst[n] = ' ';
            n += 1;
        } else {
            dst[n] = ch;
            n += 1;
        }
    }
    return dst[0..n];
}

fn validPluginId(s: []const u8) bool {
    if (s.len == 0 or s.len > 40) return false;
    if (s[0] == '.' or s[0] == '-') return false;
    for (s) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.')) return false;
    }
    return !std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..");
}

fn validPluginEntry(s: []const u8) bool {
    if (s.len == 0 or s.len > 120) return false;
    if (s[0] == '/' or std.mem.indexOfScalar(u8, s, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        for (seg) |ch| {
            if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.')) return false;
        }
    }
    return true;
}

fn parseManifest(p: *Plugin, text: []const u8) void {
    p.button_count = 0;
    p.ui_enabled = false;
    p.ui_title_len = 0;
    p.ui_width = 760;
    p.ui_height = 540;
    p.entry_len = 0;
    copyStr(&p.entry, &p.entry_len, "bin/run.sh");
    copyStr(&p.category, &p.category_len, "工具");
    copyStr(&p.icon, &p.icon_len, "plugin");
    copyStr(&p.version, &p.version_len, "0.1.0");
    var manifest_enabled = true;
    var api_ok = true;
    var min_host_ok = true;
    var cur_button: ?usize = null;
    var in_ui = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var ln = trimSpace(raw);
        if (ln.len == 0 or ln[0] == '#') continue;
        if (std.mem.startsWith(u8, ln, "[[")) {
            in_ui = false;
            if (std.mem.startsWith(u8, ln, "[[button]]") and p.button_count < MAX_BUTTONS) {
                p.buttons[p.button_count] = .{};
                cur_button = p.button_count;
                p.button_count += 1;
            } else {
                cur_button = null;
            }
            continue;
        }
        if (ln[0] == '[') {
            cur_button = null;
            in_ui = std.mem.eql(u8, ln, "[ui]");
            if (in_ui) p.ui_enabled = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, ln, '=') orelse continue;
        const key = trimSpace(ln[0..eq]);
        var val = trimSpace(ln[eq + 1 ..]);
        // Strip simple trailing comment outside quotes.
        if (std.mem.indexOfScalar(u8, val, '#')) |hash| {
            if (std.mem.indexOfScalar(u8, val, '"') == null) val = trimSpace(val[0..hash]);
        }
        val = stripQuotes(val);
        if (cur_button) |bi| {
            const b = &p.buttons[bi];
            if (std.mem.eql(u8, key, "id")) copyStr(&b.id, &b.id_len, val) else if (std.mem.eql(u8, key, "label")) copyStr(&b.label, &b.label_len, val) else if (std.mem.eql(u8, key, "style")) copyStr(&b.style, &b.style_len, val);
            continue;
        }
        if (in_ui) {
            if (std.mem.eql(u8, key, "title")) copyStr(&p.ui_title, &p.ui_title_len, val)
            else if (std.mem.eql(u8, key, "width")) p.ui_width = std.fmt.parseInt(u32, val, 10) catch 760
            else if (std.mem.eql(u8, key, "height")) p.ui_height = std.fmt.parseInt(u32, val, 10) catch 540;
            continue;
        }
        if (std.mem.eql(u8, key, "id")) copyStr(&p.id, &p.id_len, val) else if (std.mem.eql(u8, key, "name")) copyStr(&p.name, &p.name_len, val) else if (std.mem.eql(u8, key, "version")) copyStr(&p.version, &p.version_len, val) else if (std.mem.eql(u8, key, "entry")) copyStr(&p.entry, &p.entry_len, val) else if (std.mem.eql(u8, key, "category")) copyStr(&p.category, &p.category_len, val) else if (std.mem.eql(u8, key, "icon")) copyStr(&p.icon, &p.icon_len, val) else if (std.mem.eql(u8, key, "description")) copyStr(&p.desc, &p.desc_len, val) else if (std.mem.eql(u8, key, "enabled")) {
            manifest_enabled = !(std.mem.eql(u8, val, "false") or std.mem.eql(u8, val, "0") or std.mem.eql(u8, val, "no"));
        } else if (std.mem.eql(u8, key, "api")) {
            const api = std.fmt.parseInt(u32, val, 10) catch 0;
            api_ok = api == 1 or api == 2;
        } else if (std.mem.eql(u8, key, "min_host")) {
            if (val.len >= 2 and (val[0] == 'v' or val[0] == 'V')) {
                const num = std.fmt.parseInt(u32, val[1..], 10) catch 0;
                if (num > 60) min_host_ok = false;
            }
        }
    }
    if (p.id_len == 0) copyStr(&p.id, &p.id_len, strOf(&p.dir, p.dir_len));
    if (p.name_len == 0) copyStr(&p.name, &p.name_len, strOf(&p.id, p.id_len));
    if (p.ui_title_len == 0) copyStr(&p.ui_title, &p.ui_title_len, strOf(&p.name, p.name_len));
    if (p.button_count == 0 and !p.ui_enabled) {
        p.buttons[0] = .{};
        copyStr(&p.buttons[0].id, &p.buttons[0].id_len, "run");
        copyStr(&p.buttons[0].label, &p.buttons[0].label_len, "运行");
        copyStr(&p.buttons[0].style, &p.buttons[0].style_len, "primary");
        p.button_count = 1;
    }
    for (0..p.button_count) |bi| {
        const b = &p.buttons[bi];
        if (b.id_len == 0) copyStr(&b.id, &b.id_len, "run");
        if (b.label_len == 0) copyStr(&b.label, &b.label_len, strOf(&b.id, b.id_len));
    }
    if (!api_ok) {
        p.status = .failed;
        copyStr(&p.err_msg, &p.err_len, "不兼容的插件 API（需要 api=1 或 2）");
        return;
    }
    if (!min_host_ok) {
        p.status = .failed;
        copyStr(&p.err_msg, &p.err_len, "需要更高版本的系统");
        return;
    }
    if (!validPluginId(strOf(&p.id, p.id_len))) {
        p.status = .failed;
        copyStr(&p.err_msg, &p.err_len, "插件 ID 非法（仅允许字母/数字/._-）");
        return;
    }
    if (!validPluginEntry(strOf(&p.entry, p.entry_len))) {
        p.status = .failed;
        copyStr(&p.err_msg, &p.err_len, "入口路径非法（禁止绝对路径和 ..）");
        return;
    }
    if (!manifest_enabled) {
        p.status = .disabled;
        copyStr(&p.err_msg, &p.err_len, "清单中已禁用");
        return;
    }
    var marker: [300]u8 = undefined;
    const marker_s = std.fmt.bufPrint(&marker, "{s}/.disabled/{s}", .{ g_plugins_dir[0..g_plugins_dir_len], strOf(&p.id, p.id_len) }) catch "";
    var marker_z: [320]u8 = undefined;
    if (marker_s.len + 1 <= marker_z.len) {
        @memcpy(marker_z[0..marker_s.len], marker_s);
        marker_z[marker_s.len] = 0;
        if (access(cstr(marker_z[0 .. marker_s.len + 1]), 0) == 0) {
            p.status = .disabled;
            copyStr(&p.err_msg, &p.err_len, "已禁用");
            return;
        }
    }
    var entry_path: [420]u8 = undefined;
    const ep_s = std.fmt.bufPrint(&entry_path, "{s}/{s}/{s}", .{ g_plugins_dir[0..g_plugins_dir_len], strOf(&p.dir, p.dir_len), strOf(&p.entry, p.entry_len) }) catch "";
    var ep_z: [440]u8 = undefined;
    if (ep_s.len + 1 <= ep_z.len) {
        @memcpy(ep_z[0..ep_s.len], ep_s);
        ep_z[ep_s.len] = 0;
        if (access(cstr(ep_z[0 .. ep_s.len + 1]), 1) != 0) {
            p.status = .failed;
            copyStr(&p.err_msg, &p.err_len, "入口文件不存在或不可执行");
            return;
        }
    } else {
        p.status = .failed;
        copyStr(&p.err_msg, &p.err_len, "入口路径过长");
        return;
    }
    p.status = .ready;
}

fn scanPlugins() usize {
    g_plugin_count = 0;
    var dir_buf: [280]u8 = undefined;
    const dir_s = std.fmt.bufPrint(&dir_buf, "{s}", .{g_plugins_dir[0..g_plugins_dir_len]}) catch return 0;
    dir_buf[dir_s.len] = 0;
    const dir = opendir(cstr(dir_buf[0 .. dir_s.len + 1])) orelse return 0;
    defer _ = closedir(dir);
    while (readdir(dir)) |ent| {
        const name_ptr: [*]const u8 = @ptrCast(&ent.name);
        var nlen: usize = 0;
        while (nlen < 255 and name_ptr[nlen] != 0) nlen += 1;
        const name = name_ptr[0..nlen];
        if (name.len == 0 or name[0] == '.') continue;
        if (g_plugin_count >= MAX_PLUGINS) break;
        var p = &g_plugins[g_plugin_count];
        p.* = .{};
        copyStr(&p.dir, &p.dir_len, name);
        copyStr(&p.id, &p.id_len, name);
        copyStr(&p.name, &p.name_len, name);
        var mpath: [420]u8 = undefined;
        const ms = std.fmt.bufPrint(&mpath, "{s}/{s}/plugin.toml", .{ g_plugins_dir[0..g_plugins_dir_len], name }) catch {
            g_plugin_count += 1;
            continue;
        };
        mpath[ms.len] = 0;
        var text_buf: [MAX_MANIFEST]u8 = undefined;
        if (readFile(cstr(mpath[0 .. ms.len + 1]), &text_buf)) |n| {
            parseManifest(p, text_buf[0..n]);
        } else {
            p.status = .failed;
            copyStr(&p.err_msg, &p.err_len, "缺少 plugin.toml");
        }
        if (p.id_len == 0) copyStr(&p.id, &p.id_len, strOf(&p.dir, p.dir_len));
        g_plugin_count += 1;
    }
    return g_plugin_count;
}

fn findPlugin(id: []const u8) ?*Plugin {
    for (g_plugins[0..g_plugin_count]) |*p| {
        if (std.mem.eql(u8, strOf(&p.id, p.id_len), id)) return p;
    }
    return null;
}

fn sendSimple(fd: c_int, ok: bool, kind: []const u8, text: []const u8) void {
    var buf: [4096]u8 = undefined;
    const head = if (ok) "ok\n" else "err\n";
    var clean: [1024]u8 = undefined;
    const s = sanitize(&clean, text);
    const msg = std.fmt.bufPrint(&buf, "{s}{s}|{s}\n", .{ head, kind, s }) catch return;
    _ = writeAll(fd, msg);
}

fn sanitizeLine(alloc_clean: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    for (s) |ch| {
        if (n >= alloc_clean.len) break;
        if (ch == '|' or ch == '\n' or ch == '\r' or ch == '\t') {
            alloc_clean[n] = ' ';
            n += 1;
        } else if (ch >= 0x20) {
            alloc_clean[n] = ch;
            n += 1;
        }
    }
    return alloc_clean[0..n];
}

fn writeList(fd: c_int) void {
    const n = scanPlugins();
    _ = writeAll(fd, "ok\n");
    for (g_plugins[0..n]) |*p| {
        var c_id: [64]u8 = undefined;
        var c_name: [240]u8 = undefined;
        var c_ver: [48]u8 = undefined;
        var c_cat: [80]u8 = undefined;
        var c_icon: [48]u8 = undefined;
        var c_desc: [500]u8 = undefined;
        var c_err: [300]u8 = undefined;
        var c_title: [160]u8 = undefined;
        var c_entry: [160]u8 = undefined;
        var bbuf: [600]u8 = undefined;
        var blen: usize = 0;
        for (0..p.button_count) |bi| {
            const b = &p.buttons[bi];
            if (std.fmt.bufPrint(bbuf[blen..], "{s}{s}:{s}:{s}", .{
                if (bi == 0) "" else ",",
                strOf(&b.id, b.id_len),
                strOf(&b.label, b.label_len),
                strOf(&b.style, b.style_len),
            })) |part| {
                blen += part.len;
            } else |_| {}
        }
        const status = switch (p.status) {
            .ready => "ready",
            .disabled => "disabled",
            .failed => "error",
        };
        const err_s = if (p.status == .ready) "" else sanitize(&c_err, strOf(&p.err_msg, p.err_len));
        var line: [2048]u8 = undefined;
        const msg = std.fmt.bufPrint(&line, "PLUGIN|{s}|{s}|{s}|{s}|{s}|{s}|{s}|{s}|{s}|{d}|{s}|{d}|{d}|{s}\n", .{
            sanitize(&c_id, strOf(&p.id, p.id_len)),
            sanitize(&c_name, strOf(&p.name, p.name_len)),
            sanitize(&c_ver, strOf(&p.version, p.version_len)),
            status,
            sanitize(&c_cat, strOf(&p.category, p.category_len)),
            sanitize(&c_icon, strOf(&p.icon, p.icon_len)),
            bbuf[0..blen],
            sanitize(&c_desc, strOf(&p.desc, p.desc_len)),
            err_s,
            @intFromBool(p.ui_enabled),
            sanitize(&c_title, strOf(&p.ui_title, p.ui_title_len)),
            p.ui_width,
            p.ui_height,
            sanitize(&c_entry, strOf(&p.entry, p.entry_len)),
        }) catch continue;
        _ = writeAll(fd, msg);
    }
    _ = writeAll(fd, "END\n");
}

fn writeLog(log_dir: []const u8, id: []const u8, text: []const u8) void {
    var lp: [420]u8 = undefined;
    const ls = std.fmt.bufPrint(&lp, "{s}/{s}.log", .{ log_dir, id }) catch return;
    var lz: [440]u8 = undefined;
    @memcpy(lz[0..ls.len], ls);
    lz[ls.len] = 0;
    const f = fopen(cstr(lz[0 .. ls.len + 1]), "ab") orelse return;
    defer _ = fclose(f);
    _ = fwrite(text.ptr, 1, text.len, f);
}

fn runAction(fd: c_int, id: []const u8, action: []const u8) void {
    _ = scanPlugins();
    const p = findPlugin(id) orelse {
        sendSimple(fd, false, "ERR", "插件不存在");
        return;
    };
    if (p.status != .ready) {
        sendSimple(fd, false, "ERR", if (p.status == .disabled) "插件已禁用" else strOf(&p.err_msg, p.err_len));
        return;
    }
    if (action.len > 40) {
        sendSimple(fd, false, "ERR", "动作 ID 过长");
        return;
    }
    var pdir: [340]u8 = undefined;
    const pds = std.fmt.bufPrint(&pdir, "{s}/{s}", .{ g_plugins_dir[0..g_plugins_dir_len], strOf(&p.dir, p.dir_len) }) catch {
        sendSimple(fd, false, "ERR", "路径错误");
        return;
    };
    pdir[pds.len] = 0;
    var epath: [500]u8 = undefined;
    const eps = std.fmt.bufPrint(&epath, "{s}/{s}", .{ pdir[0..pds.len], strOf(&p.entry, p.entry_len) }) catch {
        sendSimple(fd, false, "ERR", "入口路径错误");
        return;
    };
    epath[eps.len] = 0;
    var id_z: [64]u8 = undefined;
    const id_z_len = @min(p.id_len, 39);
    @memcpy(id_z[0..id_z_len], p.id[0..id_z_len]);
    id_z[id_z_len] = 0;
    var env_id: [128]u8 = undefined;
    const eid_s = std.fmt.bufPrint(&env_id, "ZVMM_PLUGIN_ID={s}", .{id_z[0..id_z_len]}) catch "";
    env_id[eid_s.len] = 0;
    var env_action: [128]u8 = undefined;
    var act_clean: [64]u8 = undefined;
    const ac = sanitizeLine(&act_clean, action);
    const ea_s = std.fmt.bufPrint(&env_action, "ZVMM_PLUGIN_ACTION={s}", .{ac}) catch "";
    env_action[ea_s.len] = 0;
    var env_dir: [420]u8 = undefined;
    const ed_s = std.fmt.bufPrint(&env_dir, "ZVMM_PLUGIN_DIR={s}", .{pdir[0..pds.len]}) catch "";
    env_dir[ed_s.len] = 0;

    var in_fds: [2]c_int = .{ -1, -1 };
    var out_fds: [2]c_int = .{ -1, -1 };
    if (pipe(&in_fds) != 0) {
        sendSimple(fd, false, "ERR", "pipe 失败");
        return;
    }
    if (pipe(&out_fds) != 0) {
        _ = close(in_fds[0]);
        _ = close(in_fds[1]);
        sendSimple(fd, false, "ERR", "pipe 失败");
        return;
    }
    const pid = fork();
    if (pid < 0) {
        _ = close(in_fds[0]);
        _ = close(in_fds[1]);
        _ = close(out_fds[0]);
        _ = close(out_fds[1]);
        sendSimple(fd, false, "ERR", "fork 失败");
        return;
    }
    if (pid == 0) {
        _ = setpgid(0, 0);
        _ = dup2(in_fds[0], 0);
        _ = dup2(out_fds[1], 1);
        _ = dup2(out_fds[1], 2);
        _ = close(in_fds[0]);
        _ = close(in_fds[1]);
        _ = close(out_fds[0]);
        _ = close(out_fds[1]);
        var cfd: c_int = 3;
        while (cfd < 1024) : (cfd += 1) _ = close(cfd);
        _ = chdir(cstr(pdir[0 .. pds.len + 1]));
        var argv = [_:null]?[*:0]const u8{ @ptrCast(epath[0 .. eps.len + 1].ptr), null };
        var envp = [_:null]?[*:0]const u8{
            "PATH=/bin:/sbin:/usr/bin:/usr/sbin",
            "HOME=/tmp",
            "TERM=linux",
            "ZVMM_HOST_VERSION=v60",
            @ptrCast(env_id[0 .. eid_s.len + 1].ptr),
            @ptrCast(env_action[0 .. ea_s.len + 1].ptr),
            @ptrCast(env_dir[0 .. ed_s.len + 1].ptr),
            null,
        };
        _ = execve(@ptrCast(epath[0 .. eps.len + 1].ptr), @ptrCast(&argv), @ptrCast(&envp));
        _ = _exit(127);
    }
    _ = close(in_fds[0]);
    _ = close(out_fds[1]);

    // Send JSON action request to plugin stdin, then close it.
    {
        var req: [512]u8 = undefined;
        var clean_act: [64]u8 = undefined;
        const ca = sanitizeLine(&clean_act, action);
        const req_s = std.fmt.bufPrint(&req, "{{\"method\":\"action\",\"params\":{{\"action\":\"{s}\",\"plugin\":\"{s}\"}}}}\n", .{ ca, strOf(&p.id, p.id_len) }) catch "";
        if (req_s.len > 0) _ = writeAll(in_fds[1], req_s);
    }
    _ = close(in_fds[1]);

    const deadline = nowMs() + ACTION_TIMEOUT_MS;
    var out_buf: [MAX_OUTPUT]u8 = undefined;
    var out_len: usize = 0;
    var timed_out = false;
    while (true) {
        const remain = deadline - nowMs();
        if (remain <= 0) {
            timed_out = true;
            _ = kill(-pid, SIGKILL);
            _ = kill(pid, SIGKILL);
            break;
        }
        var pfd: PollFd = .{ .fd = out_fds[0], .events = POLLIN, .revents = 0 };
        const pr = poll(@ptrCast(&pfd), 1, @intCast(@min(remain, 500)));
        if (pr == 0) continue;
        if (pr < 0) continue;
        var tmp: [2048]u8 = undefined;
        const n = read(out_fds[0], &tmp, tmp.len);
        if (n <= 0) break;
        const chunk = tmp[0..@intCast(n)];
        const room = if (out_len < out_buf.len) out_buf.len - out_len else 0;
        if (room > 0) {
            const take = @min(room, chunk.len);
            @memcpy(out_buf[out_len .. out_len + take], chunk[0..take]);
            out_len += take;
        }
    }
    _ = close(out_fds[0]);
    var status: c_int = 0;
    _ = waitpid(pid, &status, 0);
    // Reap/terminate any background descendants left in the plugin process group.
    _ = kill(-pid, SIGKILL);
    const exit_code: i32 = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);

    // Persist recent action output in the plugin log.
    {
        var hdr: [200]u8 = undefined;
        const hs = std.fmt.bufPrint(&hdr, "[{d}] action={s} exit={d} timeout={}\n", .{ @divTrunc(nowMs(), 1000), action, exit_code, timed_out }) catch "";
        if (hs.len > 0) {
            writeLog(g_log_dir[0..g_log_dir_len], strOf(&p.id, p.id_len), hs);
            writeLog(g_log_dir[0..g_log_dir_len], strOf(&p.id, p.id_len), out_buf[0..out_len]);
            writeLog(g_log_dir[0..g_log_dir_len], strOf(&p.id, p.id_len), "\n");
        }
    }

    var clean: [2200]u8 = undefined;
    var clean_s = sanitize(&clean, out_buf[0..out_len]);
    if (clean_s.len == 0) clean_s = if (timed_out) "执行超时（30 秒）" else if (exit_code == 0) "执行成功（无输出）" else "执行失败（无输出）";
    if (timed_out) {
        sendSimple(fd, false, "ERR", std.fmt.bufPrint(&clean, "{s}", .{"执行超时（30 秒）"}) catch "执行超时");
    } else if (exit_code != 0) {
        var msg_buf: [2400]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "退出码 {d}: {s}", .{ exit_code, clean_s }) catch clean_s;
        sendSimple(fd, false, "ERR", msg);
    } else {
        sendSimple(fd, true, "OUT", clean_s);
    }
}

fn writeLogs(fd: c_int, id: []const u8) void {
    _ = scanPlugins();
    const p = findPlugin(id) orelse {
        sendSimple(fd, false, "ERR", "插件不存在");
        return;
    };
    var lp: [420]u8 = undefined;
    const ls = std.fmt.bufPrint(&lp, "{s}/{s}.log", .{ g_log_dir[0..g_log_dir_len], strOf(&p.id, p.id_len) }) catch {
        sendSimple(fd, false, "ERR", "日志路径错误");
        return;
    };
    var lz: [440]u8 = undefined;
    @memcpy(lz[0..ls.len], ls);
    lz[ls.len] = 0;
    var buf: [4096]u8 = undefined;
    if (readFile(cstr(lz[0 .. ls.len + 1]), &buf)) |n| {
        const start = if (n > 3000) n - 3000 else 0;
        sendSimple(fd, true, "OUT", buf[start..n]);
    } else {
        sendSimple(fd, true, "OUT", "暂无日志");
    }
}

fn setEnabled(fd: c_int, id: []const u8, enabled: bool) void {
    _ = scanPlugins();
    const p = findPlugin(id) orelse {
        sendSimple(fd, false, "ERR", "插件不存在");
        return;
    };
    var dirp: [360]u8 = undefined;
    const ds = std.fmt.bufPrint(&dirp, "{s}/.disabled", .{g_plugins_dir[0..g_plugins_dir_len]}) catch return;
    dirp[ds.len] = 0;
    _ = mkdir(cstr(dirp[0 .. ds.len + 1]), 0o755);
    var fp: [440]u8 = undefined;
    const fs = std.fmt.bufPrint(&fp, "{s}/.disabled/{s}", .{ g_plugins_dir[0..g_plugins_dir_len], strOf(&p.id, p.id_len) }) catch return;
    fp[fs.len] = 0;
    if (enabled) {
        _ = unlink(cstr(fp[0 .. fs.len + 1]));
        sendSimple(fd, true, "MSG", "插件已启用");
    } else {
        const f = fopen(cstr(fp[0 .. fs.len + 1]), "wb");
        if (f) |ff| _ = fclose(ff);
        sendSimple(fd, true, "MSG", "插件已禁用");
    }
}

fn handleClientLine(fd: c_int, line_in: []const u8) void {
    var line = line_in;
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    if (line.len == 0) {
        _ = writeAll(fd, "err\nERR|empty request\n");
        return;
    }
    if (std.mem.eql(u8, line, "ping")) {
        _ = writeAll(fd, "ok\nPONG|zvmm-plugind\n");
    } else if (std.mem.eql(u8, line, "list")) {
        writeList(fd);
    } else if (std.mem.eql(u8, line, "reload")) {
        const n = scanPlugins();
        var msg: [80]u8 = undefined;
        const s = std.fmt.bufPrint(&msg, "已重新扫描，共 {d} 个插件", .{n}) catch "已重新扫描";
        sendSimple(fd, true, "MSG", s);
    } else if (std.mem.startsWith(u8, line, "run|")) {
        const rest = line[4..];
        if (std.mem.indexOfScalar(u8, rest, '|')) |pos| {
            runAction(fd, rest[0..pos], rest[pos + 1 ..]);
        } else {
            sendSimple(fd, false, "ERR", "用法: run|插件ID|动作ID");
        }
    } else if (std.mem.startsWith(u8, line, "enable|")) {
        setEnabled(fd, line[7..], true);
    } else if (std.mem.startsWith(u8, line, "disable|")) {
        setEnabled(fd, line[8..], false);
    } else if (std.mem.startsWith(u8, line, "logs|")) {
        writeLogs(fd, line[5..]);
    } else {
        sendSimple(fd, false, "ERR", "未知命令");
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var plugins_dir: []const u8 = "/mnt/appdata/plugins";
    var log_dir: []const u8 = "/mnt/appdata/logs/plugins";
    var sock_path: []const u8 = "/run/zvmm/plugin.sock";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--plugins-dir") and i + 1 < args.len) {
            i += 1;
            plugins_dir = args[i];
        } else if (std.mem.eql(u8, a, "--log-dir") and i + 1 < args.len) {
            i += 1;
            log_dir = args[i];
        } else if (std.mem.eql(u8, a, "--socket") and i + 1 < args.len) {
            i += 1;
            sock_path = args[i];
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("usage: zvmm-plugind [--plugins-dir DIR] [--log-dir DIR] [--socket PATH]\n", .{});
            return;
        }
    }
    g_plugins_dir_len = @min(g_plugins_dir.len, plugins_dir.len);
    @memcpy(g_plugins_dir[0..g_plugins_dir_len], plugins_dir[0..g_plugins_dir_len]);
    g_log_dir_len = @min(g_log_dir.len, log_dir.len);
    @memcpy(g_log_dir[0..g_log_dir_len], log_dir[0..g_log_dir_len]);
    {
        var d: [300]u8 = undefined;
        const ds = std.fmt.bufPrint(&d, "{s}", .{log_dir}) catch "";
        d[ds.len] = 0;
        _ = mkdir(cstr(d[0 .. ds.len + 1]), 0o755);
    }
    if (sock_path.len >= 108) {
        std.debug.print("zvmm-plugind: socket path too long\n", .{});
        return;
    }
    _ = signal(SIGPIPE, 1);
    _ = unlink(@ptrCast(sock_path.ptr));
    var addr: SockaddrUn = std.mem.zeroes(SockaddrUn);
    addr.family = AF_UNIX;
    @memcpy(addr.path[0..sock_path.len], sock_path);
    const sfd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0);
    if (sfd < 0) {
        std.debug.print("zvmm-plugind: socket failed\n", .{});
        return;
    }
    if (bind(sfd, &addr, @sizeOf(SockaddrUn)) != 0 or listen(sfd, 8) != 0) {
        std.debug.print("zvmm-plugind: bind/listen failed: {s}\n", .{sock_path});
        _ = close(sfd);
        return;
    }
    {
        var sz_z: [120]u8 = undefined;
        @memcpy(sz_z[0..sock_path.len], sock_path);
        sz_z[sock_path.len] = 0;
        _ = chmod(cstr(sz_z[0 .. sock_path.len + 1]), 0o666);
    }
    const n = scanPlugins();
    std.debug.print("zvmm-plugind: ready socket={s} plugins_dir={s} plugins={d} host={s}\n", .{ sock_path, plugins_dir, n, HOST_VERSION });
    const MAX_CLIENTS = 16;
    var c_fds: [MAX_CLIENTS]c_int = @splat(-1);
    var c_lens: [MAX_CLIENTS]usize = @splat(0);
    var c_bufs: [MAX_CLIENTS][4096]u8 = undefined;
    while (true) {
        var pfds: [MAX_CLIENTS + 1]PollFd = undefined;
        pfds[0] = .{ .fd = sfd, .events = POLLIN, .revents = 0 };
        for (0..MAX_CLIENTS) |ci| {
            pfds[ci + 1] = .{ .fd = c_fds[ci], .events = POLLIN, .revents = 0 };
        }
        const pr = poll(@ptrCast(&pfds), MAX_CLIENTS + 1, 500);
        if (pr <= 0) continue;
        if ((pfds[0].revents & POLLIN) != 0) {
            while (true) {
                const cfd = accept4(sfd, null, null, SOCK_NONBLOCK);
                if (cfd < 0) break;
                var placed = false;
                for (0..MAX_CLIENTS) |ci| {
                    if (c_fds[ci] < 0) {
                        c_fds[ci] = cfd;
                        c_lens[ci] = 0;
                        placed = true;
                        break;
                    }
                }
                if (!placed) _ = close(cfd);
            }
        }
        for (0..MAX_CLIENTS) |ci| {
            const cfd = c_fds[ci];
            if (cfd < 0) continue;
            const re = pfds[ci + 1].revents;
            if ((re & (POLLIN | POLLHUP | POLLERR)) == 0) continue;
            var need_close = false;
            if ((re & POLLIN) != 0) {
                if (c_lens[ci] + 1 >= c_bufs[ci].len) c_lens[ci] = 0;
                const rn = read(cfd, c_bufs[ci][c_lens[ci]..].ptr, c_bufs[ci].len - c_lens[ci]);
                if (rn <= 0) {
                    if (rn == 0) need_close = true;
                } else {
                    c_lens[ci] += @intCast(rn);
                }
            }
            while (true) {
                const nl = std.mem.indexOfScalar(u8, c_bufs[ci][0..c_lens[ci]], '\n') orelse break;
                const line = c_bufs[ci][0..nl];
                var copy: [2048]u8 = undefined;
                const cl = @min(line.len, copy.len);
                @memcpy(copy[0..cl], line[0..cl]);
                const rest = c_lens[ci] - (nl + 1);
                if (rest > 0) std.mem.copyForwards(u8, c_bufs[ci][0..rest], c_bufs[ci][nl + 1 .. c_lens[ci]]);
                c_lens[ci] = rest;
                handleClientLine(cfd, copy[0..cl]);
            }
            if (need_close or (re & (POLLHUP | POLLERR)) != 0) {
                _ = close(cfd);
                c_fds[ci] = -1;
                c_lens[ci] = 0;
            }
        }
    }
}
