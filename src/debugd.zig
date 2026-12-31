// zvmm-debugd: tiny HTTP debug server for appliance testing on port 1234.
// Endpoints:
//   GET  /ping                         -> "ok\n"
//   POST /exec[?timeout=SEC]  body=sh  -> {"exit":N,"timeout":bool,"output":"..."}
//   GET  /file/<abs-path>              -> raw file download
//   PUT  /file/<abs-path>[?mode=0755]  -> upload (body bytes), JSON result
//   POST /file/<abs-path>[?mode=0755]  -> same as PUT
// Static musl binary (libc only), no auth by design for isolated test LAN.
const std = @import("std");


extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn socket(domain: c_int, socket_type: c_int, protocol: c_int) c_int;
extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: c_uint) c_int;
extern "c" fn bind(fd: c_int, addr: *const SockaddrIn, addrlen: c_uint) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, addrlen: ?*anyopaque) c_int;
extern "c" fn fork() c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(stream: *anyopaque) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, n: usize, stream: *anyopaque) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, n: usize, stream: *anyopaque) usize;
extern "c" fn fseek(stream: *anyopaque, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *anyopaque) c_long;
extern "c" fn open(path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

const SEEK_SET: c_int = 0;
const SEEK_END: c_int = 2;
const O_RDONLY: c_int = 0;

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};
const PollFd = extern struct {
    fd: c_int,
    events: c_short,
    revents: c_short,
};
const Timespec = extern struct { sec: i64, nsec: i64 };

const POLLIN: c_short = 1;
const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = 1;
const SO_REUSEADDR: c_int = 2;
const SIGPIPE: c_int = 13;
const SIGKILL: c_int = 9;
const SIGTERM: c_int = 15;
const CLOCK_MONOTONIC: c_int = 1;
const MAX_BODY: usize = 512 * 1024 * 1024;
const MAX_OUTPUT: usize = 2 * 1024 * 1024;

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

fn cstr(ally: std.mem.Allocator, s: []const u8) ?[:0]u8 {
    return ally.dupeSentinel(u8, s, 0) catch null;
}

fn sendResponse(fd: c_int, status: []const u8, ctype: []const u8, body: []const u8) void {
    var hdr: [512]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, ctype, body.len }) catch return;
    _ = writeAll(fd, h);
    _ = writeAll(fd, body);
}

fn sendJson(fd: c_int, status: []const u8, body: []const u8) void {
    sendResponse(fd, status, "application/json", body);
}

fn percentDecode(ally: std.mem.Allocator, s: []const u8) ?[]u8 {
    var out = ally.alloc(u8, s.len) catch return null;
    var i: usize = 0;
    var o: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = hexVal(s[i + 1]) orelse return null;
            const lo = hexVal(s[i + 2]) orelse return null;
            out[o] = (hi << 4) | lo;
            i += 3;
        } else {
            out[o] = s[i];
            i += 1;
        }
        if (out[o] == 0 or out[o] == '\r' or out[o] == '\n') return null;
        o += 1;
    }
    return out[0..o];
}

fn hexVal(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
}

fn mkdirP(ally: std.mem.Allocator, path: []const u8) bool {
    const buf = ally.allocSentinel(u8, path.len, 0) catch return false;
    @memcpy(buf[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = if (i < path.len) buf[i] else 0;
            if (i < path.len) buf[i] = 0;
            _ = mkdir(buf.ptr, 0o755);
            if (i < path.len) buf[i] = saved;
        }
    }
    return true;
}

fn dirnameOf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |pos| {
        if (pos == 0) return "/";
        return path[0..pos];
    }
    return "/";
}

const Buf = struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
    cap: usize = 0,

    fn append(self: *Buf, data: []const u8) bool {
        const need = self.len + data.len;
        if (need > self.cap) {
            var ncap = if (self.cap == 0) 4096 else self.cap * 2;
            while (ncap < need) ncap *= 2;
            const p = realloc(self.ptr, ncap) orelse return false;
            self.ptr = @ptrCast(p);
            self.cap = ncap;
        }
        const dst: [*]u8 = self.ptr.?;
        @memcpy(dst[self.len .. self.len + data.len], data);
        self.len += data.len;
        return true;
    }

    fn appendByte(self: *Buf, b: u8) bool {
        return self.append(&[_]u8{b});
    }

    fn slice(self: *const Buf) []const u8 {
        if (self.ptr) |p| return p[0..self.len];
        return &.{};
    }

    fn deinit(self: *Buf) void {
        if (self.ptr) |p| free(@ptrCast(p));
        self.ptr = null;
        self.len = 0;
        self.cap = 0;
    }
};

fn jsonEscape(out: *Buf, s: []const u8) bool {
    for (s) |ch| {
        switch (ch) {
            '"' => if (!out.append("\\\"")) return false,
            '\\' => if (!out.append("\\\\")) return false,
            '\n' => if (!out.append("\\n")) return false,
            '\r' => if (!out.append("\\r")) return false,
            '\t' => if (!out.append("\\t")) return false,
            else => {
                if (ch < 0x20) {
                    var tmp: [8]u8 = undefined;
                    const e = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{ch}) catch return false;
                    if (!out.append(e)) return false;
                } else {
                    if (!out.appendByte(ch)) return false;
                }
            },
        }
    }
    return true;
}

fn runExec(ally: std.mem.Allocator, cmd: []const u8, timeout_ms: i32) Buf {
    var out = Buf{};
    const cmd_z = cstr(ally, cmd) orelse return out;
    var fds: [2]c_int = .{ -1, -1 };
    if (pipe(&fds) != 0) return out;
    const pid = fork();
    if (pid < 0) {
        _ = close(fds[0]);
        _ = close(fds[1]);
        return out;
    }
    if (pid == 0) {
        _ = setpgid(0, 0);
        _ = close(fds[0]);
        _ = dup2(fds[1], 1);
        _ = dup2(fds[1], 2);
        const dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) _ = dup2(dn, 0);
        _ = close(fds[1]);
        if (dn >= 0) _ = close(dn);
        _ = chdir("/");
        var argv = [_:null]?[*:0]const u8{
            "busybox", "sh", "-c", cmd_z.ptr, null,
        };
        var envp = [_:null]?[*:0]const u8{
            "PATH=/bin:/sbin:/usr/bin:/usr/sbin",
            "HOME=/root",
            "TERM=linux",
            null,
        };
        var cfd: c_int = 3;
        while (cfd < 1024) : (cfd += 1) _ = close(cfd);
        _ = execve("/bin/busybox", @ptrCast(&argv), @ptrCast(&envp));
        _exit(127);
    }
    _ = close(fds[1]);
    const deadline = nowMs() + timeout_ms;
    var tmp: [8192]u8 = undefined;
    var timed_out = false;
    var truncated = false;
    while (true) {
        const remain = deadline - nowMs();
        if (remain <= 0) {
            timed_out = true;
            _ = kill(-pid, SIGKILL);
            _ = kill(pid, SIGKILL);
            break;
        }
        var pfd: PollFd = .{ .fd = fds[0], .events = POLLIN, .revents = 0 };
        const pr = poll(@ptrCast(&pfd), 1, @intCast(@min(remain, 1000)));
        if (pr == 0) continue;
        if (pr < 0) continue;
        const n = read(fds[0], &tmp, tmp.len);
        if (n <= 0) break;
        const chunk = tmp[0..@intCast(n)];
        if (out.len + chunk.len > MAX_OUTPUT) {
            const room = if (out.len < MAX_OUTPUT) MAX_OUTPUT - out.len else 0;
            if (room > 0) _ = out.append(chunk[0..room]);
            truncated = true;
            _ = kill(-pid, SIGKILL);
            _ = kill(pid, SIGKILL);
            break;
        }
        if (!out.append(chunk)) break;
    }
    _ = close(fds[0]);
    var status: c_int = 0;
    _ = waitpid(pid, &status, 0);
    // Clean up any background children still in the command process group.
    _ = kill(-pid, SIGKILL);
    var exit_code: i32 = -1;
    if ((status & 0x7f) == 0) {
        exit_code = (status >> 8) & 0xff;
    } else {
        exit_code = 128 + (status & 0x7f);
    }
    if (timed_out) exit_code = 124;
    // wrap into JSON
    var js = Buf{};
    _ = js.append("{\"exit\":");
    var num: [32]u8 = undefined;
    _ = js.append(std.fmt.bufPrint(&num, "{d}", .{exit_code}) catch "-1");
    _ = js.append(",\"timeout\":");
    _ = js.append(if (timed_out) "true" else "false");
    _ = js.append(",\"truncated\":");
    _ = js.append(if (truncated) "true" else "false");
    _ = js.append(",\"output\":\"");
    _ = jsonEscape(&js, out.slice());
    _ = js.append("\"}\n");
    out.deinit();
    return js;
}

fn getQueryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], key)) return kv[eq + 1 ..];
    }
    return null;
}

fn handleClient(ally: std.mem.Allocator, fd: c_int, port: u16) void {
    _ = port;
    var hdr_buf: [16384]u8 = undefined;
    var hlen: usize = 0;
    var header_end: ?usize = null;
    while (hlen < hdr_buf.len) {
        const n = read(fd, hdr_buf[hlen..].ptr, hdr_buf.len - hlen);
        if (n <= 0) return;
        hlen += @intCast(n);
        if (std.mem.indexOf(u8, hdr_buf[0..hlen], "\r\n\r\n")) |pos| {
            header_end = pos;
            break;
        }
    }
    const hend = header_end orelse return;
    const head = hdr_buf[0..hend];
    const body_start = hend + 4;
    const first_line_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const req_line = head[0..first_line_end];
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return;
    const target = parts.next() orelse return;

    // Content-Length header
    var content_len: usize = 0;
    var hit = std.mem.splitSequence(u8, head, "\r\n");
    while (hit.next()) |line| {
        if (line.len > 15 and std.ascii.eqlIgnoreCase(line[0..15], "content-length:")) {
            const val = std.mem.trim(u8, line[15..], " \t");
            content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }
    if (content_len > MAX_BODY) {
        sendJson(fd, "413 Payload Too Large", "{\"error\":\"body too large\"}\n");
        return;
    }
    // Handle Expect: 100-continue (curl sends this for large PUT bodies).
    var expects_continue = false;
    var hit2 = std.mem.splitSequence(u8, head, "\r\n");
    while (hit2.next()) |line| {
        if (line.len >= 20 and std.ascii.eqlIgnoreCase(line[0..20], "expect: 100-continue")) expects_continue = true;
    }
    if (expects_continue) _ = writeAll(fd, "HTTP/1.1 100 Continue\r\n\r\n");

    // Read body: header buffer may already contain a prefix of it.
    var body: []u8 = &.{};
    var body_owned = false;
    const already = hlen - body_start;
    if (content_len > 0) {
        const mem = malloc(content_len) orelse {
            sendJson(fd, "500 Internal Server Error", "{\"error\":\"oom\"}\n");
            return;
        };
        const dst: [*]u8 = @ptrCast(mem);
        body = dst[0..content_len];
        body_owned = true;
        const pre = @min(already, content_len);
        if (pre > 0) @memcpy(body[0..pre], hdr_buf[body_start .. body_start + pre]);
        var got: usize = pre;
        while (got < content_len) {
            const n = read(fd, body[got..].ptr, content_len - got);
            if (n <= 0) break;
            got += @intCast(n);
        }
        body = body[0..got];
    }
    defer if (body_owned) free(@ptrCast(body.ptr));

    // split path/query
    const qpos = std.mem.indexOfScalar(u8, target, '?');
    const raw_path = if (qpos) |p| target[0..p] else target;
    const query = if (qpos) |p| target[p + 1 ..] else "";
    const path = percentDecode(ally, raw_path) orelse {
        sendJson(fd, "400 Bad Request", "{\"error\":\"bad path\"}\n");
        return;
    };

    if (std.mem.eql(u8, path, "/ping") or std.mem.eql(u8, path, "/")) {
        sendResponse(fd, "200 OK", "text/plain", "ok\n");
        return;
    }

    if (std.mem.eql(u8, path, "/exec")) {
        if (!std.mem.eql(u8, method, "POST")) {
            sendJson(fd, "405 Method Not Allowed", "{\"error\":\"use POST /exec\"}\n");
            return;
        }
        var timeout_ms: i32 = 30000;
        if (getQueryParam(query, "timeout")) |tv| {
            const sec = std.fmt.parseInt(i32, tv, 10) catch 30;
            const clamped: i32 = @min(@max(sec, 1), 300);
            timeout_ms = clamped * 1000;
        }
        var out = runExec(ally, body, timeout_ms);
        defer out.deinit();
        sendJson(fd, "200 OK", out.slice());
        return;
    }

    if (std.mem.startsWith(u8, path, "/file/")) {
        const rest = path["/file/".len..];
        const file_path = std.fmt.allocPrintSentinel(ally, "/{s}", .{rest}, 0) catch {
            sendJson(fd, "500 Internal Server Error", "{\"error\":\"oom\"}\n");
            return;
        };
        if (std.mem.eql(u8, method, "GET")) {
            const stream = fopen(file_path.ptr, "rb") orelse {
                sendJson(fd, "404 Not Found", "{\"error\":\"not found\"}\n");
                return;
            };
            _ = fseek(stream, 0, SEEK_END);
            const size_i = ftell(stream);
            if (size_i < 0) {
                _ = fclose(stream);
                sendJson(fd, "500 Internal Server Error", "{\"error\":\"size\"}\n");
                return;
            }
            _ = fseek(stream, 0, SEEK_SET);
            const size: usize = @intCast(size_i);
            var hdr: [256]u8 = undefined;
            const hs = std.fmt.bufPrint(&hdr, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{size}) catch "";
            _ = writeAll(fd, hs);
            var chunk: [65536]u8 = undefined;
            var sent: usize = 0;
            while (sent < size) {
                const want = @min(chunk.len, size - sent);
                const n = fread(&chunk, 1, want, stream);
                if (n == 0) break;
                if (!writeAll(fd, chunk[0..n])) break;
                sent += n;
            }
            _ = fclose(stream);
            return;
        }
        if (std.mem.eql(u8, method, "PUT") or std.mem.eql(u8, method, "POST")) {
            _ = mkdirP(ally, dirnameOf(file_path));
            const stream = fopen(file_path.ptr, "wb") orelse {
                sendJson(fd, "500 Internal Server Error", "{\"error\":\"cannot open for write\"}\n");
                return;
            };
            const n = fwrite(body.ptr, 1, body.len, stream);
            _ = fclose(stream);
            var mode: c_uint = 0o644;
            if (getQueryParam(query, "mode")) |mv| {
                mode = std.fmt.parseInt(c_uint, mv, 8) catch 0o644;
            }
            _ = chmod(file_path.ptr, mode);
            var resp: [512]u8 = undefined;
            const rs = std.fmt.bufPrint(&resp, "{{\"ok\":true,\"path\":\"{s}\",\"size\":{d}}}\n", .{ file_path, n }) catch "{\"ok\":true}\n";
            sendJson(fd, "200 OK", rs);
            return;
        }
        sendJson(fd, "405 Method Not Allowed", "{\"error\":\"use GET/PUT /file/<abs-path>\"}\n");
        return;
    }

    sendJson(fd, "404 Not Found", "{\"error\":\"unknown path\"}\n");
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var port: u16 = 1234;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = try std.fmt.parseInt(u16, args[i], 10);
        }
    }
    _ = signal(SIGPIPE, 1);
    const sfd = socket(AF_INET, SOCK_STREAM, 0);
    if (sfd < 0) {
        std.debug.print("zvmm-debugd: socket failed\n", .{});
        return error.SocketFailed;
    }
    var one: c_int = 1;
    _ = setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, @ptrCast(&one), @sizeOf(c_int));
    _ = fcntl(sfd, 2, @as(c_int, 1)); // F_SETFD / FD_CLOEXEC
    var addr = SockaddrIn{
        .family = AF_INET,
        .port = @byteSwap(port),
        .addr = 0,
        .zero = @splat(0),
    };
    if (bind(sfd, &addr, @sizeOf(SockaddrIn)) != 0) {
        std.debug.print("zvmm-debugd: bind port {d} failed\n", .{port});
        return error.BindFailed;
    }
    if (listen(sfd, 16) != 0) {
        std.debug.print("zvmm-debugd: listen failed\n", .{});
        return error.ListenFailed;
    }
    std.debug.print("zvmm-debugd: listening on 0.0.0.0:{d}\n", .{port});
    while (true) {
        const cfd = accept(sfd, null, null);
        if (cfd < 0) continue;
        var arena_inst = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const al = arena_inst.allocator();
        handleClient(al, cfd, port);
        arena_inst.deinit();
        _ = close(cfd);
    }
}
