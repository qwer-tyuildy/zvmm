// zvmmctl: control client for zvmm-vmm.
// Works over either the host Unix control socket (--run-dir) or a guest
// virtio-serial port (--port /dev/virtio-ports/zvmmctl).
// Deliberately self-contained (libc only) so it can be built as a static
// musl binary and copied into the admin VM.
//
// Usage: zvmmctl [--run-dir DIR | --port PATH] [--timeout-ms N]
//                <list|start NAME|stop NAME|reset NAME|focus NAME|reload|shutdown|ping|watch>
const std = @import("std");

extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn open(path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn socket(domain: c_int, socket_type: c_int, protocol: c_int) c_int;
extern "c" fn connect(sockfd: c_int, addr: *const SockaddrUn, addrlen: c_uint) c_int;
extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
extern "c" fn usleep(usec: c_uint) c_int;
extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;

const O_RDWR: c_int = 2;
const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const POLLIN: c_short = 1;
const CLOCK_MONOTONIC: c_int = 1;

const SockaddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

const PollFd = extern struct {
    fd: c_int,
    events: c_short,
    revents: c_short,
};

const Timespec = extern struct {
    sec: i64,
    nsec: i64,
};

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

fn out(data: []const u8) void {
    _ = writeAll(1, data);
}

fn errOut(data: []const u8) void {
    _ = writeAll(2, data);
}

fn sendLine(fd: c_int, data: []const u8) bool {
    var buf: [1024]u8 = undefined;
    if (data.len + 1 > buf.len) return false;
    @memcpy(buf[0..data.len], data);
    buf[data.len] = '\n';
    return writeAll(fd, buf[0 .. data.len + 1]);
}

fn connectUnix(ally: std.mem.Allocator, path: []const u8, timeout_ms: i64) c_int {
    if (path.len >= 108) return -1;
    var addr: SockaddrUn = std.mem.zeroes(SockaddrUn);
    addr.family = AF_UNIX;
    @memcpy(addr.path[0..path.len], path);
    const deadline = nowMs() + timeout_ms;
    while (true) {
        const fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        if (connect(fd, &addr, @sizeOf(SockaddrUn)) == 0) return fd;
        _ = close(fd);
        if (nowMs() >= deadline) return -1;
        _ = usleep(20000);
    }
    _ = ally;
}

const LineReader = struct {
    fd: c_int,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    line: [2048]u8 = undefined,

    fn readLine(self: *LineReader, timeout_ms: i32) ?[]const u8 {
        const deadline: i64 = if (timeout_ms < 0) std.math.maxInt(i64) else nowMs() + timeout_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buf[0..self.len], '\n')) |nl| {
                var l = self.buf[0..nl];
                if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
                const copy_len = @min(l.len, self.line.len);
                @memcpy(self.line[0..copy_len], l[0..copy_len]);
                const rest = self.len - (nl + 1);
                if (rest > 0) std.mem.copyForwards(u8, self.buf[0..rest], self.buf[nl + 1 .. self.len]);
                self.len = rest;
                return self.line[0..copy_len];
            }
            if (self.len >= self.buf.len) self.len = 0;
            var remain: i32 = -1;
            if (timeout_ms >= 0) {
                const r = deadline - nowMs();
                if (r <= 0) return null;
                remain = @intCast(@min(r, std.math.maxInt(i32)));
            }
            var pfd: PollFd = .{ .fd = self.fd, .events = POLLIN, .revents = 0 };
            const pr = poll(@ptrCast(&pfd), 1, remain);
            if (pr == 0) return null;
            if (pr < 0) continue; // EINTR
            const n = read(self.fd, @ptrCast(&self.buf[self.len]), self.buf.len - self.len);
            if (n <= 0) return null;
            self.len += @intCast(n);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var run_dir: []const u8 = "/tmp/zvmm";
    var port_path: ?[:0]const u8 = null;
    var timeout_ms: i32 = 5000;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--run-dir") and i + 1 < args.len) {
            i += 1;
            run_dir = args[i];
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            port_path = try arena.dupeSentinel(u8, args[i], 0);
        } else if (std.mem.eql(u8, a, "--timeout-ms") and i + 1 < args.len) {
            i += 1;
            timeout_ms = try std.fmt.parseInt(i32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            out("usage: zvmmctl [--run-dir DIR | --port PATH] [--timeout-ms N] <list|start NAME|stop NAME|reset NAME|focus NAME|reload|shutdown|ping|watch>\n");
            return;
        } else {
            break;
        }
    }
    if (i >= args.len) {
        errOut("usage: zvmmctl [--run-dir DIR | --port PATH] [--timeout-ms N] <list|start NAME|stop NAME|reset NAME|focus NAME|reload|shutdown|ping|watch>\n");
        std.process.exit(2);
    }

    var fd: c_int = -1;
    if (port_path) |pz| {
        fd = open(pz.ptr, O_RDWR);
        if (fd < 0) {
            errOut("zvmmctl: cannot open control port\n");
            std.process.exit(1);
        }
    } else {
        const sock_path = try std.fmt.allocPrint(arena, "{s}/zvmm-vmm.sock", .{run_dir});
        fd = connectUnix(arena, sock_path, 2000);
        if (fd < 0) {
            errOut("zvmmctl: cannot connect to zvmm-vmm control socket\n");
            std.process.exit(1);
        }
    }

    var cmd_buf: [512]u8 = undefined;
    var cmd_len: usize = 0;
    {
        var j = i;
        while (j < args.len) : (j += 1) {
            const a = args[j];
            if (cmd_len + a.len + 2 > cmd_buf.len) break;
            @memcpy(cmd_buf[cmd_len..][0..a.len], a);
            cmd_len += a.len;
            if (j + 1 < args.len) {
                cmd_buf[cmd_len] = ' ';
                cmd_len += 1;
            }
        }
    }
    const cmd = cmd_buf[0..cmd_len];
    const is_watch = std.mem.eql(u8, cmd, "watch");
    const is_list = std.mem.eql(u8, cmd, "list");

    if (is_watch) {
        if (!sendLine(fd, "subscribe")) {
            errOut("zvmmctl: write failed\n");
            std.process.exit(1);
        }
        var lr = LineReader{ .fd = fd };
        while (lr.readLine(-1)) |ln| {
            out(ln);
            out("\n");
        }
        _ = close(fd);
        return;
    }

    if (!sendLine(fd, cmd)) {
        errOut("zvmmctl: write failed\n");
        std.process.exit(1);
    }

    var lr = LineReader{ .fd = fd };
    var exit_code: u8 = 0;
    var got_reply = false;
    while (lr.readLine(timeout_ms)) |ln| {
        if (std.mem.startsWith(u8, ln, "event ")) {
            out(ln);
            out("\n");
            continue;
        }
        if (is_list) {
            if (std.mem.eql(u8, ln, "end")) {
                got_reply = true;
                break;
            }
            if (std.mem.startsWith(u8, ln, "err ")) exit_code = 1;
            out(ln);
            out("\n");
            continue;
        }
        out(ln);
        out("\n");
        exit_code = if (std.mem.startsWith(u8, ln, "ok")) 0 else 1;
        got_reply = true;
        break;
    }
    if (!got_reply and is_list) {
        errOut("zvmmctl: timeout waiting for list\n");
        exit_code = 1;
    }
    _ = close(fd);
    std.process.exit(exit_code);
}
