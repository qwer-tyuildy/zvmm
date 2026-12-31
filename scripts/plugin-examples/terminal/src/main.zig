// Interactive terminal plugin for zvmm: Zig PTY + libvterm (C shim) + plugin UI.
const std = @import("std");

const Winsize = extern struct { ws_row: u16, ws_col: u16, ws_xpixel: u16, ws_ypixel: u16 };
const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short };

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?*anyopaque, termp: ?*anyopaque, winp: ?*Winsize) c_int;
extern "c" fn fork() c_int;
extern "c" fn setsid() c_int;
extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;

const ZVTerm = opaque {};
extern "c" fn zvt_new(rows: c_int, cols: c_int) ?*ZVTerm;
extern "c" fn zvt_free(z: ?*ZVTerm) void;
extern "c" fn zvt_write(z: *ZVTerm, data: [*]const u8, len: usize) void;
extern "c" fn zvt_consume_dirty(z: *ZVTerm) c_int;
extern "c" fn zvt_get_cursor(z: *ZVTerm, row: *c_int, col: *c_int, visible: *c_int) void;
extern "c" fn zvt_get_cell(z: *ZVTerm, row: c_int, col: c_int, cp: *u32, width: *c_int, flags: *c_int, fg: *u32, bg: *u32) c_int;

const COLS: u32 = 84;
const ROWS: u32 = 33;
const DEFAULT_FG: u32 = 0xD1D5DB;
const POLLIN: c_short = 1;
const POLLERR: c_short = 8;
const POLLHUP: c_short = 16;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const O_NONBLOCK: c_int = 0x800;
const SIGPIPE: c_int = 13;
const SIGTERM: c_int = 15;
const SIGKILL: c_int = 9;
const TIOCSCTTY: c_ulong = 0x540E;
var g_quit: bool = false;
fn onTerm(sig: c_int) callconv(.c) void { _ = sig; g_quit = true; }

const Out = struct {
    buf: []u8,
    len: usize = 0,
    fn raw(self: *Out, s: []const u8) void {
        if (self.len + s.len > self.buf.len) return;
        @memcpy(self.buf[self.len .. self.len + s.len], s);
        self.len += s.len;
    }
    fn ch(self: *Out, b: u8) void {
        if (self.len + 1 > self.buf.len) return;
        self.buf[self.len] = b;
        self.len += 1;
    }
    fn fmt(self: *Out, comptime f: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(self.buf[self.len..], f, args) catch return;
        self.len += s.len;
    }
};

fn cpToUtf8(out: *Out, cp: u32) void {
    if (cp == 0 or cp == 0xFFFF or cp > 0x10FFFF) {
        out.ch(' ');
        return;
    }
    if (cp < 0x80) out.ch(@intCast(cp))
    else if (cp < 0x800) {
        out.ch(@intCast(0xC0 | (cp >> 6)));
        out.ch(@intCast(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.ch(@intCast(0xE0 | (cp >> 12)));
        out.ch(@intCast(0x80 | ((cp >> 6) & 0x3F)));
        out.ch(@intCast(0x80 | (cp & 0x3F)));
    } else {
        out.ch(@intCast(0xF0 | (cp >> 18)));
        out.ch(@intCast(0x80 | ((cp >> 12) & 0x3F)));
        out.ch(@intCast(0x80 | ((cp >> 6) & 0x3F)));
        out.ch(@intCast(0x80 | (cp & 0x3F)));
    }
}

const Run = struct { y: u32, x: u32, n: u32, fg: u32, bg: u32, flags: u32 };

fn render(vt: *ZVTerm, out_buf: []u8) usize {
    var out = Out{ .buf = out_buf };
    var row: c_int = 0;
    var col: c_int = 0;
    var vis: c_int = 1;
    zvt_get_cursor(vt, &row, &col, &vis);
    out.raw("{\"type\":\"render\",\"title\":\"终端\",\"root\":{\"type\":\"column\",\"gap\":0,\"padding\":0,\"children\":[");
    out.fmt("{{\"type\":\"terminal\",\"id\":\"term\",\"cols\":{d},\"rows\":{d},\"cursor_x\":{d},\"cursor_y\":{d},\"cursor_visible\":{s},\"lines\":[", .{
        COLS, ROWS, @max(0, col), @max(0, row), if (vis != 0) "true" else "false",
    });
    var runs: [1600]Run = undefined;
    var run_count: usize = 0;
    var r: u32 = 0;
    while (r < ROWS) : (r += 1) {
        if (r > 0) out.ch(',');
        out.ch('"');
        var active = false;
        var cur = Run{ .y = r, .x = 0, .n = 0, .fg = 0, .bg = 0, .flags = 0 };
        var c: u32 = 0;
        while (c < COLS) : (c += 1) {
            var cp: u32 = 0;
            var width: c_int = 0;
            var flags: c_int = 0;
            var fg: u32 = DEFAULT_FG;
            var bg: u32 = 0;
            _ = zvt_get_cell(vt, @intCast(r), @intCast(c), &cp, &width, &flags, &fg, &bg);
            if (width != 0) cpToUtf8(&out, cp);
            const styled = (fg != DEFAULT_FG or bg != 0 or flags != 0) and width != 0;
            const uf: u32 = @intCast(flags);
            if (styled) {
                if (active and cur.fg == fg and cur.bg == bg and cur.flags == uf) {
                    cur.n += 1;
                } else {
                    if (active and cur.n > 0 and run_count < runs.len) {
                        runs[run_count] = cur;
                        run_count += 1;
                    }
                    active = true;
                    cur = .{ .y = r, .x = c, .n = 1, .fg = fg, .bg = bg, .flags = uf };
                }
            } else if (active) {
                if (cur.n > 0 and run_count < runs.len) {
                    runs[run_count] = cur;
                    run_count += 1;
                }
                active = false;
                cur.n = 0;
            }
        }
        if (active and cur.n > 0 and run_count < runs.len) {
            runs[run_count] = cur;
            run_count += 1;
        }
        out.ch('"');
    }
    out.raw("],\"runs\":[");
    var i: usize = 0;
    while (i < run_count) : (i += 1) {
        if (i > 0) out.ch(',');
        const rr = runs[i];
        out.fmt("{{\"y\":{d},\"x\":{d},\"n\":{d},\"fg\":{d},\"bg\":{d},\"flags\":{d}}}", .{ rr.y, rr.x, rr.n, rr.fg, rr.bg, rr.flags });
    }
    out.raw("]}]}}");
    return out.len;
}

fn setNonBlock(fd: c_int) void {
    const fl = fcntl(fd, F_GETFL);
    if (fl >= 0) _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

fn extractJsonString(line: []const u8, key: []const u8, out: []u8) []const u8 {
    var pat_buf: [64]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\":\"", .{key}) catch return "";
    const p0 = std.mem.indexOf(u8, line, pat) orelse return "";
    var i = p0 + pat.len;
    var n: usize = 0;
    while (i < line.len and line[i] != '"' and n + 1 < out.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            out[n] = switch (line[i]) { 'n' => '\n', 'r' => '\r', 't' => '\t', else => line[i] };
        } else out[n] = line[i];
        n += 1;
    }
    return out[0..n];
}

fn writeAll(fd: c_int, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const w = write(fd, data.ptr + off, data.len - off);
        if (w <= 0) break;
        off += @intCast(w);
    }
}

fn sendKey(master: c_int, val: []const u8) void {
    var seq: ?[]const u8 = null;
    if (std.mem.eql(u8, val, "Enter")) seq = "\r"
    else if (std.mem.eql(u8, val, "Backspace")) seq = "\x7f"
    else if (std.mem.eql(u8, val, "Tab")) seq = "\t"
    else if (std.mem.eql(u8, val, "Shift-Tab")) seq = "\x1b[Z"
    else if (std.mem.eql(u8, val, "Esc")) seq = "\x1b"
    else if (std.mem.eql(u8, val, "Up")) seq = "\x1b[A"
    else if (std.mem.eql(u8, val, "Down")) seq = "\x1b[B"
    else if (std.mem.eql(u8, val, "Right")) seq = "\x1b[C"
    else if (std.mem.eql(u8, val, "Left")) seq = "\x1b[D"
    else if (std.mem.eql(u8, val, "Home")) seq = "\x1b[H"
    else if (std.mem.eql(u8, val, "End")) seq = "\x1b[F"
    else if (std.mem.eql(u8, val, "PgUp")) seq = "\x1b[5~"
    else if (std.mem.eql(u8, val, "PgDn")) seq = "\x1b[6~"
    else if (std.mem.eql(u8, val, "Insert")) seq = "\x1b[2~"
    else if (std.mem.eql(u8, val, "Delete")) seq = "\x1b[3~"
    else if (std.mem.eql(u8, val, "F1")) seq = "\x1bOP"
    else if (std.mem.eql(u8, val, "F2")) seq = "\x1bOQ"
    else if (std.mem.eql(u8, val, "F3")) seq = "\x1bOR"
    else if (std.mem.eql(u8, val, "F4")) seq = "\x1bOS"
    else if (std.mem.eql(u8, val, "F5")) seq = "\x1b[15~"
    else if (std.mem.eql(u8, val, "F6")) seq = "\x1b[17~"
    else if (std.mem.eql(u8, val, "F7")) seq = "\x1b[18~"
    else if (std.mem.eql(u8, val, "F8")) seq = "\x1b[19~"
    else if (std.mem.eql(u8, val, "F9")) seq = "\x1b[20~"
    else if (std.mem.eql(u8, val, "F10")) seq = "\x1b[21~"
    else if (std.mem.eql(u8, val, "F11")) seq = "\x1b[23~"
    else if (std.mem.eql(u8, val, "F12")) seq = "\x1b[24~";
    if (seq) |s| {
        writeAll(master, s);
        return;
    }
    if (val.len == 6 and std.mem.startsWith(u8, val, "Ctrl-")) {
        const ch = std.ascii.toUpper(val[5]);
        if (ch >= 'A' and ch <= 'Z') {
            var b = [_]u8{@intCast(ch - 'A' + 1)};
            writeAll(master, b[0..1]);
            return;
        }
    }
    if (val.len > 0) writeAll(master, val);
}

pub fn main() !void {
    _ = signal(SIGPIPE, 1);
    _ = signal(SIGTERM, @intFromPtr(&onTerm));
    const vt = zvt_new(@intCast(ROWS), @intCast(COLS)) orelse return;

    var master: c_int = -1;
    var slave: c_int = -1;
    var ws = Winsize{ .ws_row = @intCast(ROWS), .ws_col = @intCast(COLS), .ws_xpixel = 0, .ws_ypixel = 0 };
    if (openpty(&master, &slave, null, null, &ws) != 0) return;
    const pid = fork();
    if (pid == 0) {
        _ = close(master);
        _ = setsid();
        _ = ioctl(slave, TIOCSCTTY, @as(c_int, 0));
        _ = dup2(slave, 0);
        _ = dup2(slave, 1);
        _ = dup2(slave, 2);
        if (slave > 2) _ = close(slave);
        _ = chdir("/mnt/appdata");
        var argv = [_:null]?[*:0]const u8{ "sh", null };
        var envp = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin:/usr/bin:/usr/sbin", "HOME=/tmp", "TERM=xterm-256color", "LANG=C.UTF-8", "LC_CTYPE=C.UTF-8", null };
        _ = execve("/bin/busybox", &argv, &envp);
        _exit(127);
    }
    _ = close(slave);
    setNonBlock(master);
    setNonBlock(0);

    var stdin_buf: [8192]u8 = undefined;
    var stdin_len: usize = 0;
    var out_buf: [65536]u8 = undefined;
    var pty_buf: [4096]u8 = undefined;
    var idle: u32 = 0;

    var exited = false;
    while (!g_quit and !exited) {
        if (zvt_consume_dirty(vt) != 0 or idle < 2) {
            const n = render(vt, &out_buf);
            writeAll(1, out_buf[0..n]);
            writeAll(1, "\n");
            idle += 1;
        }
        var pfds = [_]PollFd{
            .{ .fd = 0, .events = POLLIN, .revents = 0 },
            .{ .fd = master, .events = POLLIN, .revents = 0 },
        };
        const pr = poll(&pfds, 2, 200);
        if (pr > 0) {
            if ((pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) != 0) {
                if (stdin_len >= stdin_buf.len) stdin_len = 0;
                const rn = read(0, stdin_buf[stdin_len..].ptr, stdin_buf.len - stdin_len);
                if (rn == 0) { exited = true; break; }
                if (rn > 0) stdin_len += @intCast(rn);
                while (std.mem.indexOfScalar(u8, stdin_buf[0..stdin_len], '\n')) |nl| {
                    var copy: [2048]u8 = undefined;
                    const ll = @min(nl, copy.len);
                    @memcpy(copy[0..ll], stdin_buf[0..ll]);
                    const rest = stdin_len - (nl + 1);
                    if (rest > 0) std.mem.copyForwards(u8, stdin_buf[0..rest], stdin_buf[nl + 1 .. stdin_len]);
                    stdin_len = rest;
                    if (std.mem.indexOf(u8, copy[0..ll], "\"event\":\"key\"") != null) {
                        var tb: [64]u8 = undefined;
                        var vb: [128]u8 = undefined;
                        const target = extractJsonString(copy[0..ll], "target", &tb);
                        const val = extractJsonString(copy[0..ll], "value", &vb);
                        if (std.mem.eql(u8, target, "term") and val.len > 0) sendKey(master, val);
                    }
                }
            }
            if ((pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) != 0) {
                var total: usize = 0;
                var any = false;
                while (total < 65536) {
                    const rn = read(master, &pty_buf, pty_buf.len);
                    if (rn > 0) {
                        zvt_write(vt, &pty_buf, @intCast(rn));
                        total += @intCast(rn);
                        any = true;
                    } else if (rn == 0) {
                        exited = true;
                        break;
                    } else {
                        if ((pfds[1].revents & (POLLHUP | POLLERR)) != 0) exited = true;
                        break;
                    }
                }
                if (any) idle = 0;
                if (exited) break;
            }
        }
    }
    var st: c_int = 0;
    _ = kill(-pid, SIGKILL);
    _ = kill(pid, SIGKILL);
    _ = waitpid(pid, &st, 0);
    zvt_free(vt);
}
