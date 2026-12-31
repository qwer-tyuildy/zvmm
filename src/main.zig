const std = @import("std");
const c = @import("c");
const keymap = @import("keymap.zig");
const font = @import("font.zig");

const Options = struct {
    run_dir: []const u8 = "/tmp/zvmm",
    vms: u32 = 9,
    duration_ms: i64 = 6000,
    drm_path: ?[]const u8 = null,
    res_w: u32 = 0,
    res_h: u32 = 0,
    no_gpu: bool = false,
    font_path: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    tick_ms: u32 = 8,
    // legacy single-snapshot args (--ppm/--ppm-ms)
    ppm_path: ?[]const u8 = null,
    ppm_ms: i64 = 3500,
    // snapshots: --snapshot <ms>:<path> (repeatable)
    snapshots: [8]SnapshotOpt = @splat(.{ .ms = 0, .path = "" }),
    snapshot_count: usize = 0,
    // input
    inputs: [16][]const u8 = @splat(""),
    input_count: usize = 0,
    host_key: u32 = 97, // KEY_RIGHTCTRL
    autodetect: bool = false,
    autodetect_forced: bool = false,
    host_key_set: bool = false,
};

const SnapshotOpt = struct { ms: i64, path: []const u8 };
const Snapshot = struct { ms: i64, path_z: [*:0]const u8, done: bool = false };

const VmmState = enum { unknown, stopped, starting, running, stopping, crashed };

fn stateFromStr(s: []const u8) VmmState {
    if (std.mem.eql(u8, s, "stopped")) return .stopped;
    if (std.mem.eql(u8, s, "starting")) return .starting;
    if (std.mem.eql(u8, s, "running")) return .running;
    if (std.mem.eql(u8, s, "stopping")) return .stopping;
    if (std.mem.eql(u8, s, "crashed")) return .crashed;
    return .unknown;
}

fn stateLabel(st: VmmState) []const u8 {
    return switch (st) {
        .unknown => "未知",
        .stopped => "已停止",
        .starting => "启动中",
        .running => "运行中",
        .stopping => "停止中",
        .crashed => "已崩溃",
    };
}

fn stateName(st: VmmState) []const u8 {
    return switch (st) {
        .unknown => "unknown",
        .stopped => "stopped",
        .starting => "starting",
        .running => "running",
        .stopping => "stopping",
        .crashed => "crashed",
    };
}

const Slot = struct {
    index: u32 = 0,
    name: ?[]const u8 = null,
    state: VmmState = .unknown,
    bus_path: ?[]const u8 = null,
    display: ?*c.ZDisplay = null,
    pixels: ?[*]u8 = null,
    cap: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    fmt: u32 = 0,
    has_frame: bool = false,
    dirty: bool = false,
    scanout_count: u32 = 0,
    update_count: u32 = 0,
    last_connect_try_ms: i64 = 0,
    gpu_tex: c_int = 0,
    gpu_tex_w: u32 = 0,
    gpu_tex_h: u32 = 0,
    gpu_dirty: bool = false,
    // union of guest-side dirty region since the last GPU texture upload
    dirty_x0: u32 = 0,
    dirty_y0: u32 = 0,
    dirty_x1: u32 = 0,
    dirty_y1: u32 = 0,
    full_upload: bool = false,
    // guest hardware cursor (QEMU dbus CursorDefine / MouseSet): guests using a
    // cursor plane keep it out of the scanout, so the UI must draw it itself.
    cursor_w: u32 = 0,
    cursor_h: u32 = 0,
    cursor_hx: i32 = 0,
    cursor_hy: i32 = 0,
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    cursor_on: bool = false,
    cursor_defined: bool = false,
    // Guest uses a composited software cursor in its framebuffer (old
    // VioGpuDod fallback).  Its QEMU cursor plane is redundant; suppress it
    // even if the driver later emits a non-(0,0) MouseSet while changing
    // pointer shapes (e.g. Windows busy cursor during USB hotplug).
    cursor_soft: bool = false,
    cursor_park_seen: bool = false,
    overlay_cursor: bool = false,
    last_upd_ms: i64 = 0,
    prev_upd_ms: i64 = 0,
    cursor_upload: bool = false,
    cursor_data: ?[*]u8 = null,
    cursor_tex: c_int = 0,
    cursor_tex_w: u32 = 0,
    cursor_tex_h: u32 = 0,
    cursor_events: u32 = 0,
    // guest cursor moved/changed since the last frame; only forces a redraw
    // while that cursor is actually on screen (avoids redraws for background VMs)
    cursor_moved: bool = false,
    // GL scanout imported as a GPU texture (zero-copy); pixels/gpu_tex unused
    dmabuf: bool = false,
    dmabuf_tex: c_int = 0,
    dmabuf_flip_y: bool = false,
    flip_x: bool = false,
    flip_y: bool = false,
    // cached VM metadata / monitoring
    mem_mb: u32 = 0,
    vcpus: u32 = 0,
    os_label: [24]u8 = @splat(0),
    os_len: usize = 0,
    disk_if: [12]u8 = @splat(0),
    disk_if_len: usize = 0,
    net_mode: [8]u8 = @splat(0),
    net_mode_len: usize = 0,
    guest_ip: [24]u8 = @splat(0),
    guest_ip_len: usize = 0,
    mon_pid: i32 = 0,
    mon_cpu_prev: u64 = 0,
    mon_rd_prev: u64 = 0,
    mon_wr_prev: u64 = 0,
    mon_ms_prev: i64 = 0,
    mon_cpu_pct: u32 = 0,
    mon_rss_kb: u64 = 0,
    mon_io_kbps: u32 = 0,
    mon_hist: [16]u8 = @splat(0),
    mon_hist_len: u8 = 0,
    mon_hist_pos: u8 = 0,
};

const EventEntry = struct { text: [96]u8 = @splat(0), len: usize = 0, level: u8 = 0 };

/// set in main(); display callbacks only receive the Slot pointer
var g_app: ?*App = null;

const CURSOR_MAX: u32 = 64;
const CURSOR_BYTES: usize = CURSOR_MAX * CURSOR_MAX * 4;

const ListEntry = struct {
    name: []const u8,
    state: VmmState,
    grid: bool,
    role_admin: bool,
    bus: []const u8,
    flip_x: bool = false,
    flip_y: bool = false,
    mem_mb: u32 = 0,
};

const Drm = struct {
    fd: c_int,
    crtc_id: u32,
    conn_id: u32,
    width: u32,
    height: u32,
    fb: [2]u32 = .{ 0, 0 },
    handle: [2]u32 = .{ 0, 0 },
    pitch: [2]u32 = .{ 0, 0 },
    map: [2]?[*]u8 = .{ null, null },
    map_size: [2]usize = .{ 0, 0 },
    front: u1 = 0,
    flip_done: bool = false,
    mode: c.drmModeModeInfo,
    flip_err_logged: bool = false,
    flip_timeouts: u32 = 0,
    flips: u64 = 0,
};

const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

const GRID_COLS: u32 = 3;
const GRID_ROWS: u32 = 3;
const GRID_SLOTS: usize = 9;

const PluginButtonInfo = struct {
    id: [40]u8 = @splat(0),
    id_len: usize = 0,
    label: [96]u8 = @splat(0),
    label_len: usize = 0,
    style: [16]u8 = @splat(0),
    style_len: usize = 0,
};

const PluginInfo = struct {
    id: [40]u8 = @splat(0),
    id_len: usize = 0,
    name: [96]u8 = @splat(0),
    name_len: usize = 0,
    version: [24]u8 = @splat(0),
    version_len: usize = 0,
    status: [16]u8 = @splat(0),
    status_len: usize = 0,
    category: [32]u8 = @splat(0),
    category_len: usize = 0,
    icon: [24]u8 = @splat(0),
    icon_len: usize = 0,
    desc: [200]u8 = @splat(0),
    desc_len: usize = 0,
    err: [160]u8 = @splat(0),
    err_len: usize = 0,
    buttons: [6]PluginButtonInfo = @splat(PluginButtonInfo{}),
    button_count: usize = 0,
    ui_enabled: bool = false,
    ui_title: [80]u8 = @splat(0),
    ui_title_len: usize = 0,
    ui_width: u32 = 760,
    ui_height: u32 = 540,
    entry: [80]u8 = @splat(0),
    entry_len: usize = 0,
};

const PluginReq = enum { none, list, run, reload, manage };
const PluginUiHit = struct {
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    kind: u8 = 0, // 1=button 2=input 3=checkbox 4=list item
    id: [48]u8 = @splat(0),
    id_len: usize = 0,
    val: [160]u8 = @splat(0),
    val_len: usize = 0,
    bool_val: bool = false,
};

const App = struct {
    arena: std.mem.Allocator,
    opts: Options,
    vms: []Slot,
    count: usize = 0,
    vmm_fd: c_int = -1,
    vmm_buf: [8192]u8 = undefined,
    vmm_len: usize = 0,
    vmm_last_try_ms: i64 = 0,
    list_entries: [32]ListEntry = undefined,
    list_entry_count: usize = 0,
    canvas: []u8 = &.{},
    cw: u32 = 0,
    ch: u32 = 0,
    drm: ?*Drm = null,
    start_ms: i64 = 0,
    last_log_ms: i64 = 0,
    last_scan_ms: i64 = 0,
    frames: u64 = 0,
    snapshots: []Snapshot = &.{},
    // demand-driven redraw: only composite/present when something changed
    need_redraw: bool = true,
    // pending reboot/power-off waiting for the VMM to stop all guests
    power_pending: bool = false,
    power_reboot: bool = true,
    power_deadline_ms: i64 = 0,
    last_draw_ms: i64 = 0,
    stat_draw_ms: u64 = 0,
    stat_pres_ms: u64 = 0,
    stat_draw_max_ms: u64 = 0,
    stat_pres_max_ms: u64 = 0,
    stat_drawn: u32 = 0,
    proc_prev_cpu: u64 = 0,
    proc_prev_ms: i64 = 0,
    proc_cpu_pct: u32 = 0,
    // layout / focus
    layout_focus: bool = false,
    focused: usize = 0,
    // pointer state (canvas pixels)
    ptr_x: i32 = 0,
    ptr_y: i32 = 0,
    fs_saved_x: i32 = 0,
    fs_saved_y: i32 = 0,
    rel_dx: i32 = 0,
    rel_dy: i32 = 0,
    wheel: i32 = 0,
    // input
    host_down: bool = false,
    consumed: [0x300]bool = @splat(false),
    button_owner: [8]?usize = @splat(null),
    in_fds: [16]c_int = @splat(-1),
    in_paths: [16]?[]const u8 = @splat(null),
    in_count: usize = 0,
    key_log_count: u32 = 0,
    input_mon: bool = false,
    cur_input_path: []const u8 = "",
    mon_count: u32 = 0,
    cur_input_kind: u8 = 0,
    in_kinds: [16]u8 = @splat(0),
    guest_abs_pending: bool = false,
    guest_abs_last_ms: i64 = 0,
    // UI chrome: sidebar system info + context menu + double-click
    sys_last_ms: i64 = 0,
    sys_prev_cpu_total: u64 = 0,
    sys_prev_cpu_idle: u64 = 0,
    sys_cpu_pct: u32 = 0,
    sys_uptime_s: u64 = 0,
    sys_mem_total_kb: u64 = 0,
    sys_mem_avail_kb: u64 = 0,
    sys_disk_total_kb: u64 = 0,
    sys_disk_avail_kb: u64 = 0,
    up2k_running: bool = false,
    debugd_running: bool = false,
    events: [6]EventEntry = undefined,
    event_head: usize = 0,
    event_count: usize = 0,
    sys_load1: [16]u8 = @splat(0),
    sys_load1_len: usize = 0,
    sys_hostname: [64]u8 = @splat(0),
    sys_hostname_len: usize = 0,
    sys_version: [32]u8 = @splat(0),
    sys_version_len: usize = 0,
    sys_slot: [8]u8 = @splat(0),
    sys_slot_len: usize = 0,
    menu_open: bool = false,
    menu_vm: usize = 0,
    menu_x: i32 = 0,
    menu_y: i32 = 0,
    last_click_ms: i64 = 0,
    last_click_tile: ?usize = null,
    gpu: bool = false,
    gpu_font_tex: c_int = 0,
    // admin dialogs / config editing
    modal: ModalKind = .none,
    modal_target: ?usize = null,
    modal_fields: [MAX_MODAL_FIELDS]ModalField = undefined,
    modal_field_count: usize = 0,
    modal_focus: usize = 0,
    modal_page: u8 = 0,
    modal_error: [160]u8 = @splat(0),
    modal_error_len: usize = 0,
    shift_down: bool = false,
    ctrl_down: bool = false,
    config_path: ?[]const u8 = null,
    status: [128]u8 = @splat(0),
    status_len: usize = 0,
    status_until_ms: i64 = 0,
    pending_del_disk: [256]u8 = @splat(0),
    pending_del_disk_len: usize = 0,
    pending_del_iso: [256]u8 = @splat(0),
    pending_del_iso_len: usize = 0,
    pending_del_at_ms: i64 = 0,
    net_info: [8192]u8 = @splat(0),
    net_info_len: usize = 0,
    net_tab: u8 = 0,
    net_tab_buf: [8192]u8 = @splat(0),
    net_tab_len: usize = 0,
    term_out: [8192]u8 = @splat(0),
    term_out_len: usize = 0,
    term_in: [256]u8 = @splat(0),
    term_in_len: usize = 0,
    file_cwd: [256]u8 = @splat(0),
    file_cwd_len: usize = 0,
    file_entries: [120]FileEntry = undefined,
    file_count: usize = 0,
    file_sel: usize = 0,
    file_scroll: usize = 0,
    file_return: ModalKind = .none,
    file_field: usize = 0,
    file_return_count: usize = 0,
    file_return_focus: usize = 0,
    // file manager: clipboard, prompt, editor, usb
    clip_path: [256]u8 = @splat(0),
    clip_path_len: usize = 0,
    clip_is_cut: bool = false,
    prompt_action: PromptAction = .none,
    prompt_title: [64]u8 = @splat(0),
    prompt_title_len: usize = 0,
    prompt_target: [256]u8 = @splat(0),
    prompt_target_len: usize = 0,
    edit_path: [256]u8 = @splat(0),
    edit_path_len: usize = 0,
    edit_buf: []u8 = &.{},
    edit_len: usize = 0,
    edit_cursor: usize = 0,
    edit_scroll: usize = 0,
    edit_dirty: bool = false,
    // interactive PTY terminal (xterm-like)
    term_fd: c_int = -1,
    term_pid: i32 = 0,
    term_grid: [TERM_COLS * TERM_ROWS]TermCell = @splat(.{}),
    term_cx: usize = 0,
    term_cy: usize = 0,
    term_fg: u32 = 0xFFE5E7EB,
    term_bg: u32 = 0xFF0B1020,
    term_state: u8 = 0,
    term_utf8_need: u8 = 0,
    term_utf8_cp: u32 = 0,
    term_params: [8]i32 = @splat(0),
    term_nparams: usize = 0,
    term_param_cur: i32 = 0,
    term_param_has: bool = false,
    term_osc_esc: bool = false,
    term_dirty: bool = true,
    term_upload_dirty: bool = true,
    term_canvas: []u32 = &.{},
    term_canvas_w: u32 = 0,
    term_canvas_h: u32 = 0,
    term_gpu_tex: c_int = 0,
    // dynamic plugin host client
    plugin_fd: c_int = -1,
    plugin_last_try_ms: i64 = 0,
    plugin_buf: [16384]u8 = @splat(0),
    plugin_len: usize = 0,
    plugin_waiting: bool = false,
    plugin_have_head: bool = false,
    plugin_head_ok: bool = false,
    plugin_req: PluginReq = .none,
    plugin_req_ms: i64 = 0,
    plugin_last_list_ms: i64 = 0,
    plugins: [24]PluginInfo = @splat(PluginInfo{}),
    plugin_count: usize = 0,
    plugin_out: [2048]u8 = @splat(0),
    plugin_out_len: usize = 0,
    plugin_out_ok: bool = true,
    plugin_out_title: [128]u8 = @splat(0),
    plugin_out_title_len: usize = 0,
    plugin_busy: bool = false,
    plugin_busy_text: [128]u8 = @splat(0),
    plugin_busy_text_len: usize = 0,
    // plugin UI window/session
    plugin_ui_in_fd: c_int = -1,
    plugin_ui_out_fd: c_int = -1,
    plugin_ui_pid: c_int = -1,
    plugin_ui_id: [48]u8 = @splat(0),
    plugin_ui_id_len: usize = 0,
    plugin_ui_title: [80]u8 = @splat(0),
    plugin_ui_title_len: usize = 0,
    plugin_ui_w: u32 = 760,
    plugin_ui_h: u32 = 540,
    plugin_ui_buf: [65536]u8 = @splat(0),
    plugin_ui_len: usize = 0,
    plugin_ui_arena: std.heap.ArenaAllocator = undefined,
    plugin_ui_root: ?std.json.Value = null,
    plugin_ui_msg: [200]u8 = @splat(0),
    plugin_ui_msg_len: usize = 0,
    plugin_ui_msg_err: bool = false,
    plugin_ui_hits: [96]PluginUiHit = undefined,
    plugin_ui_hit_count: usize = 0,
    plugin_ui_editing: bool = false,
    plugin_ui_edit_id: [48]u8 = @splat(0),
    plugin_ui_edit_id_len: usize = 0,
    plugin_ui_edit_buf: [256]u8 = @splat(0),
    plugin_ui_edit_len: usize = 0,
    plugin_ui_scroll: i32 = 0,
    plugin_ui_last_poll_ms: i64 = 0,
    plugin_ui_term_id: [48]u8 = @splat(0),
    plugin_ui_term_id_len: usize = 0,
    pui_clip: ?Rect = null,
};

const MenuAction = enum { fullscreen, flip_x, flip_y, start, stop, reset, config, snapshot, restore_snap, clone_vm, export_vm, delete_vm, cancel };
const MENU_MAX_ITEMS: usize = 14;
const MenuItem = struct { action: MenuAction, label: []const u8 };
const ModalKind = enum { none, create, config, delete, network, terminal, files, filepick, prompt, edit, plugins, plugin_ui };
const MAX_MODAL_FIELDS = 12;
const ModalField = struct { label: []const u8, value: [128]u8 = @splat(0), len: usize = 0 };
const FileEntry = struct { name: [160]u8 = @splat(0), name_len: usize = 0, is_dir: bool = false, size: u64 = 0 };
const PromptAction = enum { none, mkdir, newfile, rename };
const FileAction = enum { mkdir, newfile, rename, edit, delete, copy, cut, paste, usb, up2k };
const TERM_COLS: usize = 100;
const TERM_ROWS: usize = 26;
const TERM_CELL_W: u32 = 10;
const TERM_CELL_H: u32 = 19;
const TermCell = struct {
    ch: u32 = ' ',
    cont: bool = false,
    fg: u32 = 0xFFE5E7EB,
    bg: u32 = 0xFF0B1020,
};

/// Format into `buf` with a NUL terminator; returns a sentinel slice or null.
fn fmtZ(buf: []u8, comptime f: []const u8, args: anytype) ?[:0]u8 {
    if (buf.len == 0) return null;
    const out = std.fmt.bufPrint(buf[0 .. buf.len - 1], f, args) catch return null;
    buf[out.len] = 0;
    return buf[0..out.len :0];
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.tv_nsec)), 1_000_000);
}

fn fillRect(buf: []u8, buf_w: u32, x: u32, y: u32, w: u32, h: u32, color: u32) void {
    if (w == 0 or h == 0) return;
    const bw: u32 = buf_w;
    var yy: u32 = 0;
    while (yy < h) : (yy += 1) {
        const row = (y + yy) * bw;
        const p: [*]u32 = @ptrCast(@alignCast(buf.ptr + @as(usize, row) * 4));
        var xx: u32 = 0;
        while (xx < w) : (xx += 1) {
            p[x + xx] = color;
        }
    }
}

fn drawScaledNearest(dst: []u8, dst_w: u32, dx: u32, dy: u32, dw: u32, dh: u32, src: [*]const u8, src_w: u32, src_h: u32, src_stride: u32, flip_x: bool, flip_y: bool) void {
    if (dw == 0 or dh == 0 or src_w == 0 or src_h == 0) return;
    const step_x: u64 = (@as(u64, src_w) << 16) / dw;
    const step_y: u64 = (@as(u64, src_h) << 16) / dh;
    var y: u32 = 0;
    while (y < dh) : (y += 1) {
        var sy: u32 = @min(src_h - 1, @as(u32, @intCast((@as(u64, y) * step_y) >> 16)));
        if (flip_y) sy = src_h - 1 - sy;
        const dst_row = dst.ptr + (@as(usize, dy + y) * @as(usize, dst_w) + @as(usize, dx)) * 4;
        const src_row = src + @as(usize, sy) * @as(usize, src_stride);
        var x: u32 = 0;
        while (x < dw) : (x += 1) {
            var sx: u32 = @min(src_w - 1, @as(u32, @intCast((@as(u64, x) * step_x) >> 16)));
            if (flip_x) sx = src_w - 1 - sx;
            const s = src_row + @as(usize, sx) * 4;
            const d = dst_row + @as(usize, x) * 4;
            d[0] = s[0];
            d[1] = s[1];
            d[2] = s[2];
            d[3] = 255;
        }
    }
}

// ---------- layout geometry ----------

const tile_border_colors = [9]u32{
    0xFF3B82F6, // blue
    0xFF22C55E, // green
    0xFFF59E0B, // amber
    0xFFEF4444, // red
    0xFFA855F7, // purple
    0xFF06B6D4, // cyan
    0xFFEC4899, // pink
    0xFF84CC16, // lime
    0xFFF97316, // orange
};

fn sidebarWidth(app: *const App) u32 {
    const w = app.cw / 5;
    if (w < 250) return 250;
    if (w > 420) return 420;
    return w;
}

fn gridArea(app: *const App) Rect {
    if (app.layout_focus) return .{ .x = 0, .y = 0, .w = app.cw, .h = app.ch };
    const sw = sidebarWidth(app);
    const w = if (app.cw > sw) app.cw - sw else app.cw;
    return .{ .x = 0, .y = 0, .w = w, .h = app.ch };
}

fn baseBorderWidth(app: *const App) u32 {
    const area = gridArea(app);
    const cell_w = area.w / GRID_COLS;
    const cell_h = area.h / GRID_ROWS;
    return @max(2, @min(cell_w, cell_h) / 120);
}

fn gridTileRect(app: *const App, idx: usize) Rect {
    const area = gridArea(app);
    const cell_w = area.w / GRID_COLS;
    const cell_h = area.h / GRID_ROWS;
    const pad: u32 = @max(2, @min(cell_w, cell_h) / 90);
    const col: u32 = @intCast(idx % GRID_COLS);
    const row: u32 = @intCast(idx / GRID_COLS);
    return .{ .x = area.x + col * cell_w + pad, .y = area.y + row * cell_h + pad, .w = cell_w - 2 * pad, .h = cell_h - 2 * pad };
}

fn insetRect(r: Rect, ins: u32) Rect {
    const d = ins * 2;
    if (r.w <= d or r.h <= d) return .{ .x = r.x, .y = r.y, .w = 0, .h = 0 };
    return .{ .x = r.x + ins, .y = r.y + ins, .w = r.w - d, .h = r.h - d };
}

fn fitRectFor(vm: *const Slot, area: Rect) ?Rect {
    if (!vm.has_frame or (vm.pixels == null and !vm.dmabuf) or vm.width == 0 or vm.height == 0) return null;
    if (((vm.fmt >> 24) & 0xFF) != 32) return null;
    if (area.w == 0 or area.h == 0) return null;
    var dw = area.w;
    var dh: u32 = @intCast((@as(u64, area.w) * vm.height) / vm.width);
    if (dh > area.h) {
        dh = area.h;
        dw = @intCast((@as(u64, area.h) * vm.width) / vm.height);
    }
    if (dw == 0 or dh == 0) return null;
    return .{ .x = area.x + (area.w - dw) / 2, .y = area.y + (area.h - dh) / 2, .w = dw, .h = dh };
}

/// Screen rectangle where this VM's scanout is currently drawn, or null if hidden.
fn vmDisplayRect(app: *const App, idx: usize) ?Rect {
    if (idx >= app.count) return null;
    const vm = &app.vms[idx];
    if (app.layout_focus) {
        if (idx != app.focused) return null;
        return fitRectFor(vm, .{ .x = 0, .y = 0, .w = app.cw, .h = app.ch });
    }
    const tile = gridTileRect(app, idx);
    const bw = baseBorderWidth(app);
    return fitRectFor(vm, insetRect(tile, bw));
}

fn tileAt(app: *const App, x: i32, y: i32) ?usize {
    for (0..app.count) |i| {
        const r = gridTileRect(app, i);
        const rx: i32 = @intCast(r.x);
        const ry: i32 = @intCast(r.y);
        if (x >= rx and x < rx + @as(i32, @intCast(r.w)) and y >= ry and y < ry + @as(i32, @intCast(r.h))) return i;
    }
    return null;
}

fn pointerInRect(r: Rect, x: i32, y: i32) bool {
    const rx: i32 = @intCast(r.x);
    const ry: i32 = @intCast(r.y);
    return x >= rx and x < rx + @as(i32, @intCast(r.w)) and y >= ry and y < ry + @as(i32, @intCast(r.h));
}

fn pointerInFocusedDisplay(app: *const App) bool {
    const r = vmDisplayRect(app, app.focused) orelse return false;
    return pointerInRect(r, app.ptr_x, app.ptr_y);
}

// ---------- OSD pointer cursor ----------

const cursor_bitmap = [12]u8{
    0b10000000,
    0b11000000,
    0b11100000,
    0b11110000,
    0b11111000,
    0b11111100,
    0b11111110,
    0b11111111,
    0b11110000,
    0b11011000,
    0b10001100,
    0b00000110,
};

fn setPixel(buf: []u8, w: u32, h: u32, x: i32, y: i32, color: u32) void {
    if (x < 0 or y < 0 or x >= @as(i32, @intCast(w)) or y >= @as(i32, @intCast(h))) return;
    const off = (@as(usize, @intCast(y)) * @as(usize, w) + @as(usize, @intCast(x))) * 4;
    buf[off + 0] = @intCast(color & 0xFF);
    buf[off + 1] = @intCast((color >> 8) & 0xFF);
    buf[off + 2] = @intCast((color >> 16) & 0xFF);
    buf[off + 3] = @intCast((color >> 24) & 0xFF);
}

fn displayOverlayCursorActive(app: *App) bool {
    if (!app.layout_focus or app.modal != .none or app.menu_open) return false;
    if (app.focused >= app.count) return false;
    return app.vms[app.focused].overlay_cursor;
}

fn drawCursor(app: *App) void {
    if (activeGuestCursor(app)) |gc| {
        drawGuestCursorCpu(app, gc);
        return;
    }
    if (app.layout_focus and app.modal == .none and !app.menu_open and !displayOverlayCursorActive(app)) return;
    const s: i32 = 2;
    for (cursor_bitmap, 0..) |row, oy| {
        var ox: u32 = 0;
        while (ox < 8) : (ox += 1) {
            if ((row & (@as(u8, 0x80) >> @intCast(ox))) == 0) continue;
            const px = app.ptr_x + @as(i32, @intCast(ox)) * s;
            const py = app.ptr_y + @as(i32, @intCast(oy)) * s;
            // black outline (1px larger than the white fill)
            var j: i32 = -1;
            while (j <= s) : (j += 1) {
                var i: i32 = -1;
                while (i <= s) : (i += 1) {
                    setPixel(app.canvas, app.cw, app.ch, px + i, py + j, 0xFF000000);
                }
            }
            // white fill
            var yy: i32 = 0;
            while (yy < s) : (yy += 1) {
                var xx: i32 = 0;
                while (xx < s) : (xx += 1) {
                    setPixel(app.canvas, app.cw, app.ch, px + xx, py + yy, 0xFFFFFFFF);
                }
            }
        }
    }
}

var g_text_font: bool = false;

fn drawGuestCursorCpu(app: *App, gc: GuestCursor) void {
    const vm = &app.vms[gc.idx];
    const data = vm.cursor_data orelse return;
    const x0: i32 = @intFromFloat(@floor(gc.x));
    const y0: i32 = @intFromFloat(@floor(gc.y));
    const x1: i32 = @intFromFloat(@ceil(gc.x + gc.w));
    const y1: i32 = @intFromFloat(@ceil(gc.y + gc.h));
    const cw: i32 = @intCast(vm.cursor_w);
    const ch: i32 = @intCast(vm.cursor_h);
    var py = y0;
    while (py < y1) : (py += 1) {
        if (py < 0 or py >= @as(i32, @intCast(app.ch))) continue;
        var cy: i32 = @intFromFloat(@floor((@as(f32, @floatFromInt(py)) - gc.y) / gc.sy));
        if (cy < 0 or cy >= ch) continue;
        if (gc.flip_y) cy = ch - 1 - cy;
        var px = x0;
        while (px < x1) : (px += 1) {
            if (px < 0 or px >= @as(i32, @intCast(app.cw))) continue;
            var cx: i32 = @intFromFloat(@floor((@as(f32, @floatFromInt(px)) - gc.x) / gc.sx));
            if (cx < 0 or cx >= cw) continue;
            if (gc.flip_x) cx = cw - 1 - cx;
            const src = (@as(usize, @intCast(cy)) * @as(usize, @intCast(cw)) + @as(usize, @intCast(cx))) * 4;
            const a: u32 = data[src + 3];
            if (a == 0) continue;
            const dst = (@as(usize, @intCast(py)) * @as(usize, app.cw) + @as(usize, @intCast(px))) * 4;
            if (a == 255) {
                app.canvas[dst + 0] = data[src + 0];
                app.canvas[dst + 1] = data[src + 1];
                app.canvas[dst + 2] = data[src + 2];
            } else {
                const inv = 255 - a;
                app.canvas[dst + 0] = @intCast((@as(u32, data[src + 0]) * a + @as(u32, app.canvas[dst + 0]) * inv) / 255);
                app.canvas[dst + 1] = @intCast((@as(u32, data[src + 1]) * a + @as(u32, app.canvas[dst + 1]) * inv) / 255);
                app.canvas[dst + 2] = @intCast((@as(u32, data[src + 2]) * a + @as(u32, app.canvas[dst + 2]) * inv) / 255);
            }
        }
    }
}

fn pxForScale(scale: u32) c_int {
    return switch (scale) {
        1 => 12,
        2 => 16,
        3 => 24,
        else => @intCast(10 + 6 * scale),
    };
}

fn textWidth(text: []const u8, scale: u32) u32 {
    if (g_text_font and text.len > 0) {
        const w = c.ztext_measure(text.ptr, @intCast(text.len), pxForScale(scale));
        if (w > 0) return @intCast(w);
    }
    return @as(u32, @intCast(text.len)) * 7 * scale;
}

fn drawText(app: *App, x0: u32, y0: u32, text: []const u8, color: u32, scale: u32) void {
    if (g_text_font) {
        c.ztext_draw_cpu(app.canvas.ptr, @intCast(app.cw), @intCast(app.ch), @intCast(x0), @intCast(y0), text.ptr, @intCast(text.len), color, pxForScale(scale));
        return;
    }
    var cx = x0;
    for (text) |ch| {
        const gi: usize = if (ch >= 32 and ch <= 126) @as(usize, ch - 32) else 31;
        const g = font.glyphs[gi];
        var gy: u32 = 0;
        while (gy < 8) : (gy += 1) {
            var gx: u32 = 0;
            while (gx < 6) : (gx += 1) {
                if ((g[gy] & (@as(u8, 1) << @intCast(gx))) == 0) continue;
                var sy: u32 = 0;
                while (sy < scale) : (sy += 1) {
                    var sx: u32 = 0;
                    while (sx < scale) : (sx += 1) {
                        setPixel(app.canvas, app.cw, app.ch, @intCast(cx + gx * scale + sx), @intCast(y0 + gy * scale + sy), color);
                    }
                }
            }
        }
        cx += 7 * scale;
    }
}

fn strokeRect(app: *App, r: Rect, thick_in: u32, color: u32) void {
    const t: u32 = if (thick_in == 0) 1 else thick_in;
    if (r.w == 0 or r.h == 0) return;
    const tw = @min(t, r.w);
    const th = @min(t, r.h);
    fillRect(app.canvas, app.cw, r.x, r.y, r.w, th, color);
    fillRect(app.canvas, app.cw, r.x, r.y + r.h - th, r.w, th, color);
    fillRect(app.canvas, app.cw, r.x, r.y, tw, r.h, color);
    fillRect(app.canvas, app.cw, r.x + r.w - tw, r.y, tw, r.h, color);
}

fn readSmallFile(path_z: [*:0]const u8, buf: []u8) []const u8 {
    const f = c.fopen(path_z, "r") orelse return "";
    defer _ = c.fclose(f);
    const n = c.fread(buf.ptr, 1, buf.len, f);
    if (n == 0) return "";
    return buf[0..@intCast(n)];
}

fn copyTrimInto(dst: []u8, src: []const u8) usize {
    const t = std.mem.trim(u8, src, " \t\r\n");
    const n = @min(dst.len, t.len);
    @memcpy(dst[0..n], t[0..n]);
    return n;
}

fn logEvent(app: *App, level: u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [96]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const idx = app.event_head % app.events.len;
    const e = &app.events[idx];
    const n = @min(e.text.len, s.len);
    @memcpy(e.text[0..n], s[0..n]);
    e.len = n;
    e.level = level;
    app.event_head = (app.event_head + 1) % app.events.len;
    if (app.event_count < app.events.len) app.event_count += 1;
    app.need_redraw = true;
}

fn eventAt(app: *const App, back: usize) ?*const EventEntry {
    if (back >= app.event_count) return null;
    var idx: usize = 0;
    if (app.event_head == 0) idx = app.events.len - 1 else idx = app.event_head - 1;
    if (idx < back) idx += app.events.len;
    idx -= back;
    return &app.events[idx % app.events.len];
}

fn strContainsCi(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(ch)) { ok = false; break; }
        }
        if (ok) return true;
    }
    return false;
}

fn nameToMacBuf(name: []const u8, out: *[18]u8) []const u8 {
    var h: u32 = 2166136261;
    for (name) |ch| {
        h ^= @as(u32, ch);
        h *%= 16777619;
    }
    const b0: u8 = @intCast((h >> 16) & 0xFF);
    const b1: u8 = @intCast((h >> 8) & 0xFF);
    const b2: u8 = @intCast(h & 0xFF);
    return std.fmt.bufPrint(out, "52:54:00:{x:0>2}:{x:0>2}:{x:0>2}", .{ b0, b1, b2 }) catch "";
}

fn parseMemMb(s_in: []const u8) u32 {
    var s = std.mem.trim(u8, s_in, " \t\r\n\"");
    if (s.len == 0) return 0;
    var mult: u32 = 1;
    const last = std.ascii.toLower(s[s.len - 1]);
    if (last == 'g') { mult = 1024; s = s[0 .. s.len - 1]; }
    else if (last == 'm') { mult = 1; s = s[0 .. s.len - 1]; }
    else if (last == 'k') { mult = 1; s = s[0 .. s.len - 1]; }
    const v = std.fmt.parseInt(u32, s, 10) catch return 0;
    if (last == 'k') return @max(@as(u32, 1), v / 1024);
    return v * mult;
}

fn findGuestIpByMac(app: *App, mac: []const u8, out: []u8) []const u8 {
    _ = app;
    var buf: [8192]u8 = undefined;
    const arp = readSmallFile("/proc/net/arp", &buf);
    var it = std.mem.splitScalar(u8, arp, '\n');
    _ = it.next() orelse return "";
    while (it.next()) |line| {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        const ip = toks.next() orelse continue;
        _ = toks.next() orelse continue; // hw type
        const flags_s = toks.next() orelse continue;
        const hw = toks.next() orelse continue;
        const flags = std.fmt.parseInt(u16, flags_s, 16) catch 0;
        if ((flags & 2) == 0) continue;
        if (!std.ascii.eqlIgnoreCase(hw, mac)) continue;
        const n = @min(out.len, ip.len);
        @memcpy(out[0..n], ip[0..n]);
        return out[0..n];
    }
    return "";
}

fn updateSlotMetadata(app: *App) void {
    const path = app.config_path orelse return;
    var pb: [512]u8 = undefined;
    const pn = @min(pb.len - 1, path.len);
    @memcpy(pb[0..pn], path[0..pn]);
    pb[pn] = 0;
    const pz: [*:0]const u8 = @ptrCast(&pb);
    var len: usize = 0;
    const raw = c.zvmm_read_file(pz, &len);
    if (raw == null) return;
    defer c.free(@ptrCast(raw));
    const text = raw[0..len];
    for (0..app.count) |i| {
        const nm = app.vms[i].name orelse continue;
        const span = findVmSpan(text, nm) orelse continue;
        const block = text[span.start..span.end];
        const slot = &app.vms[i];
        var buf: [260]u8 = undefined;
        const mem_s = parseBlockField(block, "memory", &buf);
        if (mem_s.len > 0) slot.mem_mb = parseMemMb(mem_s);
        var vb: [32]u8 = undefined;
        const vc = parseBlockField(block, "vcpus", &vb);
        if (vc.len > 0) slot.vcpus = std.fmt.parseInt(u32, vc, 10) catch 1;
        var dib: [24]u8 = undefined;
        const di = parseBlockField(block, "disk_if", &dib);
        const din: []const u8 = if (di.len > 0) di else "ide";
        const dn = @min(slot.disk_if.len, din.len);
        @memcpy(slot.disk_if[0..dn], din[0..dn]);
        slot.disk_if_len = dn;
        var nb: [24]u8 = undefined;
        const net = parseBlockField(block, "network", &nb);
        const ntn: []const u8 = if (net.len > 0) net else "none";
        const nn = @min(slot.net_mode.len, ntn.len);
        @memcpy(slot.net_mode[0..nn], ntn[0..nn]);
        slot.net_mode_len = nn;
        var diskb: [220]u8 = undefined;
        const disk = parseBlockField(block, "disk", &diskb);
        var cdb: [220]u8 = undefined;
        const cd = parseBlockField(block, "cdrom", &cdb);
        const lbl: []const u8 = if (strContainsCi(disk, "windows10") or strContainsCi(disk, "win10") or strContainsCi(cd, "windows10") or strContainsCi(cd, "win10"))
            "Windows 10"
        else if (strContainsCi(disk, "win7") or strContainsCi(disk, "windows7"))
            "Windows 7"
        else if (strContainsCi(disk, "ubuntu") or strContainsCi(cd, "ubuntu"))
            "Ubuntu"
        else if (strContainsCi(disk, "alpine") or strContainsCi(cd, "alpine"))
            "Alpine"
        else if (strContainsCi(disk, "debian") or strContainsCi(cd, "debian"))
            "Debian"
        else
            "Linux VM";
        const ln = @min(slot.os_label.len, lbl.len);
        @memcpy(slot.os_label[0..ln], lbl[0..ln]);
        slot.os_len = ln;
        var ocb: [16]u8 = undefined;
        const oc = parseBlockField(block, "overlay_cursor", &ocb);
        slot.overlay_cursor = oc.len > 0 and (std.ascii.eqlIgnoreCase(oc, "true") or std.ascii.eqlIgnoreCase(oc, "1") or std.ascii.eqlIgnoreCase(oc, "on") or std.ascii.eqlIgnoreCase(oc, "yes"));
        var macb: [18]u8 = undefined;
        const mac = nameToMacBuf(nm, &macb);
        var ipb: [24]u8 = undefined;
        const ip = findGuestIpByMac(app, mac, &ipb);
        if (ip.len > 0) {
            const in_len = @min(slot.guest_ip.len, ip.len);
            @memcpy(slot.guest_ip[0..in_len], ip[0..in_len]);
            slot.guest_ip_len = in_len;
        } else {
            slot.guest_ip_len = 0;
        }
    }
}

fn refreshVmMetrics(app: *App) void {
    const now = nowMs();
    for (0..app.count) |i| {
        const slot = &app.vms[i];
        if (slot.state != .running and slot.state != .starting) {
            slot.mon_cpu_pct = 0;
            slot.mon_io_kbps = 0;
            continue;
        }
        const nm = slot.name orelse continue;
        var nbuf: [64]u8 = undefined;
        const nn = @min(nbuf.len - 1, nm.len);
        @memcpy(nbuf[0..nn], nm[0..nn]);
        nbuf[nn] = 0;
        var outb: [256]u8 = undefined;
        if (c.zvmm_vm_proc_metrics(@ptrCast(&nbuf), &outb, outb.len) != 0) continue;
        var pid: i32 = 0;
        var ticks: u64 = 0;
        var rss: u64 = 0;
        var rd: u64 = 0;
        var wr: u64 = 0;
        var it = std.mem.tokenizeAny(u8, outb[0..], " \t\r\n");
        while (it.next()) |tok| {
            if (std.mem.startsWith(u8, tok, "pid=")) pid = std.fmt.parseInt(i32, tok[4..], 10) catch 0
            else if (std.mem.startsWith(u8, tok, "cpu_ticks=")) ticks = std.fmt.parseInt(u64, tok[10..], 10) catch 0
            else if (std.mem.startsWith(u8, tok, "rss_kb=")) rss = std.fmt.parseInt(u64, tok[7..], 10) catch 0
            else if (std.mem.startsWith(u8, tok, "read_bytes=")) rd = std.fmt.parseInt(u64, tok[11..], 10) catch 0
            else if (std.mem.startsWith(u8, tok, "write_bytes=")) wr = std.fmt.parseInt(u64, tok[12..], 10) catch 0;
        }
        slot.mon_pid = pid;
        slot.mon_rss_kb = rss;
        if (slot.mon_ms_prev != 0 and now > slot.mon_ms_prev) {
            const dt = now - slot.mon_ms_prev;
            const dtick = if (ticks >= slot.mon_cpu_prev) ticks - slot.mon_cpu_prev else 0;
            const pct = if (dt > 0) @min(@as(u64, 999), (dtick * 1000) / @as(u64, @intCast(dt))) else 0;
            slot.mon_cpu_pct = @intCast(pct);
            const db = (if (rd >= slot.mon_rd_prev) rd - slot.mon_rd_prev else 0) +
                (if (wr >= slot.mon_wr_prev) wr - slot.mon_wr_prev else 0);
            slot.mon_io_kbps = @intCast(@min(@as(u64, 999999), (db / 1024) * 1000 / @as(u64, @intCast(dt))));
            const hv: u8 = @intCast(@min(@as(u32, 100), slot.mon_cpu_pct));
            slot.mon_hist[slot.mon_hist_pos] = hv;
            slot.mon_hist_pos = @intCast((@as(usize, slot.mon_hist_pos) + 1) % slot.mon_hist.len);
            if (slot.mon_hist_len < slot.mon_hist.len) slot.mon_hist_len +|= 1;
        }
        slot.mon_cpu_prev = ticks;
        slot.mon_rd_prev = rd;
        slot.mon_wr_prev = wr;
        slot.mon_ms_prev = now;
    }
}

fn refreshSysInfo(app: *App, force: bool) void {
    const now = nowMs();
    if (!force and app.sys_last_ms != 0 and now - app.sys_last_ms < 1000) return;
    app.sys_last_ms = now;
    var buf: [4096]u8 = undefined;

    const up = readSmallFile("/proc/uptime", &buf);
    if (std.mem.indexOfScalar(u8, up, '.')) |dot| {
        app.sys_uptime_s = std.fmt.parseInt(u64, up[0..dot], 10) catch 0;
    } else {
        app.sys_uptime_s = std.fmt.parseInt(u64, std.mem.trim(u8, up, " \r\n"), 10) catch 0;
    }

    const mi = readSmallFile("/proc/meminfo", &buf);
    var total_kb: u64 = 0;
    var avail_kb: u64 = 0;
    var mlines = std.mem.splitScalar(u8, mi, '\n');
    while (mlines.next()) |line| {
        if (std.mem.startsWith(u8, line, "MemTotal:")) {
            var it = std.mem.tokenizeAny(u8, line, " \t:");
            _ = it.next();
            if (it.next()) |v| total_kb = std.fmt.parseInt(u64, v, 10) catch 0;
        } else if (std.mem.startsWith(u8, line, "MemAvailable:")) {
            var it = std.mem.tokenizeAny(u8, line, " \t:");
            _ = it.next();
            if (it.next()) |v| avail_kb = std.fmt.parseInt(u64, v, 10) catch 0;
        }
    }
    app.sys_mem_total_kb = total_kb;
    app.sys_mem_avail_kb = avail_kb;

    const la = readSmallFile("/proc/loadavg", &buf);
    var lit = std.mem.tokenizeAny(u8, la, " \t\r\n");
    if (lit.next()) |v| app.sys_load1_len = copyTrimInto(&app.sys_load1, v);

    const st = readSmallFile("/proc/stat", &buf);
    if (std.mem.indexOfScalar(u8, st, '\n')) |nl| {
        var it = std.mem.tokenizeAny(u8, st[0..nl], " \t");
        _ = it.next(); // cpu
        var total: u64 = 0;
        var idle: u64 = 0;
        var idx: usize = 0;
        while (it.next()) |tok| : (idx += 1) {
            const v = std.fmt.parseInt(u64, tok, 10) catch 0;
            total += v;
            if (idx == 3 or idx == 4) idle += v;
        }
        if (app.sys_prev_cpu_total != 0 and total > app.sys_prev_cpu_total) {
            const dt = total - app.sys_prev_cpu_total;
            const di = if (idle > app.sys_prev_cpu_idle) idle - app.sys_prev_cpu_idle else 0;
            app.sys_cpu_pct = @intCast(((dt - @min(dt, di)) * 100) / dt);
        }
        app.sys_prev_cpu_total = total;
        app.sys_prev_cpu_idle = idle;
    }

    var sbuf: [128]u8 = undefined;
    const hn = readSmallFile("/proc/sys/kernel/hostname", &sbuf);
    app.sys_hostname_len = copyTrimInto(&app.sys_hostname, hn);
    const ver = readSmallFile("/etc/zvmm/version", &sbuf);
    app.sys_version_len = copyTrimInto(&app.sys_version, ver);
    const slot = readSmallFile("/etc/zvmm/slot", &sbuf);
    app.sys_slot_len = copyTrimInto(&app.sys_slot, slot);
    var dtot: c_ulonglong = 0;
    var davail: c_ulonglong = 0;
    if (c.zvmm_fs_usage("/mnt/appdata", &dtot, &davail) != 0) {
        _ = c.zvmm_fs_usage("/", &dtot, &davail);
    }
    app.sys_disk_total_kb = @intCast(dtot);
    app.sys_disk_avail_kb = @intCast(davail);
    app.up2k_running = c.zvmm_up2k_running() == 1;
    app.debugd_running = c.zvmm_debugd_running() == 1;
    updateSlotMetadata(app);
    refreshVmMetrics(app);
    app.need_redraw = true;
}

/// Reboot/power off the appliance after the VMM has shut every guest down
/// cleanly (ACPI power button, see zvmm-vmm). Falls back to a hard power
/// action after `power_deadline_ms` so the machine never hangs on a guest
/// that refuses to power off.
fn requestPower(app: *App, reboot: bool) void {
    app.power_pending = true;
    app.power_reboot = reboot;
    app.power_deadline_ms = nowMs() + 45000;
    setStatus(app, if (reboot) "正在关闭所有虚拟机并重启系统..." else "正在关闭所有虚拟机并关机...");
    vmmSend(app, "shutdown\n");
}

fn finishPower(app: *App) void {
    app.power_pending = false;
    c.sync();
    if (app.power_reboot) {
        std.debug.print("ui: all VMs stopped, rebooting system\n", .{});
        _ = c.zvmm_system_reboot();
    } else {
        std.debug.print("ui: all VMs stopped, powering off\n", .{});
        _ = c.zvmm_system_poweroff();
    }
}

fn sidebarPad(app: *const App) u32 {
    return @max(12, sidebarWidth(app) / 16);
}

fn sidebarButtonTop(app: *const App) u32 {
    const t = app.ch / 3;
    return if (t > 266) t else 266;
}

const SidebarLayout = struct {
    rects: [11]Rect,
    vm_head_y: u32,
    sys_head_y: u32,
    tools_head_y: u32,
    bottom: u32,
};

fn sidebarLayout(app: *const App) SidebarLayout {
    const sw = sidebarWidth(app);
    const pad = sidebarPad(app);
    const x0 = app.cw - sw + pad;
    const w: u32 = if (sw > 2 * pad) sw - 2 * pad else 0;
    const gap: u32 = @max(6, @min(8, app.ch / 135));
    const bh: u32 = @max(34, @min(42, app.ch / 25));
    const head_h: u32 = @max(18, @min(22, app.ch / 45));
    const grp_gap: u32 = @max(8, gap + 4);
    const col2: u32 = if (w > gap) (w - gap) / 2 else w;
    const col3: u32 = if (w > 2 * gap) (w - 2 * gap) / 3 else w;
    var out: SidebarLayout = undefined;
    var y = sidebarButtonTop(app);

    // 虚拟机：启动/停止 + 重载/新建
    out.vm_head_y = y;
    y += head_h;
    out.rects[0] = .{ .x = x0, .y = y, .w = col2, .h = bh };
    out.rects[1] = .{ .x = x0 + col2 + gap, .y = y, .w = col2, .h = bh };
    y += bh + gap;
    out.rects[2] = .{ .x = x0, .y = y, .w = col2, .h = bh };
    out.rects[5] = .{ .x = x0 + col2 + gap, .y = y, .w = col2, .h = bh };
    y += bh + grp_gap;

    // 系统：重启系统 / 关机 / 重启 UI
    out.sys_head_y = y;
    y += head_h;
    out.rects[3] = .{ .x = x0, .y = y, .w = col3, .h = bh };
    out.rects[4] = .{ .x = x0 + col3 + gap, .y = y, .w = col3, .h = bh };
    out.rects[10] = .{ .x = x0 + 2 * (col3 + gap), .y = y, .w = col3, .h = bh };
    y += bh + grp_gap;

    // 工具：网络/终端/文件
    out.tools_head_y = y;
    y += head_h;
    out.rects[6] = .{ .x = x0, .y = y, .w = col3, .h = bh };
    out.rects[7] = .{ .x = x0 + col3 + gap, .y = y, .w = col3, .h = bh };
    out.rects[8] = .{ .x = x0 + 2 * (col3 + gap), .y = y, .w = col3, .h = bh };
    y += bh + gap;
    // 插件：动态功能入口（插件包放在 /mnt/appdata/plugins）
    out.rects[9] = .{ .x = x0, .y = y, .w = w, .h = bh };
    y += bh;
    out.bottom = y;
    return out;
}

fn sidebarButtonRect(app: *const App, idx: usize) Rect {
    if (idx >= 11) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return sidebarLayout(app).rects[idx];
}

fn sidebarButtonAt(app: *const App, x: i32, y: i32) ?usize {
    const lay = sidebarLayout(app);
    for (0..11) |i| {
        if (pointerInRect(lay.rects[i], x, y)) return i;
    }
    return null;
}

fn sidebarButtonLabel(idx: usize) []const u8 {
    return switch (idx) {
        0 => "启动全部",
        1 => "停止全部",
        2 => "重载配置",
        3 => "重启系统",
        4 => "关机",
        5 => "新建虚拟机",
        6 => "网络",
        7 => "终端",
        8 => "文件",
        9 => "插件",
        10 => "重启UI",
        else => "",
    };
}

fn sidebarButtonAccent(idx: usize) u32 {
    return switch (idx) {
        0 => 0xFF22C55E,
        1 => 0xFFF97316,
        2 => 0xFF3B82F6,
        3 => 0xFFF59E0B,
        4 => 0xFFEF4444,
        5 => 0xFF38BDF8,
        6 => 0xFFA78BFA,
        7 => 0xFF34D399,
        8 => 0xFFFBBF24,
        9 => 0xFFF472B6,
        10 => 0xFF0EA5E9,
        else => 0xFF94A3B8,
    };
}

fn drawSidebarSection(app: *App, x: u32, y: u32, w: u32, title: []const u8) void {
    uiText(app, x, y + 4, title, 0xFF7C8DA6, 1);
    const tw = textWidth(title, 1);
    if (w > tw + 14) {
        uiRect(app, x + tw + 8, y + 10, w - tw - 8, 1, 0xFF2A3648);
    }
}

fn drawSidebarIcon(app: *App, idx: usize, x: u32, y: u32, color: u32) void {
    switch (idx) {
        0 => {
            // play triangle
            var row: u32 = 0;
            while (row < 12) : (row += 1) {
                const tri: u32 = if (row < 6) row * 2 + 2 else (11 - row) * 2 + 2;
                uiRect(app, x + 3, y + 2 + row, @min(tri, 12), 1, color);
            }
        },
        1 => uiRect(app, x + 3, y + 3, 10, 10, color),
        2, 3 => {
            // circular arrows
            uiRect(app, x + 4, y + 2, 8, 2, color);
            uiRect(app, x + 2, y + 4, 2, 4, color);
            uiRect(app, x + 12, y + 8, 2, 4, color);
            uiRect(app, x + 4, y + 12, 8, 2, color);
            uiRect(app, x + 10, y + 1, 2, 3, color);
            uiRect(app, x + 12, y + 3, 2, 2, color);
            uiRect(app, x + 4, y + 11, 2, 3, color);
            uiRect(app, x + 2, y + 9, 2, 2, color);
        },
        4 => {
            // power
            uiRect(app, x + 7, y + 1, 2, 7, color);
            uiRect(app, x + 2, y + 4, 2, 7, color);
            uiRect(app, x + 12, y + 4, 2, 7, color);
            uiRect(app, x + 4, y + 11, 8, 2, color);
        },
        5 => {
            // plus
            uiRect(app, x + 2, y + 7, 12, 2, color);
            uiRect(app, x + 7, y + 2, 2, 12, color);
        },
        6 => {
            // network nodes
            uiRect(app, x + 1, y + 2, 4, 4, color);
            uiRect(app, x + 11, y + 2, 4, 4, color);
            uiRect(app, x + 6, y + 11, 4, 4, color);
            uiRect(app, x + 4, y + 5, 3, 1, color);
            uiRect(app, x + 9, y + 5, 3, 1, color);
            uiRect(app, x + 7, y + 7, 2, 4, color);
        },
        7 => {
            // terminal window
            uiRect(app, x + 1, y + 2, 14, 1, color);
            uiRect(app, x + 1, y + 13, 14, 1, color);
            uiRect(app, x + 1, y + 2, 1, 12, color);
            uiRect(app, x + 14, y + 2, 1, 12, color);
            uiRect(app, x + 3, y + 5, 2, 2, color);
            uiRect(app, x + 4, y + 6, 2, 2, color);
            uiRect(app, x + 3, y + 8, 2, 2, color);
            uiRect(app, x + 8, y + 9, 4, 2, color);
        },
        8 => {
            // folder
            uiRect(app, x + 2, y + 3, 6, 2, color);
            uiRect(app, x + 1, y + 5, 14, 9, color);
        },
        9 => {
            // puzzle / plug shape
            uiRect(app, x + 3, y + 4, 10, 10, color);
            uiRect(app, x + 6, y + 2, 4, 2, color);
            uiRect(app, x + 6, y + 14, 4, 2, color);
            uiRect(app, x + 1, y + 7, 2, 4, color);
            uiRect(app, x + 13, y + 7, 2, 4, color);
            uiRect(app, x + 6, y + 7, 4, 4, 0xFF1B2432);
        },
        10 => {
            // UI window + refresh arrow
            uiRect(app, x + 2, y + 2, 12, 1, color);
            uiRect(app, x + 2, y + 12, 12, 1, color);
            uiRect(app, x + 2, y + 2, 1, 11, color);
            uiRect(app, x + 13, y + 2, 1, 11, color);
            uiRect(app, x + 4, y + 5, 5, 2, color);
            uiRect(app, x + 4, y + 8, 3, 2, color);
            uiRect(app, x + 10, y + 6, 2, 4, color);
            uiRect(app, x + 8, y + 4, 3, 1, color);
            uiRect(app, x + 8, y + 10, 3, 1, color);
        },
        else => {},
    }
}

fn handleSidebarButton(app: *App, idx: usize) void {
    switch (idx) {
        0 => {
            for (0..app.count) |i| {
                const vm = &app.vms[i];
                if (vm.state == .stopped or vm.state == .crashed or vm.state == .unknown) {
                    if (vm.name) |nm| vmmSendFmt(app, "start {s}\n", .{nm});
                }
            }
            std.debug.print("ui: sidebar START ALL\n", .{});
        },
        1 => {
            for (0..app.count) |i| {
                const vm = &app.vms[i];
                if (vm.state == .running or vm.state == .starting) {
                    if (vm.name) |nm| vmmSendFmt(app, "stop {s}\n", .{nm});
                }
            }
            std.debug.print("ui: sidebar STOP ALL\n", .{});
        },
        2 => {
            vmmSend(app, "reload\n");
            std.debug.print("ui: sidebar RELOAD CFG\n", .{});
        },
        3 => {
            std.debug.print("ui: sidebar REBOOT\n", .{});
            requestPower(app, true);
        },
        4 => {
            std.debug.print("ui: sidebar POWER OFF\n", .{});
            requestPower(app, false);
        },
        5 => {
            std.debug.print("ui: sidebar NEW VM\n", .{});
            openCreateModal(app);
        },
        6 => {
            std.debug.print("ui: sidebar NETWORK plugin\n", .{});
            openPluginUiById(app, "network");
        },
        7 => {
            std.debug.print("ui: sidebar TERMINAL plugin\n", .{});
            openPluginUiById(app, "terminal");
        },
        8 => {
            std.debug.print("ui: sidebar FILES plugin\n", .{});
            openPluginUiById(app, "files");
        },
        9 => {
            std.debug.print("ui: sidebar PLUGINS\n", .{});
            openPluginsModal(app);
        },
        10 => {
            std.debug.print("ui: sidebar RESTART UI\n", .{});
            if (app.modal != .none) closeModal(app);
            if (app.plugin_fd >= 0) {
                _ = c.close(app.plugin_fd);
                app.plugin_fd = -1;
            }
            c.zmain_quit();
        },
        else => {},
    }
}

fn sidebarProgress(app: *App, x: u32, y: u32, w: u32, pct: u32, color: u32) void {
    if (w < 8) return;
    const h: u32 = @max(6, @min(10, app.ch / 100));
    uiRect(app, x, y, w, h, 0xFF0B1220);
    uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, 0xFF2A3648);
    const fw = if (pct > 100) w - 4 else (w - 4) * pct / 100;
    if (fw > 0) uiRect(app, x + 2, y + 2, fw, h - 4, color);
}

fn drawSidebarCommon(app: *App) void {
    if (app.layout_focus) return;
    const sw = sidebarWidth(app);
    const x0 = app.cw - sw;
    const pad = sidebarPad(app);
    uiRect(app, x0, 0, sw, app.ch, 0xFF12161E);
    uiRect(app, x0, 0, 3, app.ch, 0xFF3B82F6);
    uiRect(app, x0 + 3, 0, 1, app.ch, 0xFF1E293B);
    const tx = x0 + pad;

    // header
    var y: u32 = pad;
    uiRect(app, tx, y, 34, 34, 0xFF2563EB);
    uiRect(app, tx, y, 34, 3, 0xFF93C5FD);
    uiText(app, tx + 8, y + 8, "ZV", 0xFFFFFFFF, 2);
    uiText(app, tx + 44, y + 2, "ZVMM 控制台", 0xFFFFFFFF, 2);
    uiText(app, tx + 44, y + 22, "虚拟机管理平台", 0xFF8B98AA, 1);
    y += 44;

    const btn_top = sidebarButtonTop(app);
    const panel_h: u32 = if (btn_top > y + 60) btn_top - y - 8 else 120;
    uiRect(app, x0 + 8, y, sw - 16, panel_h, 0xFF151B27);
    uiStroke(app, .{ .x = x0 + 8, .y = y, .w = sw - 16, .h = panel_h }, 1, 0xFF2A3648);
    uiRect(app, x0 + 8, y, 4, panel_h, 0xFF3B82F6);

    var line: [160]u8 = undefined;
    var out: []const u8 = undefined;
    if (app.sys_slot_len > 0 or app.sys_version_len > 0) {
        out = std.fmt.bufPrint(&line, "槽位 {s}  版本 {s}", .{
            app.sys_slot[0..app.sys_slot_len],
            app.sys_version[0..app.sys_version_len],
        }) catch "槽位 -  版本 -";
    } else out = "槽位 -  版本 -";
    uiText(app, tx, y + 10, fitTextPrefix(out, sw - 2 * pad - 12, 1), 0xFF93C5FD, 1);

    const hh = app.sys_uptime_s / 3600;
    const mm = (app.sys_uptime_s / 60) % 60;
    const ss = app.sys_uptime_s % 60;
    const host_s = if (app.sys_hostname_len > 0) app.sys_hostname[0..@min(app.sys_hostname_len, 14)] else "-";
    out = std.fmt.bufPrint(&line, "主机 {s}  ·  运行 {d:0>2}:{d:0>2}:{d:0>2}", .{ host_s, hh, mm, ss }) catch "主机 -";
    uiText(app, tx, y + 28, fitTextPrefix(out, sw - 2 * pad - 12, 1), 0xFFCBD5E1, 1);

    const mem_used = if (app.sys_mem_total_kb > app.sys_mem_avail_kb) app.sys_mem_total_kb - app.sys_mem_avail_kb else 0;
    const mem_pct: u32 = if (app.sys_mem_total_kb > 0) @intCast(@min(@as(u64, 100), mem_used * 100 / app.sys_mem_total_kb)) else 0;
    const disk_used = if (app.sys_disk_total_kb > app.sys_disk_avail_kb) app.sys_disk_total_kb - app.sys_disk_avail_kb else 0;
    const disk_pct: u32 = if (app.sys_disk_total_kb > 0) @intCast(@min(@as(u64, 100), disk_used * 100 / app.sys_disk_total_kb)) else 0;
    const cpu_pct: u32 = @min(app.sys_cpu_pct, 100);

    const bar_x = tx + 42;
    const bar_w = if (sw > 2 * pad + 80) sw - 2 * pad - 80 else 80;
    const row_step: u32 = if (panel_h >= 230) 30 else 24;
    var ry = y + 48;
    uiText(app, tx, ry, "CPU", 0xFF94A3B8, 1);
    out = std.fmt.bufPrint(&line, "{d}%", .{app.sys_cpu_pct}) catch "";
    uiText(app, x0 + sw - pad - textWidth(out, 1), ry, out, 0xFFE2E8F0, 1);
    sidebarProgress(app, bar_x, ry + 7, bar_w - 36, cpu_pct, if (cpu_pct > 85) 0xFFEF4444 else 0xFF3B82F6);
    ry += row_step;

    uiText(app, tx, ry, "内存", 0xFF94A3B8, 1);
    out = std.fmt.bufPrint(&line, "{d}%", .{mem_pct}) catch "";
    uiText(app, x0 + sw - pad - textWidth(out, 1), ry, out, 0xFFE2E8F0, 1);
    sidebarProgress(app, bar_x, ry + 7, bar_w - 36, mem_pct, if (mem_pct > 85) 0xFFEF4444 else 0xFF22C55E);
    ry += row_step;

    uiText(app, tx, ry, "存储", 0xFF94A3B8, 1);
    out = std.fmt.bufPrint(&line, "{d}%", .{disk_pct}) catch "";
    uiText(app, x0 + sw - pad - textWidth(out, 1), ry, out, 0xFFE2E8F0, 1);
    sidebarProgress(app, bar_x, ry + 7, bar_w - 36, disk_pct, if (disk_pct > 85) 0xFFEF4444 else 0xFFF59E0B);
    ry += row_step + 2;

    var running: u32 = 0;
    for (0..app.count) |i| {
        const st = app.vms[i].state;
        if (st == .running or st == .starting) running += 1;
    }
    out = std.fmt.bufPrint(&line, "{d}/{d}", .{ running, @max(app.count, 0) }) catch "0/0";
    uiText(app, tx, ry, "运行 VM", 0xFF94A3B8, 1);
    uiText(app, tx + 54, ry - 4, out, 0xFFF8FAFC, 2);
    const sw_total: u32 = 9;
    const seg_gap: u32 = 3;
    const seg_w = if (sw > 2 * pad + 12) ((sw - 2 * pad - 6) - (sw_total - 1) * seg_gap) / sw_total else 8;
    const seg_y = ry + 20;
    for (0..sw_total) |si| {
        const sx = tx + @as(u32, @intCast(si)) * (seg_w + seg_gap);
        var col: u32 = 0xFF263244;
        if (si < app.count) {
            col = switch (app.vms[si].state) {
                .running => 0xFF22C55E,
                .starting, .stopping => 0xFFF59E0B,
                .crashed => 0xFFEF4444,
                else => 0xFF64748B,
            };
        }
        uiRect(app, sx, seg_y, seg_w, 8, col);
    }

    const lay = sidebarLayout(app);
    drawSidebarSection(app, tx, lay.vm_head_y, sw - 2 * pad, "虚拟机");
    drawSidebarSection(app, tx, lay.sys_head_y, sw - 2 * pad, "系统");
    drawSidebarSection(app, tx, lay.tools_head_y, sw - 2 * pad, "工具");

    // action buttons
    for (0..11) |i| {
        const r = lay.rects[i];
        const hover = pointerInRect(r, app.ptr_x, app.ptr_y);
        const accent = sidebarButtonAccent(i);
        const primary = i == 5;
        const fill_col: u32 = if (primary)
            (if (hover) 0xFF3B82F6 else 0xFF2563EB)
        else
            (if (hover) 0xFF243247 else 0xFF1B2432);
        const border_col: u32 = if (primary)
            0xFF60A5FA
        else if (hover)
            accent
        else
            0xFF2A3648;
        const rad: u32 = @max(0, @min(8, r.h / 5));
        uiRoundRect(app, r.x, r.y, r.w, r.h, rad, border_col);
        if (r.w > 2 and r.h > 2) {
            uiRoundRect(app, r.x + 1, r.y + 1, r.w - 2, r.h - 2, if (rad > 0) rad - 1 else 0, fill_col);
        }
        if (!primary) {
            const pill_h: u32 = if (r.h > 20) r.h - 20 else 2;
            const pill_y: u32 = r.y + (r.h - pill_h) / 2;
            uiRoundRect(app, r.x + 5, pill_y, 3, pill_h, 1, accent);
        }
        const compact = r.w < 96;
        const icon_x: u32 = r.x + (if (compact) @as(u32, 8) else 14);
        const icon_y: u32 = r.y + (if (r.h > 16) (r.h - 16) / 2 else 0);
        const icon_col: u32 = if (primary) 0xFFFFFFFF else accent;
        drawSidebarIcon(app, i, icon_x, icon_y, icon_col);
        const lbl = sidebarButtonLabel(i);
        const t_gap: u32 = if (compact) 5 else 8;
        const text_x = icon_x + 16 + t_gap;
        const right_pad: u32 = if (compact) 4 else 8;
        const used = (text_x - r.x) + right_pad;
        const avail: u32 = if (r.w > used) r.w - used else 0;
        var tscale: u32 = 2;
        if (textWidth(lbl, 2) > avail) tscale = 1;
        const shown = fitTextPrefix(lbl, avail, tscale);
        const text_y: u32 = r.y + (if (tscale == 2)
            (if (r.h > 18) (r.h - 18) / 2 else 0)
        else
            (if (r.h > 14) (r.h - 14) / 2 else 0));
        const text_col: u32 = if (primary or hover) 0xFFFFFFFF else 0xFFE5E7EB;
        uiText(app, text_x, text_y, shown, text_col, tscale);
    }

    // events panel below buttons
    const ev_y = lay.bottom + 10;
    const ev_h = if (app.ch > 60 and app.ch - 44 > ev_y) app.ch - 44 - ev_y else 0;
    if (ev_h >= 40) {
        uiRect(app, x0 + 8, ev_y, sw - 16, ev_h, 0xFF151B27);
        uiStroke(app, .{ .x = x0 + 8, .y = ev_y, .w = sw - 16, .h = ev_h }, 1, 0xFF2A3648);
        uiRect(app, x0 + 8, ev_y, 4, ev_h, 0xFF8B5CF6);
        uiText(app, tx, ev_y + 8, "最近事件", 0xFF94A3B8, 1);
        var li: u32 = 0;
        const max_lines: u32 = if (ev_h > 26) (ev_h - 28) / 18 else 0;
        var back: usize = 0;
        while (back < app.event_count and li < max_lines) : (back += 1) {
            const ev = eventAt(app, back) orelse break;
            const dot_col: u32 = switch (ev.level) {
                2 => 0xFFEF4444,
                3 => 0xFF22C55E,
                1 => 0xFFF59E0B,
                else => 0xFF60A5FA,
            };
            const ey = ev_y + 24 + li * 18;
            uiRect(app, tx + 1, ey + 4, 6, 6, dot_col);
            uiText(app, tx + 12, ey, fitTextPrefix(ev.text[0..ev.len], sw - 2 * pad - 20, 1), 0xFFCBD5E1, 1);
            li += 1;
        }
        if (li == 0) uiText(app, tx + 12, ev_y + 26, "暂无事件", 0xFF64748B, 1);
    }

    // top-right Debug toggle button (controls zvmm-debugd port 1234)
    {
        const dr = debugButtonRect(app);
        const hover = pointerInRect(dr, app.ptr_x, app.ptr_y);
        uiRect(app, dr.x + 2, dr.y + 3, dr.w, dr.h, 0xFF070A10);
        uiRect(app, dr.x, dr.y, dr.w, dr.h, if (app.debugd_running) (if (hover) 0xFF166534 else 0xFF14532D) else (if (hover) 0xFF334155 else 0xFF1E293B));
        uiStroke(app, dr, 1, if (app.debugd_running) 0xFF4ADE80 else 0xFF94A3B8);
        uiRect(app, dr.x + 10, dr.y + 10, 8, 8, if (app.debugd_running) 0xFF22C55E else 0xFF64748B);
        uiText(app, dr.x + 24, dr.y + 6, "Debug", if (app.debugd_running) 0xFFDCFCE7 else 0xFFCBD5E1, 2);
    }
    if (app.status_len > 0 and nowMs() < app.status_until_ms) {
        const sy = app.ch - 40;
        uiRect(app, x0 + 8, sy, sw - 16, 28, 0xFF16233A);
        uiRect(app, x0 + 8, sy, 3, 28, 0xFF60A5FA);
        uiText(app, x0 + 18, sy + 7, fitTextPrefix(app.status[0..app.status_len], sw - 40, 1), 0xFFBFDBFE, 1);
    } else {
        const hint = fitTextPrefix("Host+TAB 切换 · Host+F 全屏 · 右键菜单", sw - 2 * pad, 1);
        uiText(app, tx, app.ch - 22, hint, 0xFF64748B, 1);
    }
}

fn drawSidebar(app: *App) void {
    drawSidebarCommon(app);
}

fn menuItemsFor(app: *const App, out: *[MENU_MAX_ITEMS]MenuItem) usize {
    if (!app.menu_open or app.menu_vm >= app.count) return 0;
    var n: usize = 0;
    out[n] = .{ .action = .fullscreen, .label = "进入全屏" };
    n += 1;
    const mv = &app.vms[app.menu_vm];
    out[n] = .{ .action = .flip_x, .label = if (mv.flip_x) "左右反转：开" else "左右反转：关" };
    n += 1;
    out[n] = .{ .action = .flip_y, .label = if (mv.flip_y) "上下反转：开" else "上下反转：关" };
    n += 1;
    const st = app.vms[app.menu_vm].state;
    if (st == .running or st == .starting) {
        out[n] = .{ .action = .stop, .label = "停止虚拟机" };
        n += 1;
        if (st == .running) {
            out[n] = .{ .action = .reset, .label = "重启客户机" };
            n += 1;
        }
    } else {
        out[n] = .{ .action = .start, .label = "启动虚拟机" };
        n += 1;
    }
    out[n] = .{ .action = .config, .label = "配置虚拟机" };
    n += 1;
    const can_stop = (st == .stopped or st == .crashed);
    out[n] = .{ .action = .snapshot, .label = if (can_stop) "创建快照" else "创建快照(需停止)" };
    n += 1;
    out[n] = .{ .action = .restore_snap, .label = if (can_stop) "恢复快照" else "恢复快照(需停止)" };
    n += 1;
    out[n] = .{ .action = .clone_vm, .label = if (can_stop) "克隆虚拟机" else "克隆虚拟机(需停止)" };
    n += 1;
    out[n] = .{ .action = .export_vm, .label = if (can_stop) "导出虚拟机" else "导出虚拟机(需停止)" };
    n += 1;
    out[n] = .{ .action = .delete_vm, .label = "删除虚拟机" };
    n += 1;
    out[n] = .{ .action = .cancel, .label = "取消" };
    n += 1;
    return n;
}

const MENU_W: u32 = 248;
const MENU_ITEM_H: u32 = 34;
const MENU_GAP: u32 = 4;
const MENU_PAD: u32 = 8;

fn menuHeightFor(n: usize) u32 {
    if (n == 0) return 0;
    return MENU_PAD * 2 + @as(u32, @intCast(n)) * MENU_ITEM_H + @as(u32, @intCast(n - 1)) * MENU_GAP;
}

const MenuOrigin = struct { x: i32, y: i32 };

fn menuOrigin(app: *const App, n: usize) MenuOrigin {
    const area = gridArea(app);
    const h = menuHeightFor(n);
    var mx = app.menu_x;
    var my = app.menu_y;
    const max_x: i32 = @as(i32, @intCast(area.w)) - @as(i32, @intCast(MENU_W)) - 4;
    const max_y: i32 = @as(i32, @intCast(app.ch)) - @as(i32, @intCast(h)) - 4;
    if (mx > max_x) mx = max_x;
    if (mx < 4) mx = 4;
    if (my > max_y) my = max_y;
    if (my < 4) my = 4;
    return .{ .x = mx, .y = my };
}

fn menuItemRect(app: *const App, n: usize, idx: usize) Rect {
    const o = menuOrigin(app, n);
    return .{
        .x = @intCast(o.x + @as(i32, @intCast(MENU_PAD))),
        .y = @intCast(o.y + @as(i32, @intCast(MENU_PAD)) + @as(i32, @intCast(idx)) * @as(i32, @intCast(MENU_ITEM_H + MENU_GAP))),
        .w = MENU_W - 2 * MENU_PAD,
        .h = MENU_ITEM_H,
    };
}

fn menuOrdinalAt(app: *const App, x: i32, y: i32) ?usize {
    var items: [MENU_MAX_ITEMS]MenuItem = undefined;
    const n = menuItemsFor(app, &items);
    for (0..n) |i| {
        if (pointerInRect(menuItemRect(app, n, i), x, y)) return i;
    }
    return null;
}

fn shellQuoteInto(s: []const u8, out: []u8) []const u8 {
    var u: usize = 0;
    if (u < out.len) { out[u] = '\''; u += 1; }
    for (s) |ch| {
        if (ch == '\'') {
            const rep = "'\\''";
            if (u + rep.len <= out.len) { @memcpy(out[u .. u + rep.len], rep); u += rep.len; }
        } else if (u < out.len) {
            out[u] = ch; u += 1;
        }
    }
    if (u < out.len) { out[u] = '\''; u += 1; }
    return out[0..u];
}

fn parseVmDiskPath(app: *App, idx: usize, out: []u8) []const u8 {
    const name = app.vms[idx].name orelse return "";
    const text = configReadText(app) orelse return "";
    const span = findVmSpan(text, name) orelse return "";
    return parseBlockField(text[span.start..span.end], "disk", out);
}

fn vmRequireStopped(app: *App, idx: usize, op: []const u8) bool {
    if (app.vms[idx].state == .stopped or app.vms[idx].state == .crashed) return true;
    const msg = std.fmt.bufPrint(&app.modal_error, "{s}前请先停止虚拟机", .{op}) catch "请先停止虚拟机";
    app.modal_error_len = msg.len;
    setStatus(app, "请先停止虚拟机再执行该操作");
    logEvent(app, 1, "{s} 需先停止虚拟机", .{app.vms[idx].name orelse "VM"});
    return false;
}

fn runVmOp(app: *App, cmd_z: [:0]const u8, outbuf: []u8, timeout_ms: i32) i32 {
    const rc = c.zvmm_shell_exec(cmd_z.ptr, @ptrCast(outbuf.ptr), outbuf.len, timeout_ms);
    _ = app;
    return rc;
}

fn shellErrLine(out: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len > 0) return l;
    }
    return "未知错误";
}

fn vmOpSnapshot(app: *App, idx: usize) void {
    if (!vmRequireStopped(app, idx, "创建快照")) return;
    const name = app.vms[idx].name orelse return;
    var dbuf: [260]u8 = undefined;
    const disk = parseVmDiskPath(app, idx, &dbuf);
    if (disk.len == 0) { setStatus(app, "未找到虚拟机磁盘路径"); return; }
    var qb: [1200]u8 = undefined;
    const qdisk = shellQuoteInto(disk, &qb);
    const cmd = std.fmt.allocPrintSentinel(app.arena, "/usr/bin/qemu-img snapshot -c 'snap-{d}' {s} 2>&1", .{ nowMs(), qdisk }, 0) catch return;
    var outb: [1024]u8 = undefined;
    const rc = runVmOp(app, cmd, &outb, 8000);
    if (rc == 0) {
        setStatus(app, "快照已创建");
        logEvent(app, 3, "{s} 快照已创建", .{name});
    } else {
        var msg: [160]u8 = undefined;
        const m = std.fmt.bufPrint(&msg, "快照失败: {s}", .{shellErrLine(&outb)}) catch "快照失败";
        setStatus(app, m);
        logEvent(app, 2, "{s} 快照失败", .{name});
    }
    app.need_redraw = true;
}

fn vmOpRestoreSnap(app: *App, idx: usize) void {
    if (!vmRequireStopped(app, idx, "恢复快照")) return;
    const name = app.vms[idx].name orelse return;
    var dbuf: [260]u8 = undefined;
    const disk = parseVmDiskPath(app, idx, &dbuf);
    if (disk.len == 0) { setStatus(app, "未找到虚拟机磁盘路径"); return; }
    var qb: [1200]u8 = undefined;
    const qdisk = shellQuoteInto(disk, &qb);
    const cmd = std.fmt.allocPrintSentinel(app.arena,
        "TAG=$(/usr/bin/qemu-img snapshot -l {s} 2>/dev/null | /bin/busybox awk 'NR>2 && NF>=2 {{tag=$2}} END{{print tag}}'); " ++
        "if [ -z \"$TAG\" ]; then echo NO_SNAPSHOT; exit 2; fi; /usr/bin/qemu-img snapshot -a \"$TAG\" {s} 2>&1",
        .{ qdisk, qdisk }, 0) catch return;
    var outb: [1024]u8 = undefined;
    const rc = runVmOp(app, cmd, &outb, 8000);
    if (rc == 0) {
        setStatus(app, "已恢复到最近快照");
        logEvent(app, 3, "{s} 已恢复快照", .{name});
    } else {
        var msg: [160]u8 = undefined;
        const m = std.fmt.bufPrint(&msg, "恢复快照失败: {s}", .{shellErrLine(&outb)}) catch "恢复快照失败";
        setStatus(app, m);
        logEvent(app, 2, "{s} 恢复快照失败", .{name});
    }
    app.need_redraw = true;
}

fn vmOpClone(app: *App, idx: usize) void {
    if (!vmRequireStopped(app, idx, "克隆")) return;
    const src_name = app.vms[idx].name orelse return;
    const text = configReadText(app) orelse { setStatus(app, "无法读取配置"); return; };
    const span = findVmSpan(text, src_name) orelse { setStatus(app, "配置中未找到 VM"); return; };
    const src_block = text[span.start..span.end];
    var dbuf: [260]u8 = undefined;
    const src_disk = parseBlockField(src_block, "disk", &dbuf);
    if (src_disk.len == 0) { setStatus(app, "源虚拟机没有磁盘"); return; }
    const num = nextVmNumber(app) orelse { setStatus(app, "最多支持 9 个虚拟机"); return; };
    var namebuf: [32]u8 = undefined;
    const new_name = std.fmt.bufPrint(&namebuf, "vm{d}", .{num}) catch return;
    var dstbuf: [260]u8 = undefined;
    const dst_disk = std.fmt.bufPrint(&dstbuf, "/mnt/appdata/disks/clone-{s}.qcow2", .{new_name}) catch return;
    const dz = allocPathSentinel(app, dst_disk) orelse return;
    if (c.zvmm_path_exists(dz.ptr) != 0) { setStatus(app, "克隆目标磁盘已存在"); return; }
    var qb1: [1200]u8 = undefined;
    var qb2: [1200]u8 = undefined;
    const qsrc = shellQuoteInto(src_disk, &qb1);
    const qdst = shellQuoteInto(dst_disk, &qb2);
    const fmt: []const u8 = if (std.mem.endsWith(u8, src_disk, ".qcow2")) "qcow2" else "raw";
    const cmd = std.fmt.allocPrintSentinel(app.arena, "/usr/bin/qemu-img create -f qcow2 -b {s} -F {s} {s} 2>&1", .{ qsrc, fmt, qdst }, 0) catch return;
    var outb: [1024]u8 = undefined;
    if (runVmOp(app, cmd, &outb, 8000) != 0) {
        var msg: [160]u8 = undefined;
        const m = std.fmt.bufPrint(&msg, "克隆失败: {s}", .{shellErrLine(&outb)}) catch "克隆失败";
        setStatus(app, m);
        logEvent(app, 2, "克隆 {s} 失败", .{src_name});
        return;
    }
    var block = src_block;
    const nm_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{new_name}) catch return;
    block = setBlockField(app.arena, block, "name", nm_rhs);
    const dk_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{dst_disk}) catch return;
    block = setBlockField(app.arena, block, "disk", dk_rhs);
    const port = chooseHostfwdPort(text);
    const hf_rhs = std.fmt.allocPrint(app.arena, "[\"tcp:0.0.0.0:{d}-:22\"]", .{port}) catch return;
    block = setBlockField(app.arena, block, "hostfwd", hf_rhs);
    block = setBlockField(app.arena, block, "autostart", "false");
    var nb: std.ArrayList(u8) = .empty;
    nb.appendSlice(app.arena, text) catch return;
    if (text.len > 0 and text[text.len - 1] != '\n') nb.append(app.arena, '\n') catch {};
    nb.appendSlice(app.arena, "\n") catch {};
    nb.appendSlice(app.arena, block) catch return;
    if (!configWriteText(app, nb.toOwnedSlice(app.arena) catch return)) {
        setStatus(app, "写入克隆配置失败");
        return;
    }
    vmmSend(app, "reload\n");
    setStatus(app, "已创建链接克隆（基于原磁盘），正在重载配置");
    logEvent(app, 3, "克隆 {s} -> {s}", .{ src_name, new_name });
}

fn vmOpExport(app: *App, idx: usize) void {
    if (!vmRequireStopped(app, idx, "导出")) return;
    const name = app.vms[idx].name orelse return;
    const text = configReadText(app) orelse { setStatus(app, "无法读取配置"); return; };
    const span = findVmSpan(text, name) orelse { setStatus(app, "配置中未找到 VM"); return; };
    const block = text[span.start..span.end];
    var dbuf: [260]u8 = undefined;
    const disk = parseBlockField(block, "disk", &dbuf);
    if (disk.len == 0) { setStatus(app, "虚拟机没有磁盘"); return; }
    var dirbuf: [300]u8 = undefined;
    const dir = std.fmt.bufPrint(&dirbuf, "/mnt/appdata/share/exports/{s}-{d}", .{ name, nowMs() }) catch return;
    var qd: [1500]u8 = undefined;
    const qdir = shellQuoteInto(dir, &qd);
    var pre_cmd: [1800]u8 = undefined;
    const pre = std.fmt.bufPrint(&pre_cmd, "/bin/busybox mkdir -p {s}", .{qdir}) catch return;
    const pre_z = app.arena.dupeSentinel(u8, pre, 0) catch return;
    var dummy: [256]u8 = undefined;
    if (runVmOp(app, pre_z, &dummy, 4000) != 0) { setStatus(app, "创建导出目录失败"); return; }
    var cfgpath: [340]u8 = undefined;
    const cfgp = std.fmt.bufPrint(&cfgpath, "{s}/zvmm-vm.toml", .{dir}) catch return;
    _ = writePathFile(app, cfgp, block);
    var qb: [1200]u8 = undefined;
    const qdisk = shellQuoteInto(disk, &qb);
    var cmd_buf: [2600]u8 = undefined;
    const cmd_s = std.fmt.bufPrint(&cmd_buf,
        "( /bin/busybox cp {s} {s}/disk.qcow2 && echo OK > {s}/done.txt || echo FAIL > {s}/done.txt ) > {s}/export.log 2>&1 &",
        .{ qdisk, qdir, qdir, qdir, qdir }) catch return;
    const cmd = app.arena.dupeSentinel(u8, cmd_s, 0) catch return;
    var outb: [512]u8 = undefined;
    _ = runVmOp(app, cmd, &outb, 2000);
    setStatus(app, "已开始后台导出到 share/exports");
    logEvent(app, 3, "{s} 导出已开始", .{name});
}

fn executeMenuOrdinal(app: *App, ordinal: usize) void {
    var items: [MENU_MAX_ITEMS]MenuItem = undefined;
    const n = menuItemsFor(app, &items);
    if (ordinal >= n) {
        app.menu_open = false;
        return;
    }
    const idx = app.menu_vm;
    const action = items[ordinal].action;
    app.menu_open = false;
    if (idx >= app.count) return;
    std.debug.print("ui: menu action {s} vm{d}\n", .{ @tagName(action), idx });
    const vm = &app.vms[idx];
    switch (action) {
        .cancel => {},
        .fullscreen => {
            setFullscreen(app, true);
            focusSlot(app, idx, "menu-fullscreen");
        },
        .flip_x => {
            vm.flip_x = !vm.flip_x;
            const saved = saveVmDisplayFlip(app, idx);
            setStatus(app, if (vm.flip_x) (if (saved) "左右反转：开（已保存）" else "左右反转：开（保存失败）") else (if (saved) "左右反转：关（已保存）" else "左右反转：关（保存失败）"));
            app.need_redraw = true;
        },
        .flip_y => {
            vm.flip_y = !vm.flip_y;
            const saved = saveVmDisplayFlip(app, idx);
            setStatus(app, if (vm.flip_y) (if (saved) "上下反转：开（已保存）" else "上下反转：开（保存失败）") else (if (saved) "上下反转：关（已保存）" else "上下反转：关（保存失败）"));
            app.need_redraw = true;
        },
        .start => {
            if (vm.state == .stopped or vm.state == .crashed or vm.state == .unknown) {
                focusSlot(app, idx, "menu-start");
            }
        },
        .stop => {
            if (vm.name) |nm| vmmSendFmt(app, "stop {s}\n", .{nm});
        },
        .reset => {
            if (vm.name) |nm| vmmSendFmt(app, "reset {s}\n", .{nm});
        },
        .config => openConfigModal(app, idx),
        .snapshot => vmOpSnapshot(app, idx),
        .restore_snap => vmOpRestoreSnap(app, idx),
        .clone_vm => vmOpClone(app, idx),
        .export_vm => vmOpExport(app, idx),
        .delete_vm => openDeleteModal(app, idx),
    }
}

fn drawContextMenu(app: *App) void {
    var items: [MENU_MAX_ITEMS]MenuItem = undefined;
    const n = menuItemsFor(app, &items);
    if (n == 0) return;
    const o = menuOrigin(app, n);
    const w = MENU_W;
    const h = menuHeightFor(n);
    const mx: u32 = @intCast(o.x);
    const my: u32 = @intCast(o.y);
    fillRect(app.canvas, app.cw, mx + 4, my + 4, w, h, 0xFF000000);
    fillRect(app.canvas, app.cw, mx, my, w, h, 0xFF1E2530);
    strokeRect(app, .{ .x = mx, .y = my, .w = w, .h = h }, 2, 0xFF7C8DA6);
    const hover: ?usize = if (pointerInRect(.{ .x = mx, .y = my, .w = w, .h = h }, app.ptr_x, app.ptr_y)) menuOrdinalAt(app, app.ptr_x, app.ptr_y) else null;
    for (0..n) |i| {
        const r = menuItemRect(app, n, i);
        const is_hover = hover != null and hover.? == i;
        fillRect(app.canvas, app.cw, r.x, r.y, r.w, r.h, if (is_hover) 0xFF334155 else 0xFF1E2530);
        if (is_hover) fillRect(app.canvas, app.cw, r.x, r.y, 3, r.h, 0xFF60A5FA);
        const lbl = fitTextPrefix(items[i].label, r.w - 12, 2);
        const tw = textWidth(lbl, 2);
        const tx = if (r.w > tw) r.x + (r.w - tw) / 2 else r.x + 4;
        const ty = if (r.h > 16) r.y + (r.h - 16) / 2 else r.y + 2;
        drawText(app, tx, ty, lbl, if (is_hover) 0xFFFFFFFF else 0xFFD1D9E6, 2);
    }
}

fn lerpColor(a: u32, b: u32, num: u32, den: u32) u32 {
    if (den == 0) return a;
    var out: u32 = 0xFF000000;
    const shifts = [_]u5{ 16, 8, 0 };
    for (shifts) |sh| {
        const ca = (a >> sh) & 0xFF;
        const cb = (b >> sh) & 0xFF;
        const v = (ca * (den - num) + cb * num) / den;
        out |= (v & 0xFF) << sh;
    }
    return out;
}

fn drawBackdrop(app: *App) void {
    const bands: u32 = 48;
    var i: u32 = 0;
    while (i < bands) : (i += 1) {
        const y = app.ch * i / bands;
        const y1 = app.ch * (i + 1) / bands;
        const col = lerpColor(0xFF101216, 0xFF0B101B, i, bands);
        if (app.gpu) gpuRect(app, 0, y, app.cw, y1 - y, col) else fillRect(app.canvas, app.cw, 0, y, app.cw, y1 - y, col);
    }
}

const TileAction = enum { fullscreen, toggle, config };
const TileHit = struct { idx: usize, act: TileAction };

fn tileActionRect(app: *const App, idx: usize, act_idx: usize) Rect {
    const tile = gridTileRect(app, idx);
    const w: u32 = 20;
    const gap: u32 = 4;
    const x = tile.x + tile.w - 8 - (3 - @as(u32, @intCast(act_idx))) * (w + gap);
    return .{ .x = x, .y = tile.y + 3, .w = w, .h = 20 };
}

fn tileActionAt(app: *const App, x: i32, y: i32) ?TileHit {
    if (app.modal != .none or app.layout_focus or app.menu_open) return null;
    if (tileAt(app, x, y)) |ti| {
        if (ti >= app.count) return null;
        for (0..3) |ai| {
            if (pointerInRect(tileActionRect(app, ti, ai), x, y)) {
                const act: TileAction = switch (ai) {
                    0 => .fullscreen,
                    1 => .toggle,
                    else => .config,
                };
                return .{ .idx = ti, .act = act };
            }
        }
    }
    return null;
}

fn drawDashedRect(app: *App, r: Rect, color: u32, dash: u32, gap: u32, thick: u32) void {
    var x = r.x;
    while (x < r.x + r.w) {
        const w = @min(dash, r.x + r.w - x);
        uiRect(app, x, r.y, w, thick, color);
        uiRect(app, x, r.y + r.h - thick, w, thick, color);
        x += dash + gap;
    }
    var y = r.y;
    while (y < r.y + r.h) {
        const h = @min(dash, r.y + r.h - y);
        uiRect(app, r.x, y, thick, h, color);
        uiRect(app, r.x + r.w - thick, y, thick, h, color);
        y += dash + gap;
    }
}

fn drawEmptyTile(app: *App, idx: usize, tile: Rect) void {
    const hover = pointerInRect(tile, app.ptr_x, app.ptr_y);
    uiRect(app, tile.x, tile.y, tile.w, tile.h, 0xFF12151B);
    const bc: u32 = if (hover) 0xFF60A5FA else 0xFF334155;
    drawDashedRect(app, tile, bc, 14, 7, 2);
    const cx = tile.x + tile.w / 2;
    const cy = tile.y + tile.h / 2;
    const box: u32 = 42;
    uiRect(app, cx -| box / 2, cy -| box / 2 + 4, box, box, if (hover) 0xFF172554 else 0xFF161E2E);
    uiStroke(app, .{ .x = cx -| box / 2, .y = cy -| box / 2 + 4, .w = box, .h = box }, 2, if (hover) 0xFF93C5FD else 0xFF475569);
    uiRect(app, cx -| 10, cy - 12, 20, 3, if (hover) 0xFFBFDBFE else 0xFF94A3B8);
    uiRect(app, cx -| 2, cy -| 20, 3, 20, if (hover) 0xFFBFDBFE else 0xFF94A3B8);
    var lb: [32]u8 = undefined;
    const lbl = std.fmt.bufPrint(&lb, "空位 {d}", .{idx + 1}) catch "空位";
    const tw = textWidth(lbl, 2);
    if (tw < tile.w) uiText(app, cx -| tw / 2, cy + 34, lbl, 0xFF9CA3AF, 2);
    const hint = "点击新建虚拟机";
    const hw = textWidth(hint, 1);
    if (hw < tile.w and tile.h > 120) uiText(app, cx -| hw / 2, cy + 60, hint, 0xFF64748B, 1);
}

fn drawTileBase(app: *App, idx: usize, tile: Rect, focused: bool) void {
    uiRect(app, tile.x, tile.y, tile.w, tile.h, 0xFF151B27);
    uiRect(app, tile.x + 2, tile.y + 2, tile.w - 4, tile.h - 4, 0xFF181F2D);
    const bw = baseBorderWidth(app);
    const border_color: u32 = if (focused) 0xFFFFFFFF else tile_border_colors[idx % tile_border_colors.len];
    const bwidth: u32 = if (focused) bw * 2 else bw;
    uiRect(app, tile.x, tile.y, tile.w, bwidth, border_color);
    uiRect(app, tile.x, tile.y + tile.h - bwidth, tile.w, bwidth, border_color);
    uiRect(app, tile.x, tile.y, bwidth, tile.h, border_color);
    uiRect(app, tile.x + tile.w - bwidth, tile.y, bwidth, tile.h, border_color);
}

fn drawSparkline(app: *App, x: u32, y: u32, w: u32, h: u32, slot: *const Slot) void {
    uiRect(app, x, y, w, h, 0xFF0A1020);
    uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, 0xFF263244);
    if (slot.mon_hist_len == 0) return;
    const n: u32 = slot.mon_hist_len;
    const bw: u32 = @max(1, (w - 4) / 16);
    const gap: u32 = if (bw > 1) 1 else 0;
    var i: u32 = 0;
    while (i < n and i < 16) : (i += 1) {
        const ring_idx: usize = (@as(usize, slot.mon_hist_pos) + 16 - @as(usize, n) + i) % 16;
        const v = slot.mon_hist[ring_idx];
        const bh: u32 = @max(1, (@as(u32, v) * (h - 4)) / 100);
        const bx = x + 2 + i * (bw + gap);
        if (bx + bw <= x + w - 1) uiRect(app, bx, y + h - 1 - bh, bw, bh, if (v > 85) 0xFFF59E0B else 0xFF60A5FA);
    }
}

fn tileStateColor(st: VmmState) u32 {
    return switch (st) {
        .running => 0xFF22C55E,
        .starting, .stopping => 0xFFF59E0B,
        .crashed => 0xFFEF4444,
        else => 0xFF94A3B8,
    };
}

fn drawTileIcon(app: *App, x: u32, y: u32, act: TileAction, col: u32) void {
    switch (act) {
        .fullscreen => {
            uiRect(app, x + 2, y + 2, 5, 2, col);
            uiRect(app, x + 2, y + 2, 2, 5, col);
            uiRect(app, x + 11, y + 2, 5, 2, col);
            uiRect(app, x + 14, y + 2, 2, 5, col);
            uiRect(app, x + 2, y + 14, 5, 2, col);
            uiRect(app, x + 2, y + 11, 2, 5, col);
            uiRect(app, x + 11, y + 14, 5, 2, col);
            uiRect(app, x + 14, y + 11, 2, 5, col);
        },
        .toggle => {
            uiRect(app, x + 5, y + 4, 8, 10, col);
            uiRect(app, x + 8, y + 6, 5, 6, 0xFF0E1624);
        },
        .config => {
            uiRect(app, x + 3, y + 5, 12, 2, col);
            uiRect(app, x + 3, y + 9, 12, 2, col);
            uiRect(app, x + 3, y + 13, 12, 2, col);
            uiRect(app, x + 6, y + 4, 2, 4, col);
            uiRect(app, x + 11, y + 8, 2, 4, col);
            uiRect(app, x + 7, y + 12, 2, 4, col);
        },
    }
}

fn drawTileOverlay(app: *App, idx: usize, tile: Rect) void {
    if (idx >= app.count) return;
    const vm = &app.vms[idx];
    const bw = baseBorderWidth(app);
    const hx = tile.x + bw;
    const hy = tile.y + bw;
    const iw = tile.w - 2 * bw;
    const hover = pointerInRect(tile, app.ptr_x, app.ptr_y);
    const hdr_h: u32 = 26;
    const st_col = tileStateColor(vm.state);

    // header bar
    uiRect(app, hx, hy, iw, hdr_h, 0xFF0D1524);
    uiRect(app, hx, hy + hdr_h - 1, iw, 1, 0xFF24324A);
    uiRect(app, hx + 6, hy + 5, 20, 16, tile_border_colors[idx % tile_border_colors.len]);
    var nb: [4]u8 = undefined;
    const ns = std.fmt.bufPrint(&nb, "{d}", .{idx + 1}) catch "?";
    uiText(app, hx + 6 + (if (20 > textWidth(ns, 1)) (20 - textWidth(ns, 1)) / 2 else 0), hy + 8, ns, 0xFFFFFFFF, 1);
    const name = vm.name orelse "VM";
    uiText(app, hx + 32, hy + 5, fitTextPrefix(name, iw / 2, 2), 0xFFF8FAFC, 2);
    var name_w = textWidth(name, 2);
    if (name_w > iw / 2) name_w = iw / 2;
    const sx = hx + 38 + name_w;
    if (sx + 70 < hx + iw - 92) {
        uiRect(app, sx, hy + 10, 7, 7, st_col);
        uiText(app, sx + 11, hy + 7, stateLabel(vm.state), 0xFFCBD5E1, 1);
    }
    if (hover) {
        for (0..3) |ai| {
            const ar = tileActionRect(app, idx, ai);
            const hact = pointerInRect(ar, app.ptr_x, app.ptr_y);
            uiRect(app, ar.x, ar.y, ar.w, ar.h, if (hact) 0xFF334155 else 0xFF1B2740);
            uiStroke(app, ar, 1, if (hact) 0xFF93C5FD else 0xFF475569);
            const act: TileAction = switch (ai) { 0 => .fullscreen, 1 => .toggle, else => .config };
            drawTileIcon(app, ar.x + 1, ar.y + 1, act, if (hact) 0xFFFFFFFF else 0xFFCBD5E1);
        }
    } else if (vm.os_len > 0) {
        const osw = textWidth(vm.os_label[0..vm.os_len], 1);
        if (osw + 12 < iw) uiText(app, hx + iw - osw - 8, hy + 8, vm.os_label[0..vm.os_len], 0xFF94A3B8, 1);
    }

    // footer bar
    const ftr_h: u32 = if (tile.h >= 220) 40 else 34;
    const fy = tile.y + tile.h - bw - ftr_h;
    uiRect(app, hx, fy, iw, ftr_h, 0xFF0D1524);
    uiRect(app, hx, fy, iw, 1, 0xFF24324A);

    var line: [160]u8 = undefined;
    const mem_mb: u32 = if (vm.mem_mb > 0) vm.mem_mb else 0;
    var mem_s: []const u8 = "-";
    if (mem_mb >= 1024 and mem_mb % 1024 == 0) {
        mem_s = std.fmt.bufPrint(&line, "{d}G", .{mem_mb / 1024}) catch "-";
    } else if (mem_mb > 0) {
        mem_s = std.fmt.bufPrint(&line, "{d}M", .{mem_mb}) catch "-";
    }
    var r1: [160]u8 = undefined;
    var s1: []const u8 = "";
    const vcpus: u32 = if (vm.vcpus > 0) vm.vcpus else 1;
    const dif: []const u8 = if (vm.disk_if_len > 0) vm.disk_if[0..vm.disk_if_len] else "ide";
    const net: []const u8 = if (vm.net_mode_len > 0) vm.net_mode[0..vm.net_mode_len] else "none";
    if (vm.guest_ip_len > 0) {
        s1 = std.fmt.bufPrint(&r1, "{s} · {d}C · {s} · {s} · {s}", .{ mem_s, vcpus, dif, net, vm.guest_ip[0..vm.guest_ip_len] }) catch "";
    } else {
        s1 = std.fmt.bufPrint(&r1, "{s} · {d}C · {s} · {s}", .{ mem_s, vcpus, dif, net }) catch "";
    }
    const spark_w: u32 = if (iw >= 300) 52 else 36;
    const text_max = if (iw > spark_w + 20) iw - spark_w - 22 else iw - 12;
    uiText(app, hx + 8, fy + 4, fitTextPrefix(s1, text_max, 1), 0xFFCBD5E1, 1);
    var r2: [160]u8 = undefined;
    var s2: []const u8 = "";
    if (vm.state == .running or vm.state == .starting) {
        const rss_m = vm.mon_rss_kb / 1024;
        s2 = std.fmt.bufPrint(&r2, "CPU {d}% · MEM {d}M · IO {d}K/s", .{ vm.mon_cpu_pct, rss_m, vm.mon_io_kbps }) catch "";
    } else {
        s2 = std.fmt.bufPrint(&r2, "状态: {s} · 双击全屏", .{stateLabel(vm.state)}) catch "";
    }
    uiText(app, hx + 8, fy + 19, fitTextPrefix(s2, text_max, 1), 0xFF94A3B8, 1);
    if (iw >= 280) drawSparkline(app, hx + iw - spark_w - 8, fy + 12, spark_w, 18, vm);

    // no-frame center overlay (dmabuf VMs keep pixels=null but have a GPU texture)
    if (!vm.has_frame or (!vm.dmabuf and vm.pixels == null)) {
        const cx = tile.x + tile.w / 2;
        const cy = tile.y + tile.h / 2;
        const msg: []const u8 = switch (vm.state) {
            .running => "等待画面…",
            .starting => "正在启动…",
            .stopped => "已停止 · 右上角 ▶ 启动",
            .crashed => "异常 · 查看日志",
            else => "等待连接…",
        };
        const mw = textWidth(msg, 2);
        const box_w = if (mw + 32 < iw) mw + 32 else iw - 16;
        const bx = cx -| box_w / 2;
        const by = cy - 16;
        uiRect(app, bx, by, box_w, 36, 0xFF0D1524);
        uiStroke(app, .{ .x = bx, .y = by, .w = box_w, .h = 36 }, 1, st_col);
        const tw = textWidth(msg, 2);
        if (tw < box_w) uiText(app, bx + (box_w - tw) / 2, by + 10, msg, st_col, 2);
    }
}

fn executeTileAction(app: *App, hit: TileHit) void {
    const idx = hit.idx;
    if (idx >= app.count) return;
    app.last_click_tile = null;
    const name = app.vms[idx].name orelse return;
    switch (hit.act) {
        .fullscreen => {
            focusSlot(app, idx, "tile-action");
            setFullscreen(app, true);
        },
        .toggle => {
            const st = app.vms[idx].state;
            if (st == .running or st == .starting) {
                vmmSendFmt(app, "stop {s}\n", .{name});
                setStatus(app, "正在停止虚拟机...");
                logEvent(app, 0, "停止 {s}", .{name});
            } else {
                vmmSendFmt(app, "start {s}\n", .{name});
                setStatus(app, "正在启动虚拟机...");
                logEvent(app, 0, "启动 {s}", .{name});
            }
        },
        .config => {
            openConfigModal(app, idx);
        },
    }
}

fn drawPlaceholder(app: *App, area: Rect, state: VmmState) void {
    if (area.w == 0 or area.h == 0) return;
    const col: u32 = switch (state) {
        .stopped, .unknown => 0xFF6B7280,
        .starting, .running => 0xFFF59E0B,
        .stopping => 0xFFF97316,
        .crashed => 0xFFEF4444,
    };
    const bw: u32 = @max(6, area.w / 6);
    const bh: u32 = @max(8, area.h / 14);
    const bx = area.x + (area.w - bw) / 2;
    const by = area.y + (area.h - bh) / 2;
    fillRect(app.canvas, app.cw, bx, by, bw, bh, col);
}

fn composite(app: *App) void {
    const W = app.cw;
    const H = app.ch;
    drawBackdrop(app);

    if (app.layout_focus) {
        const idx = app.focused;
        if (idx < app.count) {
            const vm = &app.vms[idx];
            if (vmDisplayRect(app, idx)) |dr| {
                drawScaledNearest(app.canvas, W, dr.x, dr.y, dr.w, dr.h, vm.pixels.?, vm.width, vm.height, vm.stride, vm.flip_x, vm.flip_y);
            } else {
                drawPlaceholder(app, .{ .x = 0, .y = 0, .w = W, .h = H }, vm.state);
                var lbuf: [96]u8 = undefined;
                const name = vm.name orelse "VM?";
                const l1 = std.fmt.bufPrint(&lbuf, "{s}  {s}", .{ name, stateLabel(vm.state) }) catch "";
                const tw = textWidth(l1, 3);
                if (tw < W) drawText(app, (W - tw) / 2, H / 2 - 64, l1, 0xFFE5E7EB, 3);
                const hint = "按 Host+0 或 ESC 返回网格";
                const tw2 = textWidth(hint, 2);
                if (tw2 < W) drawText(app, (W - tw2) / 2, H / 2 + 24, hint, 0xFF9CA3AF, 2);
            }
        }
        if (app.modal != .none) drawModal(app);
        drawCursor(app);
        return;
    }

    const bw = baseBorderWidth(app);
    for (0..GRID_SLOTS) |i| {
        const tile = gridTileRect(app, i);
        if (i >= app.count) {
            drawEmptyTile(app, i, tile);
            continue;
        }
        const vm = &app.vms[i];
        const focused = i == app.focused;
        drawTileBase(app, i, tile, focused);
        const inner = insetRect(tile, bw);
        if (!vm.has_frame or vm.pixels == null) {
            drawPlaceholder(app, inner, vm.state);
        } else if (vmDisplayRect(app, i)) |dr| {
            drawScaledNearest(app.canvas, W, dr.x, dr.y, dr.w, dr.h, vm.pixels.?, vm.width, vm.height, vm.stride, vm.flip_x, vm.flip_y);
        }
        drawTileOverlay(app, i, tile);
    }
    drawSidebar(app);
    drawContextMenu(app);
    if (app.modal != .none) drawModal(app);
    drawCursor(app);
}

fn writePpm(path_z: [*:0]const u8, canvas: []const u8, w: u32, h: u32) void {
    const f = c.fopen(path_z, "wb") orelse {
        std.debug.print("ppm: fopen failed\n", .{});
        return;
    };
    defer _ = c.fclose(f);
    var hdr: [64]u8 = undefined;
    const hdr_s = std.fmt.bufPrint(&hdr, "P6\n{d} {d}\n255\n", .{ w, h }) catch return;
    _ = c.fwrite(hdr_s.ptr, 1, hdr_s.len, f);
    const row_len = @as(usize, w) * 3;
    const row = c.malloc(row_len) orelse return;
    defer c.free(row);
    const rgb: [*]u8 = @ptrCast(row);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const src = canvas.ptr + @as(usize, y) * @as(usize, w) * 4;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            rgb[x * 3 + 0] = src[x * 4 + 2];
            rgb[x * 3 + 1] = src[x * 4 + 1];
            rgb[x * 3 + 2] = src[x * 4 + 0];
        }
        _ = c.fwrite(row, 1, row_len, f);
    }
    std.debug.print("ppm: wrote {s} ({d}x{d})\n", .{ path_z, w, h });
}

// ---------- QEMU display listener callbacks ----------

/// In fullscreen mode only the focused VM's display is accepted; background
/// VM frames/mouse/cursor events are discarded before any pixel copy/upload.
fn slotDisplayAccepted(vm: *const Slot) bool {
    const app = g_app orelse return true;
    return !app.layout_focus or vm.index == app.focused;
}

fn slotGuestCursorAccepted(vm: *const Slot) bool {
    const app = g_app orelse return false;
    // 3x3 grid: never accept guest pointer/cursor events; only the grid
    // pointer exists.  Fullscreen: only the focused guest's pointer.
    return app.layout_focus and vm.index == app.focused;
}

fn syncDisplayAccept(app: *App) void {
    for (0..app.count) |i| {
        const d = app.vms[i].display orelse continue;
        const frame_ok: c_int = if (!app.layout_focus or i == app.focused) 1 else 0;
        const cursor_ok: c_int = if (app.layout_focus and i == app.focused) 1 else 0;
        c.zdisplay_set_accept(d, frame_ok);
        c.zdisplay_set_cursor_accept(d, cursor_ok);
    }
}

fn onScanout(ud: ?*anyopaque, width: u32, height: u32, stride: u32, fmt: u32, data: [*c]const u8, len: usize) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotDisplayAccepted(vm)) return;
    // 2D scanout takes over from a previously imported GL dmabuf
    if (vm.dmabuf) releaseDmabuf(vm);
    const need: usize = @as(usize, stride) * @as(usize, height);
    if (need == 0) return;
    if (need > vm.cap) {
        const p = c.realloc(vm.pixels, need);
        if (p == null) {
            std.debug.print("vm{d}: realloc {d} failed\n", .{ vm.index, need });
            return;
        }
        vm.pixels = @ptrCast(p);
        vm.cap = need;
    }
    vm.width = width;
    vm.height = height;
    vm.stride = stride;
    vm.fmt = fmt;
    if (data != null and len > 0) {
        const n = @min(need, len);
        _ = c.memcpy(vm.pixels.?, data, n);
        if (n < need) _ = c.memset(@ptrCast(vm.pixels.? + n), 0, need - n);
    }
    vm.has_frame = true;
    vm.dirty = true;
    vm.gpu_dirty = true;
    vm.dirty_x0 = 0;
    vm.dirty_y0 = 0;
    vm.dirty_x1 = width;
    vm.dirty_y1 = height;
    vm.scanout_count += 1;
    if (vm.scanout_count <= 2) {
        std.debug.print("vm{d}: scanout {d}x{d} stride={d} fmt=0x{x:0>8} len={d}\n", .{ vm.index, width, height, stride, fmt, len });
    }
}

fn onUpdate(ud: ?*anyopaque, x: i32, y: i32, width: i32, height: i32, stride: u32, fmt: u32, data: [*c]const u8, len: usize) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotDisplayAccepted(vm)) return;
    if (!vm.has_frame or vm.pixels == null or data == null or len == 0) return;
    if (width <= 0 or height <= 0) return;
    const bits: u32 = (fmt >> 24) & 0xFF;
    const bpp: usize = if (bits == 0) 4 else bits / 8;
    if (bpp == 0) return;

    var x0: i32 = x;
    var y0: i32 = y;
    var x1: i32 = x + width;
    var y1: i32 = y + height;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    const vw: i32 = @intCast(vm.width);
    const vh: i32 = @intCast(vm.height);
    if (x1 > vw) x1 = vw;
    if (y1 > vh) y1 = vh;
    if (x0 >= x1 or y0 >= y1) return;

    const cw: usize = @intCast(x1 - x0);
    const ch: usize = @intCast(y1 - y0);
    const src_x0: usize = @intCast(x0 - x);
    const src_y0: usize = @intCast(y0 - y);

    var row: usize = 0;
    while (row < ch) : (row += 1) {
        const src_off = (src_y0 + row) * @as(usize, stride) + src_x0 * bpp;
        if (src_off + cw * bpp > len) break;
        const dst_off = (@as(usize, @intCast(y0)) + row) * @as(usize, vm.stride) + @as(usize, @intCast(x0)) * bpp;
        _ = c.memcpy(vm.pixels.? + dst_off, data + src_off, cw * bpp);
    }
    vm.update_count += 1;
    noteFrameUpdate(vm);
    vm.dirty = true;
    vm.gpu_dirty = true;
    dirtyUnion(vm, @intCast(x0), @intCast(y0), @intCast(x1), @intCast(y1));
}

fn noteFrameUpdate(vm: *Slot) void {
    const t = nowMs();
    if (vm.cursor_park_seen) {
        // Once the guest driver has parked its hardware sprite at (0,0), the
        // framebuffer owns the real software cursor for the rest of this
        // fullscreen session.  Keep the hw sprite suppressed permanently;
        // toggling it based on frame-update timing made the cursor alternate
        // between the DWM software cursor and a stale hw overlay (visible as
        // shaking/jumping when motion paused briefly).
        vm.cursor_soft = true;
    }
    vm.prev_upd_ms = vm.last_upd_ms;
    vm.last_upd_ms = t;
}

fn dirtyUnion(vm: *Slot, x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (vm.dirty_x1 <= vm.dirty_x0 or vm.dirty_y1 <= vm.dirty_y0) {
        vm.dirty_x0 = x0;
        vm.dirty_y0 = y0;
        vm.dirty_x1 = x1;
        vm.dirty_y1 = y1;
        return;
    }
    vm.dirty_x0 = @min(vm.dirty_x0, x0);
    vm.dirty_y0 = @min(vm.dirty_y0, y0);
    vm.dirty_x1 = @max(vm.dirty_x1, x1);
    vm.dirty_y1 = @max(vm.dirty_y1, y1);
}

fn releaseDmabuf(vm: *Slot) void {
    if (vm.dmabuf_tex != 0) {
        if (g_app) |a| {
            if (a.gpu) c.zgpu_texture_destroy(vm.dmabuf_tex);
        }
        vm.dmabuf_tex = 0;
    }
    vm.dmabuf = false;
}

fn onDmabuf(ud: ?*anyopaque, fd: c_int, width: u32, height: u32, stride: u32, fourcc: u32, modifier: u64, y0_top: c_int) callconv(.c) c_int {
    const app = g_app orelse return 0;
    if (!app.gpu or fd < 0 or width == 0 or height == 0) return 0;
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotDisplayAccepted(vm)) return 0;
    const tex = c.zgpu_import_dmabuf(fd, @intCast(width), @intCast(height), @intCast(stride), fourcc, modifier, 0);
    if (tex <= 0) return 0;
    releaseDmabuf(vm);
    vm.dmabuf_tex = tex;
    vm.dmabuf = true;
    vm.dmabuf_flip_y = y0_top != 0;
    vm.width = width;
    vm.height = height;
    vm.stride = stride;
    vm.fmt = 0x20020888;
    vm.has_frame = true;
    vm.dirty = true;
    vm.scanout_count += 1;
    if (vm.scanout_count <= 2) {
        std.debug.print("vm{d}: dmabuf imported as GL texture {d}x{d} stride={d} fourcc=0x{x:0>8} mod=0x{x} y0_top={d} tex={d}\n", .{ vm.index, width, height, stride, fourcc, modifier, y0_top, tex });
    }
    return 1;
}

fn onDmabufUpdate(ud: ?*anyopaque, x: i32, y: i32, width: i32, height: i32) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotDisplayAccepted(vm)) return;
    if (!vm.dmabuf or width <= 0 or height <= 0) return;
    if (x < 0 or y < 0) return;
    vm.update_count += 1;
    noteFrameUpdate(vm);
    vm.dirty = true;
}

fn onDisable(ud: ?*anyopaque) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotDisplayAccepted(vm)) return;
    releaseDmabuf(vm);
    vm.has_frame = false;
    vm.dirty = true;
}

fn onMouseSet(ud: ?*anyopaque, x: i32, y: i32, on: i32) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotGuestCursorAccepted(vm)) return;
    if (g_app) |a| monLog(a, "MS vm={d} x={d} y={d} on={d} park={} soft={} on_now={} upd={d}", .{ vm.index, x, y, on, vm.cursor_park_seen, vm.cursor_soft, vm.cursor_on, vm.last_upd_ms });
    // Older VioGpuDod drivers (<=100.94.104.24800) ignore the DXGK
    // Visible=FALSE flag and park the hardware sprite at (0,0) with
    // resource_id != 0.  Windows then composites a software cursor into the
    // primary surface (e.g. DWM desktop), leaving a stationary duplicate at
    // the top-left corner.  Treat (0,0) with on=1 as hidden and remember
    // that this guest uses a framebuffer software cursor: later non-(0,0)
    // MouseSet events (triggered e.g. by the Windows busy cursor during USB
    // hotplug or pointer-shape changes) must not re-enable the redundant
    // hardware sprite, otherwise both pointers jump around.
    const parked = x == 0 and y == 0 and on != 0;
    if (parked) {
        vm.cursor_park_seen = true;
        vm.cursor_soft = true;
    }
    if (on != 0 and !parked and vm.cursor_park_seen) {
        // Sticky software-cursor mode: never let a transient non-(0,0)
        // MouseSet re-enable the parked hardware sprite.  This avoids the
        // two-cursor flicker/jump when the framebuffer briefly stops updating.
        vm.cursor_soft = true;
    }
    const vis = on != 0 and !parked and !vm.cursor_soft;
    if (x != vm.cursor_x or y != vm.cursor_y or vis != vm.cursor_on) vm.cursor_moved = true;
    vm.cursor_x = x;
    vm.cursor_y = y;
    vm.cursor_on = vis;
    if (vm.cursor_events < 6) {
        vm.cursor_events += 1;
        std.debug.print("vm{d}: mouse_set x={d} y={d} on={d}\n", .{ vm.index, x, y, on });
    }
}

fn onCursorDefine(ud: ?*anyopaque, w: i32, h: i32, hx: i32, hy: i32, data: [*c]const u8, len: usize) callconv(.c) void {
    const vm: *Slot = @ptrCast(@alignCast(ud.?));
    if (!slotGuestCursorAccepted(vm)) return;
    if (w <= 0 or h <= 0 or w > CURSOR_MAX or h > CURSOR_MAX or data == null) return;
    const cw: u32 = @intCast(w);
    const ch: u32 = @intCast(h);
    const need: usize = @as(usize, cw) * @as(usize, ch) * 4;
    if (len < need) return;
    if (vm.cursor_data == null) {
        const p = c.malloc(CURSOR_BYTES);
        if (p == null) return;
        vm.cursor_data = @ptrCast(p);
    }
    @memcpy(vm.cursor_data.?[0..need], data[0..need]);
    vm.cursor_w = cw;
    vm.cursor_h = ch;
    vm.cursor_hx = hx;
    vm.cursor_hy = hy;
    vm.cursor_defined = true;
    vm.cursor_upload = true;
    vm.dirty = true;
    if (vm.cursor_events < 6) {
        vm.cursor_events += 1;
        std.debug.print("vm{d}: cursor_define {d}x{d} hot=({d},{d})\n", .{ vm.index, w, h, hx, hy });
    }
}

// ---------- DRM / KMS output ----------

fn findMode(conn: [*c]c.drmModeConnector, req_w: u32, req_h: u32) ?c.drmModeModeInfo {
    const n: usize = @intCast(conn.*.count_modes);
    if (req_w == 0 or req_h == 0) {
        // Auto: use EDID preferred (native) mode, then 1920x1080, then first mode.
        for (0..n) |i| {
            const md = conn.*.modes[i];
            if ((md.type & c.DRM_MODE_TYPE_PREFERRED) != 0) return md;
        }
        for (0..n) |i| {
            const md = conn.*.modes[i];
            if (md.hdisplay == 1920 and md.vdisplay == 1080) return md;
        }
        return conn.*.modes[0];
    }
    for (0..n) |i| {
        const md = conn.*.modes[i];
        if (md.hdisplay == req_w and md.vdisplay == req_h) return md;
    }
    for (0..n) |i| {
        const md = conn.*.modes[i];
        if (md.hdisplay == 1920 and md.vdisplay == 1080) return md;
    }
    for (0..n) |i| {
        const md = conn.*.modes[i];
        if ((md.type & c.DRM_MODE_TYPE_PREFERRED) != 0) return md;
    }
    return conn.*.modes[0];
}

fn drmInit(arena: std.mem.Allocator, path_z: [*:0]const u8, req_w: u32, req_h: u32) ?*Drm {
    const fd = c.open(path_z, c.O_RDWR | c.O_CLOEXEC);
    if (fd < 0) {
        std.debug.print("drm: open {s} failed\n", .{path_z});
        return null;
    }
    if (c.drmSetMaster(fd) != 0) {
        std.debug.print("drm: warning: drmSetMaster failed\n", .{});
    }
    const res = c.drmModeGetResources(fd);
    if (res == null) {
        std.debug.print("drm: drmModeGetResources failed\n", .{});
        _ = c.close(fd);
        return null;
    }
    defer c.drmModeFreeResources(res);

    var conn_id: u32 = 0;
    var crtc_id: u32 = 0;
    var mode: c.drmModeModeInfo = undefined;
    var found = false;

    const nconn: usize = @intCast(res.*.count_connectors);
    for (0..nconn) |ci| {
        const cid = res.*.connectors[ci];
        const conn = c.drmModeGetConnector(fd, cid);
        if (conn == null) continue;
        defer c.drmModeFreeConnector(conn);
        if (conn.*.connection != c.DRM_MODE_CONNECTED or conn.*.count_modes == 0) continue;
        const md = findMode(conn, req_w, req_h) orelse continue;
        var cc: u32 = 0;
        if (conn.*.encoder_id != 0) {
            const enc = c.drmModeGetEncoder(fd, conn.*.encoder_id);
            if (enc != null) {
                cc = enc.*.crtc_id;
                c.drmModeFreeEncoder(enc);
            }
        }
        if (cc == 0 and res.*.count_crtcs > 0) cc = res.*.crtcs[0];
        if (cc == 0) continue;
        conn_id = cid;
        crtc_id = cc;
        mode = md;
        found = true;
        break;
    }
    if (!found) {
        std.debug.print("drm: no connected connector with usable mode\n", .{});
        _ = c.close(fd);
        return null;
    }

    const d = arena.create(Drm) catch {
        _ = c.close(fd);
        return null;
    };
    d.* = .{
        .fd = fd,
        .crtc_id = crtc_id,
        .conn_id = conn_id,
        .width = mode.hdisplay,
        .height = mode.vdisplay,
        .mode = mode,
    };
    std.debug.print("drm: {s} connector={d} crtc={d} mode={d}x{d}\n", .{ path_z, conn_id, crtc_id, d.width, d.height });

    for (0..2) |i| {
        var handle: u32 = 0;
        var pitch: u32 = 0;
        var size: u64 = 0;
        const rc = c.drmModeCreateDumbBuffer(fd, d.width, d.height, 32, 0, &handle, &pitch, &size);
        if (rc != 0) {
            std.debug.print("drm: create dumb failed rc={d}\n", .{rc});
            return null;
        }
        var offset: u64 = 0;
        const rc2 = c.drmModeMapDumbBuffer(fd, handle, &offset);
        if (rc2 != 0) {
            std.debug.print("drm: map dumb failed rc={d}\n", .{rc2});
            return null;
        }
        const p = c.mmap(null, @intCast(size), c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, @intCast(offset));
        if (@intFromPtr(p) == std.math.maxInt(usize)) {
            std.debug.print("drm: mmap dumb failed\n", .{});
            return null;
        }
        var fb_id: u32 = 0;
        const rc3 = c.drmModeAddFB(fd, d.width, d.height, 24, 32, pitch, handle, &fb_id);
        if (rc3 != 0) {
            std.debug.print("drm: addfb failed rc={d}\n", .{rc3});
            return null;
        }
        d.handle[i] = handle;
        d.pitch[i] = pitch;
        d.fb[i] = fb_id;
        d.map[i] = @ptrCast(p);
        d.map_size[i] = @intCast(size);
    }

    const rc = c.drmModeSetCrtc(fd, d.crtc_id, d.fb[0], 0, 0, &d.conn_id, 1, &d.mode);
    if (rc != 0) {
        std.debug.print("drm: SetCrtc failed rc={d}\n", .{rc});
        return null;
    }
    std.debug.print("drm: mode set OK, pitch={d}\n", .{d.pitch[0]});
    return d;
}

fn pageFlipHandler(fd: c_int, sequence: c_uint, tv_sec: c_uint, tv_usec: c_uint, user_data: ?*anyopaque) callconv(.c) void {
    _ = fd;
    _ = sequence;
    _ = tv_sec;
    _ = tv_usec;
    if (user_data) |p| {
        const d: *Drm = @ptrCast(@alignCast(p));
        d.flip_done = true;
    }
}

fn drmPresent(app: *App, d: *Drm) void {
    const back: u1 = if (d.front == 0) 1 else 0;
    if (d.map[back]) |m| {
        const row_bytes = @as(usize, d.width) * 4;
        const canvas_stride = @as(usize, app.cw) * 4;
        var y: u32 = 0;
        while (y < d.height) : (y += 1) {
            _ = c.memcpy(m + @as(usize, y) * @as(usize, d.pitch[back]), app.canvas.ptr + @as(usize, y) * canvas_stride, row_bytes);
        }
    }
    var evctx: c.drmEventContext = std.mem.zeroes(c.drmEventContext);
    evctx.version = c.DRM_EVENT_CONTEXT_VERSION;
    evctx.page_flip_handler = pageFlipHandler;
    d.flip_done = false;
    const rc = c.drmModePageFlip(d.fd, d.crtc_id, d.fb[back], c.DRM_MODE_PAGE_FLIP_EVENT, d);
    if (rc != 0) {
        if (!d.flip_err_logged) {
            std.debug.print("drm: page flip failed rc={d}\n", .{rc});
            d.flip_err_logged = true;
        }
        return;
    }
    var pfd: c.struct_pollfd = .{ .fd = d.fd, .events = c.POLLIN, .revents = 0 };
    var tries: u32 = 0;
    while (!d.flip_done and tries < 20) : (tries += 1) {
        const pr = c.poll(&pfd, 1, 20);
        if (pr > 0) {
            _ = c.drmHandleEvent(d.fd, &evctx);
        }
    }
    if (!d.flip_done) {
        d.flip_timeouts += 1;
        if (d.flip_timeouts == 1) {
            std.debug.print("drm: warning: page flip event timeout\n", .{});
        }
    } else {
        d.flips += 1;
    }
    d.front = back;
}

// ---------- input: evdev ----------

const INPUT_KEY_BITS_BYTES: usize = 96; // (KEY_MAX + 8) / 8 for KEY_MAX=0x2ff

fn bitIsSet(bits: []const u8, bit: u32) bool {
    const byte = bit / 8;
    if (byte >= bits.len) return false;
    return (bits[byte] & (@as(u8, 1) << @intCast(bit % 8))) != 0;
}

fn monLog(app: *App, comptime fmt: []const u8, args: anytype) void {
    if (!app.input_mon or app.mon_count >= 50000) return;
    app.mon_count += 1;
    std.debug.print("MON " ++ fmt ++ "\n", args);
}

fn classifyInput(fd: c_int) u8 {
    var evbits: [8]u8 = @splat(0);
    if (c.zvmm_evdev_evbits(fd, @ptrCast(&evbits), evbits.len) < 0) return 0;
    var keys: [INPUT_KEY_BITS_BYTES]u8 = @splat(0);
    if (c.zvmm_evdev_keybits(fd, @ptrCast(&keys), keys.len) < 0) return 0;
    var rels: [8]u8 = @splat(0);
    _ = c.zvmm_evdev_relbits(fd, @ptrCast(&rels), rels.len);

    const has_btns = bitIsSet(&keys, c.BTN_LEFT) or bitIsSet(&keys, c.BTN_RIGHT) or bitIsSet(&keys, c.BTN_MIDDLE);
    const has_rel = bitIsSet(&rels, c.REL_X) and bitIsSet(&rels, c.REL_Y);
    if (has_btns and has_rel) return 2; // relative mouse
    if (bitIsSet(&keys, c.KEY_A) and bitIsSet(&keys, c.KEY_ENTER)) return 1; // keyboard
    return 0;
}

fn onInputReady(ud: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ud.?));
    pollInputs(app);
}

fn addInputFd(app: *App, fd: c_int, path: []const u8) void {
    var slot: usize = app.in_count;
    for (0..app.in_fds.len) |i| {
        if (app.in_fds[i] < 0) { slot = i; break; }
    }
    if (slot >= app.in_fds.len) {
        _ = c.close(fd);
        return;
    }
    if (slot == app.in_count) app.in_count += 1;
    if (c.zvmm_evdev_grab(fd) < 0) {
        std.debug.print("input: EVIOCGRAB failed for {s}\n", .{path});
    }
    app.in_fds[slot] = fd;
    app.in_paths[slot] = path;
    const ik = classifyInput(fd);
    app.in_kinds[slot] = ik;
    monLog(app, "ADD {s} kind={d}", .{ path, ik });
    // Wake the main loop as soon as an input event is readable instead of
    // waiting up to one 8 ms UI tick; hotkeys/typing/mouse clicks are sent to
    // the guest with minimal latency while the periodic tick remains fallback.
    c.zmain_add_fd(fd, onInputReady, app);
    std.debug.print("input: opened+grabbed {s} (kind={d})\n", .{ path, ik });
}

fn openInputPath(app: *App, path_z: [*:0]const u8, path_owned: []const u8) bool {
    const fd = c.open(path_z, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) {
        std.debug.print("input: cannot open {s}\n", .{path_owned});
        return false;
    }
    addInputFd(app, fd, path_owned);
    return true;
}

fn scanInputs(app: *App) void {
    // Drop stale input fds whose device node disappeared (USB reset/replug or
    // transient virtual input devices).  Without this, a re-created eventN
    // path was considered "seen" forever and the new device was never grabbed.
    for (0..app.in_count) |k| {
        const p = app.in_paths[k] orelse continue;
        if (c.zvmm_path_exists(p.ptr) != 1) {
            if (app.in_fds[k] >= 0) _ = c.close(app.in_fds[k]);
            app.in_fds[k] = -1;
            app.in_paths[k] = null;
            app.in_kinds[k] = 0;
        }
    }
    const dir = c.opendir("/dev/input");
    if (dir == null) return;
    defer _ = c.closedir(dir);
    while (true) {
        const ent = c.readdir(dir);
        if (ent == null) break;
        const name_ptr: [*]const u8 = @ptrCast(&ent.*.d_name);
        var nlen: usize = 0;
        while (nlen < 256 and name_ptr[nlen] != 0) nlen += 1;
        const name = name_ptr[0..nlen];
        if (!std.mem.startsWith(u8, name, "event")) continue;

        var pbuf: [64]u8 = undefined;
        const path = fmtZ(&pbuf, "/dev/input/{s}", .{name}) orelse continue;
        var seen = false;
        for (0..app.in_count) |k| {
            if (app.in_paths[k]) |p| {
                if (std.mem.eql(u8, p, path)) {
                    seen = true;
                    break;
                }
            }
        }
        if (seen) continue;
        if (app.in_count >= app.in_fds.len) {
            var has_free = false;
            for (0..app.in_fds.len) |k| if (app.in_fds[k] < 0) { has_free = true; break; };
            if (!has_free) continue;
        }

        const fd = c.open(path.ptr, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
        if (fd < 0) continue;
        if (classifyInput(fd) != 0) {
            const owned = app.arena.dupeSentinel(u8, path, 0) catch {
                _ = c.close(fd);
                continue;
            };
            addInputFd(app, fd, owned);
        } else {
            _ = c.close(fd);
        }
    }
}

// ---------- input: routing, hotkeys, focus ----------

fn logFocus(app: *App, reason: []const u8) void {
    std.debug.print("input: {s} -> focused=vm{d} layout={s}\n", .{ reason, app.focused, if (app.layout_focus) "focus" else "grid" });
}

fn sendPointerAbsNow(app: *App) void {
    // Pointer ownership is exclusive: in the 3x3 grid the host/UI pointer owns
    // the mouse and must never move or click the guest pointer.  Only a
    // fullscreen VM receives absolute pointer updates.
    if (!app.layout_focus) return;
    if (app.modal != .none or app.menu_open) return;
    if (app.ptr_x < 0 or app.ptr_y < 0) return;
    const idx = app.focused;
    if (idx >= app.count) return;
    const vm = &app.vms[idx];
    const disp = vm.display orelse return;
    if (vm.width == 0 or vm.height == 0) return;
    const rect = vmDisplayRect(app, idx) orelse return;

    if (app.modal != .none or app.menu_open) return;
    const inside = pointerInRect(rect, app.ptr_x, app.ptr_y);
    if (!app.layout_focus and !inside) return;

    const rx: i32 = @max(0, @min(@as(i32, @intCast(rect.w)) - 1, app.ptr_x - @as(i32, @intCast(rect.x))));
    const ry: i32 = @max(0, @min(@as(i32, @intCast(rect.h)) - 1, app.ptr_y - @as(i32, @intCast(rect.y))));
    var gx: u32 = @intCast((@as(u64, @intCast(rx)) * vm.width) / rect.w);
    var gy: u32 = @intCast((@as(u64, @intCast(ry)) * vm.height) / rect.h);
    if (vm.flip_x) gx = vm.width - 1 - @min(gx, vm.width - 1);
    if (vm.flip_y) gy = vm.height - 1 - @min(gy, vm.height - 1);
    monLog(app, "ABS_SEND vm={d} ptr={d},{d} -> {d},{d}", .{ vm.index, app.ptr_x, app.ptr_y, @min(gx, vm.width - 1), @min(gy, vm.height - 1) });
    _ = c.zdisplay_mouse_abs(disp, @min(gx, vm.width - 1), @min(gy, vm.height - 1));
}

/// Coalesce high-rate mouse motion (gaming mice can emit 1000 Hz) into at most
/// one SetAbsPosition per ~8 ms, always sending the latest host position.  This
/// prevents QEMU/D-Bus input queues from replaying a backlog of stale positions
/// after the physical mouse stops (which looks like the guest cursor jumping).
fn onPointerUpdate(app: *App) void {
    if (!app.layout_focus) {
        app.guest_abs_pending = false;
        return;
    }
    if (app.modal != .none or app.menu_open) return;
    const now = nowMs();
    if (now - app.guest_abs_last_ms >= 8) {
        app.guest_abs_pending = false;
        app.guest_abs_last_ms = now;
        sendPointerAbsNow(app);
    } else {
        app.guest_abs_pending = true;
    }
}

fn flushPointer(app: *App) void {
    if (app.rel_dx != 0 or app.rel_dy != 0) {
        var nx = app.ptr_x + app.rel_dx;
        var ny = app.ptr_y + app.rel_dy;
        const max_x: i32 = @intCast(app.cw - 1);
        const max_y: i32 = @intCast(app.ch - 1);
        if (nx < 0) nx = 0;
        if (nx > max_x) nx = max_x;
        if (ny < 0) ny = 0;
        if (ny > max_y) ny = max_y;
        if (app.input_mon) monLog(app, "PTR {d},{d} -> {d},{d} rel={d},{d} layout={s} focus={d} modal={s}", .{ app.ptr_x, app.ptr_y, nx, ny, app.rel_dx, app.rel_dy, if (app.layout_focus) "focus" else "grid", app.focused, @tagName(app.modal) });
        app.ptr_x = nx;
        app.ptr_y = ny;
        app.rel_dx = 0;
        app.rel_dy = 0;
        onPointerUpdate(app);
    }
    if (app.wheel != 0) {
        if (app.modal == .plugin_ui) {
            app.plugin_ui_scroll -= app.wheel * 36;
            if (app.plugin_ui_scroll < 0) app.plugin_ui_scroll = 0;
            if (app.plugin_ui_scroll > 4000) app.plugin_ui_scroll = 4000;
            app.wheel = 0;
            return;
        }
        if (app.modal == .files or app.modal == .filepick) {
            const visible = fileVisibleRows(app);
            const max_scroll: i32 = if (app.file_count > visible) @intCast(app.file_count - visible) else 0;
            var ns: i32 = @as(i32, @intCast(app.file_scroll)) - app.wheel * 2;
            if (ns < 0) ns = 0;
            if (ns > max_scroll) ns = max_scroll;
            app.file_scroll = @intCast(ns);
            app.wheel = 0;
            return;
        }
        if (app.modal != .none or app.menu_open) {
            app.wheel = 0;
            return;
        }
        if (!app.layout_focus) {
            app.wheel = 0;
            return;
        }
        const idx = app.focused;
        if (idx < app.count) {
            if (app.vms[idx].display) |disp| {
                if (app.layout_focus) {
                    const steps = @min(@as(i32, 5), @max(@as(i32, -5), app.wheel));
                    const btn: u32 = if (steps > 0) 3 else 4;
                    var n: i32 = 0;
                    const count: i32 = if (steps < 0) -steps else steps;
                    while (n < count) : (n += 1) {
                        _ = c.zdisplay_mouse_button(disp, btn, 1);
                        _ = c.zdisplay_mouse_button(disp, btn, 0);
                    }
                }
            }
        }
        app.wheel = 0;
    }
}

fn forwardKey(app: *App, key: u32, pressed: bool) void {
    const idx = app.focused;
    if (idx >= app.count) return;
    const disp = app.vms[idx].display orelse return;
    const q = keymap.qnumFromLinux(key);
    if (q == 0) return;
    if (pressed) {
        _ = c.zdisplay_key_press(disp, q);
    } else {
        _ = c.zdisplay_key_release(disp, q);
    }
    if (app.key_log_count < 30 and (key == c.KEY_A or key == c.KEY_1 or key == c.KEY_ENTER or key == c.KEY_ESC)) {
        app.key_log_count += 1;
        std.debug.print("input: key linux={d} qnum=0x{x} {s} -> vm{d}\n", .{ key, q, if (pressed) "press" else "release", idx });
    }
}

fn focusCycle(app: *App, delta: i32) void {
    const n: i32 = @intCast(app.count);
    if (n == 0) return;
    var f: i32 = @intCast(app.focused);
    f = @mod(f + delta, n);
    focusSlot(app, @intCast(f), "cycle");
}

fn forceCursorRefresh(app: *App) void {
    std.debug.print("ui: force cursor refresh (grid)\n", .{});
    for (0..app.count) |i| {
        const vm = &app.vms[i];
        // Grid mode only uses the grid pointer; guest cursor state is ignored
        // and must not trigger extra redraws/pointer overlays.  Hide the guest
        // cursor and clear stale visibility so re-entering fullscreen cannot
        // draw the old hardware-cursor overlay on top of the framebuffer
        // software cursor before the guest sends fresh cursor events.
        vm.cursor_soft = false;
        vm.cursor_park_seen = false;
        vm.cursor_on = false;
        vm.cursor_x = 0;
        vm.cursor_y = 0;
        vm.last_upd_ms = 0;
        vm.prev_upd_ms = 0;
        vm.cursor_moved = false;
    }
    app.need_redraw = true;
}

fn setFullscreen(app: *App, on: bool) void {
    if (on) {
        if (!app.layout_focus) {
            app.fs_saved_x = app.ptr_x;
            app.fs_saved_y = app.ptr_y;
            app.layout_focus = true;
            app.need_redraw = true;
            syncDisplayAccept(app);
            std.debug.print("ui: mouse locked (fullscreen), saved pointer=({d},{d})\n", .{ app.fs_saved_x, app.fs_saved_y });
        }
        // The pointer stays where it is (absolute mode: the guest cursor follows
        // it 1:1 across the whole screen); only the host arrow is hidden.
    } else {
        if (app.layout_focus) {
            app.ptr_x = app.fs_saved_x;
            app.ptr_y = app.fs_saved_y;
            app.layout_focus = false;
            app.need_redraw = true;
            syncDisplayAccept(app);
            std.debug.print("ui: mouse released (grid), pointer=({d},{d})\n", .{ app.ptr_x, app.ptr_y });
        }
        // Returning to the 3x3 main screen always refreshes cursor overlay and
        // per-VM cursor state; if a stale/duplicate pointer ever appears, Host+0
        // or Esc toggling back to grid clears it.
        forceCursorRefresh(app);
    }
}

fn keypadDigit(key: u32) ?usize {
    return switch (key) {
        c.KEY_KP1 => 0,
        c.KEY_KP2 => 1,
        c.KEY_KP3 => 2,
        c.KEY_KP4 => 3,
        c.KEY_KP5 => 4,
        c.KEY_KP6 => 5,
        c.KEY_KP7 => 6,
        c.KEY_KP8 => 7,
        c.KEY_KP9 => 8,
        else => null,
    };
}

fn numberKeySlot(key: u32) ?usize {
    if (key >= c.KEY_1 and key <= c.KEY_9) return @intCast(key - c.KEY_1);
    return keypadDigit(key);
}

fn isUpKey(key: u32) bool {
    return key == c.KEY_UP or key == c.KEY_KP8;
}

fn isDownKey(key: u32) bool {
    return key == c.KEY_DOWN or key == c.KEY_KP2;
}

fn isLeftKey(key: u32) bool {
    return key == c.KEY_LEFT or key == c.KEY_KP4;
}

fn isRightKey(key: u32) bool {
    return key == c.KEY_RIGHT or key == c.KEY_KP6;
}

fn isEnterKey(key: u32) bool {
    return key == c.KEY_ENTER or key == c.KEY_KPENTER;
}

fn handleHotkey(app: *App, key: u32) void {
    if (numberKeySlot(key)) |idx| {
        if (idx < app.count) {
            setFullscreen(app, true);
            focusSlot(app, idx, "hotkey-digit");
        }
        return;
    }
    if (key == c.KEY_0 or key == c.KEY_KP0 or key == c.KEY_G) {
        setFullscreen(app, false);
        logFocus(app, "hotkey-grid");
        onPointerUpdate(app);
    } else if (key == c.KEY_F) {
        setFullscreen(app, true);
        logFocus(app, "hotkey-focus");
        onPointerUpdate(app);
    } else if (key == c.KEY_P) {
        if (app.modal == .none) openPluginsModal(app);
    } else if (isEnterKey(key)) {
        setFullscreen(app, !app.layout_focus);
        logFocus(app, "hotkey-toggle");
        onPointerUpdate(app);
    } else if (key == c.KEY_TAB or isRightKey(key) or isDownKey(key) or key == c.KEY_KPPLUS) {
        focusCycle(app, 1);
    } else if (isLeftKey(key) or isUpKey(key) or key == c.KEY_KPMINUS) {
        focusCycle(app, -1);
    } else if (key == c.KEY_ESC) {
        if (app.menu_open) {
            app.menu_open = false;
            return;
        }
        setFullscreen(app, false);
        logFocus(app, "hotkey-esc");
        onPointerUpdate(app);
    }
}

fn onKeyEvent(app: *App, key: u32, value: i32) void {
    if (app.modal != .none) {
        _ = modalKeyEvent(app, key, value);
        return;
    }
    if (key >= app.consumed.len) return;
    if (value == 2) return; // autorepeat: guest generates its own
    const pressed = value == 1;

    if (app.opts.host_key != 0 and key == app.opts.host_key) {
        app.host_down = pressed;
        return;
    }
    if (app.host_down) {
        if (pressed) {
            app.consumed[key] = true;
            handleHotkey(app, key);
        } else {
            app.consumed[key] = false;
        }
        return;
    }
    if (app.consumed[key]) {
        // release of a key whose press was consumed by a hotkey chord
        if (!pressed) app.consumed[key] = false;
        return;
    }

    // 3x3 main screen keyboard navigation (no Host key required).
    if (!app.layout_focus) {
        if (app.menu_open) {
            if (pressed and key == c.KEY_ESC) {
                app.menu_open = false;
                app.need_redraw = true;
            }
            return;
        }
        if (pressed) {
            if (numberKeySlot(key)) |idx| {
                if (idx < app.count) focusSlot(app, idx, "grid-digit");
            } else if (key == c.KEY_TAB or isRightKey(key) or isDownKey(key)) {
                focusCycle(app, 1);
            } else if (isLeftKey(key) or isUpKey(key)) {
                focusCycle(app, -1);
            } else if (isEnterKey(key)) {
                if (app.focused < app.count) {
                    setFullscreen(app, true);
                    logFocus(app, "grid-enter");
                    onPointerUpdate(app);
                }
            } else if (key == c.KEY_ESC) {
                setFullscreen(app, false);
                logFocus(app, "hotkey-esc");
                onPointerUpdate(app);
            }
        }
        return;
    }
    forwardKey(app, key, pressed);
}

fn qemuButtonFromBtn(code: u32) ?u32 {
    if (code == c.BTN_LEFT) return 0;
    if (code == c.BTN_MIDDLE) return 1;
    if (code == c.BTN_RIGHT) return 2;
    if (code == c.BTN_SIDE) return 5;
    if (code == c.BTN_EXTRA) return 6;
    return null;
}

fn onMouseButton(app: *App, code: u32, value: i32) void {
    if (value == 2) return;
    const qbtn = qemuButtonFromBtn(code) orelse return;
    const down = value == 1;

    if (app.modal != .none) {
        if (down and qbtn == 0) {
            if (app.modal == .files or app.modal == .filepick) {
                if (app.modal == .files) {
                    if (fileActionAt(app, app.ptr_x, app.ptr_y)) |a| {
                        fileActionClick(app, a);
                        return;
                    }
                }
                if (fileRowAt(app, app.ptr_x, app.ptr_y)) |fi| {
                    app.file_sel = fi;
                    const is_dir = app.file_entries[fi].is_dir;
                    if (is_dir or app.modal == .filepick) fileActivate(app);
                } else if (modalButtonAt(app, app.ptr_x, app.ptr_y)) |bi| {
                    modalButtonClick(app, bi);
                }
            } else if (app.modal == .plugins) {
                if (!pluginModalClick(app, app.ptr_x, app.ptr_y)) {
                    if (modalButtonAt(app, app.ptr_x, app.ptr_y)) |bi| modalButtonClick(app, bi);
                }
            } else if (app.modal == .plugin_ui) {
                pluginUiClick(app, app.ptr_x, app.ptr_y);
            } else if (app.modal == .network or app.modal == .terminal or app.modal == .edit or app.modal == .prompt) {
                if (app.modal == .network) {
                    if (netTabAt(app, app.ptr_x, app.ptr_y)) |ti| {
                        loadNetworkTab(app, @intCast(ti));
                        return;
                    }
                }
                if (app.modal != .terminal) {
                    if (modalFieldAt(app, app.ptr_x, app.ptr_y)) |fi| {
                        app.modal_focus = fi;
                        app.modal_error_len = 0;
                        return;
                    }
                }
                if (modalButtonAt(app, app.ptr_x, app.ptr_y)) |bi| modalButtonClick(app, bi);
            } else {
                if (modalTabAt(app, app.ptr_x, app.ptr_y)) |ti| {
                    app.modal_page = @intCast(ti);
                    var fields: [6]usize = undefined;
                    const nf = modalVisibleFields(app, &fields);
                    if (nf > 0) app.modal_focus = fields[0];
                    app.modal_error_len = 0;
                    app.need_redraw = true;
                    return;
                }
                if (modalFieldAt(app, app.ptr_x, app.ptr_y)) |fi| {
                    app.modal_focus = fi;
                    app.modal_error_len = 0;
                    if ((app.modal == .create and fi == 4) or (app.modal == .config and fi == 3)) openIsoPicker(app);
                } else if (modalButtonAt(app, app.ptr_x, app.ptr_y)) |bi| {
                    modalButtonClick(app, bi);
                }
            }
        }
        return;
    }

    if (down) {
        if (!app.layout_focus and qbtn == 0 and pointerInRect(debugButtonRect(app), app.ptr_x, app.ptr_y)) {
            toggleDebugd(app);
            return;
        }
        if (!app.layout_focus) {
            if (app.menu_open) {
                if (qbtn == 0) {
                    if (menuOrdinalAt(app, app.ptr_x, app.ptr_y)) |ord| executeMenuOrdinal(app, ord);
                }
                app.menu_open = false;
                return;
            }
            const grid_w: i32 = @intCast(gridArea(app).w);
            if (app.ptr_x >= grid_w) {
                if (qbtn == 0) {
                    if (sidebarButtonAt(app, app.ptr_x, app.ptr_y)) |bi| handleSidebarButton(app, bi);
                }
                return;
            }
            if (qbtn == 2) {
                if (tileAt(app, app.ptr_x, app.ptr_y)) |ti| {
                    app.menu_open = true;
                    app.menu_vm = ti;
                    app.menu_x = app.ptr_x;
                    app.menu_y = app.ptr_y;
                    std.debug.print("ui: menu open vm{d} at ({d},{d})\n", .{ ti, app.ptr_x, app.ptr_y });
                } else {
                    app.menu_open = false;
                }
                return;
            }
            if (qbtn == 0) {
                if (tileAt(app, app.ptr_x, app.ptr_y)) |ti| {
                    if (tileActionAt(app, app.ptr_x, app.ptr_y)) |hit| {
                        executeTileAction(app, hit);
                        return;
                    }
                    const now = nowMs();
                    const is_double = app.last_click_tile != null and app.last_click_tile.? == ti and (now - app.last_click_ms) <= 450;
                    app.last_click_ms = now;
                    app.last_click_tile = ti;
                    if (is_double) {
                        app.last_click_tile = null;
                        setFullscreen(app, true);
                        focusSlot(app, ti, "double-click");
                        return;
                    }
                    if (ti != app.focused and ti < app.count) focusSlot(app, ti, "click");
                } else if (slotAt(app, app.ptr_x, app.ptr_y)) |si| {
                    if (si >= app.count) {
                        openCreateModal(app);
                        return;
                    }
                    app.last_click_tile = null;
                } else {
                    app.last_click_tile = null;
                }
            }
        }
        // In grid mode the click belongs to the UI (focus / double-click /
        // context menu); never forward a button press to the guest.
        if (!app.layout_focus) return;
        const target = app.focused;
        if (target < app.count) {
            if (app.vms[target].display) |disp| {
                if (app.layout_focus) {
                    _ = c.zdisplay_mouse_button(disp, qbtn, 1);
                    if (qbtn < app.button_owner.len) app.button_owner[qbtn] = target;
                }
            }
        }
    } else {
        if (qbtn < app.button_owner.len) {
            if (app.button_owner[qbtn]) |owner| {
                if (owner < app.count) {
                    if (app.vms[owner].display) |disp| {
                        _ = c.zdisplay_mouse_button(disp, qbtn, 0);
                    }
                }
                app.button_owner[qbtn] = null;
            }
        }
    }
}

fn handleEvent(app: *App, etype: u16, code: u16, value: i32) void {
    if (etype == c.EV_SYN) {
        if (code == c.SYN_REPORT) flushPointer(app);
    } else if (etype == c.EV_KEY) {
        if (code >= c.BTN_MISC) {
            onMouseButton(app, code, value);
        } else {
            onKeyEvent(app, code, value);
        }
    } else if (etype == c.EV_REL) {
        if (app.input_mon) monLog(app, "REL path={s} kind={d} code={d} val={d}", .{ app.cur_input_path, app.cur_input_kind, code, value });
        if (code == c.REL_X) {
            app.rel_dx += value;
        } else if (code == c.REL_Y) {
            app.rel_dy += value;
        } else if (code == c.REL_WHEEL) {
            app.wheel += value;
        }
    } else if (etype == c.EV_ABS) {
        if (app.input_mon) monLog(app, "ABS path={s} kind={d} code={d} val={d}", .{ app.cur_input_path, app.cur_input_kind, code, value });
    }
}

fn pollInputs(app: *App) void {
    var buf: [24 * 64]u8 = undefined;
    var idx: usize = 0;
    while (idx < app.in_count) : (idx += 1) {
        const fd = app.in_fds[idx];
        if (fd < 0) continue;
        app.cur_input_path = app.in_paths[idx] orelse "";
        app.cur_input_kind = app.in_kinds[idx];
        while (true) {
            const n = c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            const total: usize = @intCast(n);
            var off: usize = 0;
            while (off + 24 <= total) : (off += 24) {
                const etype: u16 = @as(u16, buf[off + 16]) | (@as(u16, buf[off + 17]) << 8);
                const code: u16 = @as(u16, buf[off + 18]) | (@as(u16, buf[off + 19]) << 8);
                const vu: u32 = @as(u32, buf[off + 20]) | (@as(u32, buf[off + 21]) << 8) | (@as(u32, buf[off + 22]) << 16) | (@as(u32, buf[off + 23]) << 24);
                const value: i32 = @bitCast(vu);
                // In fullscreen focus there is no host pointer to draw: mouse
                // motion/buttons only go to the guest, whose frame updates
                // (dmabuf/scanout) already trigger a redraw.  Avoid useless
                // 60-120 Hz UI redraws while the mouse is moving.
                const mouse_ev = etype == c.EV_REL or etype == c.EV_ABS or etype == c.EV_SYN or
                    (etype == c.EV_KEY and code >= c.BTN_MISC);
                const hidden_pointer = app.layout_focus and app.modal == .none and !app.menu_open and !displayOverlayCursorActive(app);
                if (!(hidden_pointer and mouse_ev)) app.need_redraw = true;
                handleEvent(app, etype, code, value);
            }
        }
    }
}

// ---------- vmm control client ----------

fn vmmSend(app: *App, data: []const u8) void {
    if (app.vmm_fd < 0) return;
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(app.vmm_fd, data.ptr + off, data.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

fn vmmSendFmt(app: *App, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    vmmSend(app, s);
}

fn vmmTryConnect(app: *App) void {
    if (app.vmm_fd >= 0) return;
    const sock_z = std.fmt.allocPrintSentinel(app.arena, "{s}/zvmm-vmm.sock", .{app.opts.run_dir}, 0) catch return;
    const fd = c.zvmm_connect_unix(sock_z.ptr, 80);
    if (fd < 0) return;
    _ = c.zvmm_set_nonblock(fd);
    app.vmm_fd = fd;
    app.vmm_len = 0;
    app.list_entry_count = 0;
    std.debug.print("ui: connected to vmm control socket\n", .{});
    vmmSend(app, "subscribe\n");
    vmmSend(app, "list\n");
}

fn slotFindByName(app: *App, name: []const u8) ?usize {
    for (0..app.count) |i| {
        if (app.vms[i].name) |n| {
            if (std.mem.eql(u8, n, name)) return i;
        }
    }
    return null;
}

fn disconnectSlot(app: *App, idx: usize) void {
    const slot = &app.vms[idx];
    if (slot.display) |d| {
        c.zdisplay_destroy(d);
        slot.display = null;
    }
    if (slot.pixels) |p| {
        c.free(@ptrCast(p));
        slot.pixels = null;
    }
    slot.cap = 0;
    slot.width = 0;
    slot.height = 0;
    slot.stride = 0;
    slot.fmt = 0;
    slot.has_frame = false;
    slot.scanout_count = 0;
    slot.update_count = 0;
    slot.last_connect_try_ms = 0;
    if (slot.gpu_tex != 0 and app.gpu) {
        c.zgpu_texture_destroy(slot.gpu_tex);
    }
    slot.gpu_tex = 0;
    slot.gpu_tex_w = 0;
    slot.gpu_tex_h = 0;
    slot.gpu_dirty = false;
    slot.dirty_x0 = 0;
    slot.dirty_y0 = 0;
    slot.dirty_x1 = 0;
    slot.dirty_y1 = 0;
    if (slot.cursor_tex != 0 and app.gpu) c.zgpu_texture_destroy(slot.cursor_tex);
    slot.cursor_tex = 0;
    slot.cursor_tex_w = 0;
    slot.cursor_tex_h = 0;
    slot.cursor_upload = false;
    slot.cursor_defined = false;
    slot.cursor_on = false;
    slot.cursor_soft = false;
    slot.cursor_park_seen = false;
    slot.last_upd_ms = 0;
    slot.prev_upd_ms = 0;
    if (slot.cursor_data) |p| c.free(@ptrCast(p));
    slot.cursor_data = null;
    releaseDmabuf(slot);
    app.button_owner = @splat(null);
}

fn resetSlot(app: *App, idx: usize) void {
    disconnectSlot(app, idx);
    app.vms[idx].name = null;
    app.vms[idx].state = .unknown;
    app.vms[idx].bus_path = null;
    app.vms[idx].overlay_cursor = false;
    app.vms[idx].index = @intCast(idx);
}

fn applyVmList(app: *App) void {
    var desired: [9]ListEntry = undefined;
    var dcount: usize = 0;
    for (app.list_entries[0..app.list_entry_count]) |e| {
        if (e.role_admin or !e.grid) continue;
        if (dcount >= 9) break;
        desired[dcount] = e;
        dcount += 1;
    }
    for (0..9) |i| {
        if (i < dcount) {
            const d = desired[i];
            const slot = &app.vms[i];
            const same = slot.name != null and std.mem.eql(u8, slot.name.?, d.name);
            const old_state = slot.state;
            if (!same) {
                resetSlot(app, i);
                slot.name = d.name;
                slot.bus_path = d.bus;
                slot.state = d.state;
                slot.index = @intCast(i);
                slot.flip_x = d.flip_x;
                slot.flip_y = d.flip_y;
                slot.mem_mb = d.mem_mb;
            } else {
                slot.state = d.state;
                slot.bus_path = d.bus;
                if (slot.flip_x != d.flip_x or slot.flip_y != d.flip_y) app.need_redraw = true;
                slot.flip_x = d.flip_x;
                slot.flip_y = d.flip_y;
                if (d.mem_mb > 0) slot.mem_mb = d.mem_mb;
            }
            if (old_state != slot.state and (slot.state == .running or slot.state == .stopped or slot.state == .crashed or slot.state == .starting)) {
                const lvl: u8 = if (slot.state == .crashed) 2 else if (slot.state == .running) 3 else 0;
                logEvent(app, lvl, "{s} {s}", .{ slot.name orelse "?", stateLabel(slot.state) });
            }
            if (slot.state != .running and slot.state != .starting and slot.display != null) {
                disconnectSlot(app, i);
            }
        } else {
            if (app.vms[i].name != null) resetSlot(app, i);
        }
    }
    app.count = dcount;
    app.need_redraw = true;
    if (app.focused >= app.count) app.focused = 0;
    if (app.menu_open and app.menu_vm >= app.count) app.menu_open = false;
    std.debug.print("ui: vmm vm list: {d} visible VMs", .{dcount});
    for (0..dcount) |i| {
        std.debug.print(" {s}({s})", .{ app.vms[i].name orelse "?", stateName(app.vms[i].state) });
    }
    std.debug.print("\n", .{});
    if (app.count > 0) {
        if (app.vms[app.focused].name) |nm| vmmSendFmt(app, "focus {s}\n", .{nm});
    }
}

fn handleVmmLine(app: *App, line: []const u8) void {
    if (std.mem.startsWith(u8, line, "vm ")) {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = toks.next(); // vm
        const name = toks.next() orelse return;
        const state_s = toks.next() orelse return;
        const mem_tok = toks.next() orelse return;
        const mem_mb = std.fmt.parseInt(u32, mem_tok, 10) catch 0;
        _ = toks.next(); // autostart
        const grid_s = toks.next() orelse return;
        const role = toks.next() orelse return;
        _ = toks.next(); // evictable
        const bus = toks.next() orelse return;
        const fx_tok = toks.next();
        const fy_tok = toks.next();
        if (app.list_entry_count < app.list_entries.len) {
            app.list_entries[app.list_entry_count] = .{
                .name = app.arena.dupe(u8, name) catch return,
                .state = stateFromStr(state_s),
                .grid = std.mem.eql(u8, grid_s, "1"),
                .role_admin = std.mem.eql(u8, role, "admin"),
                .bus = app.arena.dupe(u8, bus) catch return,
                .flip_x = if (fx_tok) |v| std.mem.eql(u8, v, "1") else false,
                .flip_y = if (fy_tok) |v| std.mem.eql(u8, v, "1") else false,
                .mem_mb = mem_mb,
            };
            app.list_entry_count += 1;
        }
    } else if (std.mem.eql(u8, line, "end")) {
        applyVmList(app);
        app.list_entry_count = 0;
    } else if (std.mem.startsWith(u8, line, "event vm ")) {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = toks.next(); // event
        _ = toks.next(); // vm
        const name = toks.next() orelse return;
        const state_s = toks.next() orelse return;
        const st = stateFromStr(state_s);
        if (slotFindByName(app, name)) |idx| {
            app.vms[idx].state = st;
            app.need_redraw = true;
            std.debug.print("ui: {s} state -> {s}\n", .{ name, state_s });
            if (st == .stopped or st == .stopping or st == .crashed) {
                disconnectSlot(app, idx);
            }
        }
    } else if (std.mem.eql(u8, line, "event reload")) {
        vmmSend(app, "list\n");
    } else if (std.mem.startsWith(u8, line, "err ")) {
        std.debug.print("ui: vmm error: {s}\n", .{line});
    }
}

fn vmmPoll(app: *App) void {
    if (app.vmm_fd < 0) {
        const now = nowMs();
        if (now - app.vmm_last_try_ms >= 300) {
            app.vmm_last_try_ms = now;
            vmmTryConnect(app);
        }
        return;
    }
    while (true) {
        if (app.vmm_len >= app.vmm_buf.len) app.vmm_len = 0;
        const n = c.zvmm_read(app.vmm_fd, @ptrCast(&app.vmm_buf[app.vmm_len]), @intCast(app.vmm_buf.len - app.vmm_len));
        if (n == -2) return;
        if (n <= 0) {
            _ = c.close(app.vmm_fd);
            app.vmm_fd = -1;
            app.vmm_len = 0;
            std.debug.print("ui: vmm control connection closed\n", .{});
            return;
        }
        app.vmm_len += @intCast(n);
        while (std.mem.indexOfScalar(u8, app.vmm_buf[0..app.vmm_len], '\n')) |nl| {
            var line = app.vmm_buf[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            var tmp: [1024]u8 = undefined;
            const l = @min(line.len, tmp.len);
            @memcpy(tmp[0..l], line[0..l]);
            const rest = app.vmm_len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, app.vmm_buf[0..rest], app.vmm_buf[nl + 1 .. app.vmm_len]);
            app.vmm_len = rest;
            handleVmmLine(app, tmp[0..l]);
        }
    }
}

fn ensureDisplayConnections(app: *App) void {
    const now = nowMs();
    for (0..app.count) |i| {
        const slot = &app.vms[i];
        if (slot.display != null) continue;
        if (slot.state != .running) continue;
        const bus = slot.bus_path orelse continue;
        if (now - slot.last_connect_try_ms < 250) continue;
        slot.last_connect_try_ms = now;
        var bbuf: [300]u8 = undefined;
        const bus_z = fmtZ(&bbuf, "{s}", .{bus}) orelse continue;
        if (c.zvmm_path_exists(bus_z.ptr) != 1) continue;
        var abuf: [384]u8 = undefined;
        const addr = fmtZ(&abuf, "unix:path={s}", .{bus}) orelse continue;
        var err_msg: [*c]u8 = null;
        const cbs = c.ZDisplayCallbacks{
            .userdata = slot,
            .scanout = onScanout,
            .update = onUpdate,
            .disable = onDisable,
            .mouse_set = onMouseSet,
            .cursor_define = onCursorDefine,
            .dmabuf = onDmabuf,
            .dmabuf_update = onDmabufUpdate,
        };
        const disp = c.zdisplay_connect(addr.ptr, "org.qemu", "/org/qemu/Display1/Console_0", &cbs, &err_msg);
        if (disp) |d| {
            slot.display = d;
            _ = c.zdisplay_set_ui_info(d, app.cw, app.ch);
            c.zdisplay_set_accept(d, if (!app.layout_focus or i == app.focused) 1 else 0);
            c.zdisplay_set_cursor_accept(d, if (app.layout_focus and i == app.focused) 1 else 0);
            std.debug.print("ui: {s} display connected (ui_info {d}x{d})\n", .{ slot.name orelse "?", app.cw, app.ch });
        } else {
            if (err_msg != null) {
                std.debug.print("ui: {s} display connect failed: {s}\n", .{ slot.name orelse "?", std.mem.span(err_msg) });
                c.free(err_msg);
            }
        }
    }
}

fn focusSlot(app: *App, idx: usize, reason: []const u8) void {
    if (idx >= app.count) return;
    app.focused = idx;
    app.need_redraw = true;
    syncDisplayAccept(app);
    logFocus(app, reason);
    if (app.vms[idx].name) |nm| {
        vmmSendFmt(app, "focus {s}\n", .{nm});
        const st = app.vms[idx].state;
        if (st == .stopped or st == .crashed or st == .unknown) {
            std.debug.print("ui: requesting on-demand start of {s}\n", .{nm});
            vmmSendFmt(app, "start {s}\n", .{nm});
        }
    }
    onPointerUpdate(app);
}

// ---------- GPU (EGL/GBM/GLES2) rendering ----------

fn gpuRect(app: *App, x: u32, y: u32, w: u32, h: u32, color: u32) void {
    if (!app.gpu or w == 0 or h == 0) return;
    if (x >= app.cw or y >= app.ch) return;
    const cw2 = @min(w, app.cw - x);
    const ch2 = @min(h, app.ch - y);
    if (cw2 == 0 or ch2 == 0) return;
    c.zgpu_draw_rect(@floatFromInt(x), @floatFromInt(y), @floatFromInt(cw2), @floatFromInt(ch2), color);
}

fn gpuStrokeRect(app: *App, r: Rect, thick: u32, color: u32) void {
    const t: u32 = if (thick == 0) 1 else thick;
    if (r.w == 0 or r.h == 0) return;
    const tw = @min(t, r.w);
    const th = @min(t, r.h);
    gpuRect(app, r.x, r.y, r.w, th, color);
    gpuRect(app, r.x, r.y + r.h - th, r.w, th, color);
    gpuRect(app, r.x, r.y, tw, r.h, color);
    gpuRect(app, r.x + r.w - tw, r.y, tw, r.h, color);
}

fn gpuText(app: *App, x0: u32, y0: u32, text: []const u8, color: u32, scale: u32) void {
    if (!app.gpu) return;
    if (g_text_font) {
        c.ztext_draw_gpu(@intCast(x0), @intCast(y0), text.ptr, @intCast(text.len), color, pxForScale(scale));
        return;
    }
    if (app.gpu_font_tex <= 0) return;
    var cx = x0;
    const gw: f32 = @floatFromInt(6 * scale);
    const gh: f32 = @floatFromInt(8 * scale);
    for (text) |ch| {
        const gi: c_int = @intCast(if (ch >= 32 and ch <= 126) @as(usize, ch - 32) else 31);
        c.zgpu_draw_glyph(app.gpu_font_tex, gi, @floatFromInt(cx), @floatFromInt(y0), gw, gh, color);
        cx += 7 * scale;
    }
}

/// GPU texture holding the VM's current frame (uploaded pixels or imported dmabuf)
fn vmTex(vm: *const Slot) c_int {
    return if (vm.dmabuf) vm.dmabuf_tex else vm.gpu_tex;
}

/// Effective vertical flip of a VM frame: the dmabuf's native y0_top
/// orientation (if any) combined with the user's 上下反转 setting.
fn vmFlipY(vm: *const Slot) bool {
    var f = vm.flip_y;
    if (vm.dmabuf and vm.dmabuf_flip_y) f = !f;
    return f;
}

fn uploadGpuTextures(app: *App) void {
    if (!app.gpu) return;
    for (0..app.count) |i| {
        if (app.layout_focus and i != app.focused) continue;
        const vm = &app.vms[i];
        if (app.layout_focus and vm.cursor_defined and vm.cursor_upload and vm.cursor_w > 0 and vm.cursor_h > 0 and vm.cursor_data != null) {
            if (vm.cursor_tex != 0 and (vm.cursor_tex_w != vm.cursor_w or vm.cursor_tex_h != vm.cursor_h)) {
                c.zgpu_texture_destroy(vm.cursor_tex);
                vm.cursor_tex = 0;
            }
            if (vm.cursor_tex == 0) {
                vm.cursor_tex = c.zgpu_texture_create(@intCast(vm.cursor_w), @intCast(vm.cursor_h));
                vm.cursor_tex_w = vm.cursor_w;
                vm.cursor_tex_h = vm.cursor_h;
            }
            if (vm.cursor_tex > 0) {
                c.zgpu_texture_upload_bgra(vm.cursor_tex, @ptrCast(vm.cursor_data.?), @intCast(vm.cursor_w * 4), @intCast(vm.cursor_w), @intCast(vm.cursor_h));
                vm.cursor_upload = false;
            }
        }
        if (vm.dmabuf) continue;
        if (!vm.has_frame or vm.pixels == null) continue;
        if (!vm.gpu_dirty and vm.gpu_tex != 0 and vm.gpu_tex_w == vm.width and vm.gpu_tex_h == vm.height) continue;
        if (vm.gpu_tex == 0 or vm.gpu_tex_w != vm.width or vm.gpu_tex_h != vm.height) {
            if (vm.gpu_tex != 0) c.zgpu_texture_destroy(vm.gpu_tex);
            vm.gpu_tex = c.zgpu_texture_create(@intCast(vm.width), @intCast(vm.height));
            vm.gpu_tex_w = vm.width;
            vm.gpu_tex_h = vm.height;
            vm.full_upload = true;
        }
        if (vm.gpu_tex > 0) {
            if (vm.gpu_tex_w == vm.width and vm.gpu_tex_h == vm.height and !vm.full_upload) {
                // upload only the region the guest touched since the last frame
                const x0 = @min(vm.dirty_x0, vm.width);
                const y0 = @min(vm.dirty_y0, vm.height);
                const x1 = @min(vm.dirty_x1, vm.width);
                const y1 = @min(vm.dirty_y1, vm.height);
                if (x1 > x0 and y1 > y0) {
                    const off = @as(usize, y0) * @as(usize, vm.stride) + @as(usize, x0) * 4;
                    c.zgpu_texture_upload_rect_bgra(vm.gpu_tex, @ptrCast(vm.pixels.? + off), @intCast(vm.stride), @intCast(x0), @intCast(y0), @intCast(x1 - x0), @intCast(y1 - y0));
                }
            } else {
                c.zgpu_texture_upload_bgra(vm.gpu_tex, @ptrCast(vm.pixels.?), @intCast(vm.stride), @intCast(vm.width), @intCast(vm.height));
            }
            vm.gpu_dirty = false;
            vm.full_upload = false;
            vm.dirty_x0 = 0;
            vm.dirty_y0 = 0;
            vm.dirty_x1 = 0;
            vm.dirty_y1 = 0;
        }
    }
}

fn drawPlaceholderGpu(app: *App, area: Rect, state: VmmState) void {
    if (area.w == 0 or area.h == 0) return;
    const col: u32 = switch (state) {
        .stopped, .unknown => 0xFF6B7280,
        .starting, .running => 0xFFF59E0B,
        .stopping => 0xFFF97316,
        .crashed => 0xFFEF4444,
    };
    const bw: u32 = @max(6, area.w / 6);
    const bh: u32 = @max(8, area.h / 14);
    const bx = area.x + (area.w - bw) / 2;
    const by = area.y + (area.h - bh) / 2;
    gpuRect(app, bx, by, bw, bh, col);
}

const GuestCursor = struct { idx: usize, tex: c_int, x: f32, y: f32, w: f32, h: f32, sx: f32, sy: f32, flip_x: bool, flip_y: bool };

/// Screen-space placement of the guest-defined cursor of VM `idx`, if that
/// cursor is defined, visible and has an uploaded texture.
fn guestCursorFor(app: *App, idx: usize) ?GuestCursor {
    if (idx >= app.count) return null;
    const vm = &app.vms[idx];
    if (vm.cursor_soft or vm.overlay_cursor) return null;
    if (!vm.cursor_defined or !vm.cursor_on or vm.cursor_w == 0 or vm.cursor_h == 0) return null;
    if (app.gpu and vm.cursor_tex == 0) return null;
    if (!vm.has_frame or vm.width == 0 or vm.height == 0) return null;
    const dr = vmDisplayRect(app, idx) orelse return null;
    if (dr.w == 0 or dr.h == 0) return null;
    const sx: f32 = @as(f32, @floatFromInt(dr.w)) / @as(f32, @floatFromInt(vm.width));
    const sy: f32 = @as(f32, @floatFromInt(dr.h)) / @as(f32, @floatFromInt(vm.height));
    var gx: f32 = @as(f32, @floatFromInt(dr.x)) + (@as(f32, @floatFromInt(vm.cursor_x - vm.cursor_hx))) * sx;
    var gy: f32 = @as(f32, @floatFromInt(dr.y)) + (@as(f32, @floatFromInt(vm.cursor_y - vm.cursor_hy))) * sy;
    const gw: f32 = @as(f32, @floatFromInt(vm.cursor_w)) * sx;
    const gh: f32 = @as(f32, @floatFromInt(vm.cursor_h)) * sy;
    if (vm.flip_x) gx = @as(f32, @floatFromInt(dr.x)) + @as(f32, @floatFromInt(dr.w)) - (gx - @as(f32, @floatFromInt(dr.x))) - gw;
    if (vm.flip_y) gy = @as(f32, @floatFromInt(dr.y)) + @as(f32, @floatFromInt(dr.h)) - (gy - @as(f32, @floatFromInt(dr.y))) - gh;
    return .{
        .idx = idx,
        .tex = vm.cursor_tex,
        .x = gx,
        .y = gy,
        .w = gw,
        .h = gh,
        .sx = sx,
        .sy = sy,
        .flip_x = vm.flip_x,
        .flip_y = vm.flip_y,
    };
}

/// Whether VM `idx`'s guest cursor can currently be on screen.
fn guestCursorOnScreen(app: *App, idx: usize) bool {
    if (idx != app.focused) return false;
    // In grid mode the UI pointer is the only active pointer; guest cursor is
    // neither drawn nor moved until the VM enters fullscreen.
    return app.layout_focus;
}

/// The guest cursor that should replace the host arrow right now: the focused
/// VM in fullscreen, or the focused VM being hovered in the grid.
fn activeGuestCursor(app: *App) ?GuestCursor {
    if (app.modal != .none or app.menu_open) return null;
    if (!app.layout_focus) return null;
    if (guestCursorOnScreen(app, app.focused)) return guestCursorFor(app, app.focused);
    return null;
}

fn drawCursorGpu(app: *App) void {
    if (activeGuestCursor(app)) |gc| {
        if (gc.tex > 0) c.zgpu_draw_texture_bgra_alpha_transform(gc.tex, gc.x, gc.y, gc.w, gc.h, @intFromBool(gc.flip_x), @intFromBool(gc.flip_y));
        return;
    }
    if (app.layout_focus and app.modal == .none and !app.menu_open and !displayOverlayCursorActive(app)) {
        // fullscreen: the pointer is captured by the guest; never show a second
        // (host) arrow on top of the guest's own cursor
        return;
    }
    const s: i32 = 2;
    for (cursor_bitmap, 0..) |row, oy| {
        var ox: u32 = 0;
        while (ox < 8) : (ox += 1) {
            if ((row & (@as(u8, 0x80) >> @intCast(ox))) == 0) continue;
            const px = app.ptr_x + @as(i32, @intCast(ox)) * s;
            const py = app.ptr_y + @as(i32, @intCast(oy)) * s;
            const ox0 = px - 1;
            const oy0 = py - 1;
            if (ox0 >= 0 and oy0 >= 0) {
                gpuRect(app, @intCast(ox0), @intCast(oy0), @intCast(s + 2), @intCast(s + 2), 0xFF000000);
            }
        }
    }
    for (cursor_bitmap, 0..) |row, oy| {
        var ox: u32 = 0;
        while (ox < 8) : (ox += 1) {
            if ((row & (@as(u8, 0x80) >> @intCast(ox))) == 0) continue;
            const px = app.ptr_x + @as(i32, @intCast(ox)) * s;
            const py = app.ptr_y + @as(i32, @intCast(oy)) * s;
            if (px >= 0 and py >= 0) {
                gpuRect(app, @intCast(px), @intCast(py), @intCast(s), @intCast(s), 0xFFFFFFFF);
            }
        }
    }
}

fn drawSidebarGpu(app: *App) void {
    drawSidebarCommon(app);
}

fn drawContextMenuGpu(app: *App) void {
    var items: [MENU_MAX_ITEMS]MenuItem = undefined;
    const n = menuItemsFor(app, &items);
    if (n == 0) return;
    const o = menuOrigin(app, n);
    const w = MENU_W;
    const h = menuHeightFor(n);
    const mx: u32 = @intCast(o.x);
    const my: u32 = @intCast(o.y);
    gpuRect(app, mx + 4, my + 4, w, h, 0xFF000000);
    gpuRect(app, mx, my, w, h, 0xFF1E2530);
    gpuStrokeRect(app, .{ .x = mx, .y = my, .w = w, .h = h }, 2, 0xFF7C8DA6);
    const hover: ?usize = if (pointerInRect(.{ .x = mx, .y = my, .w = w, .h = h }, app.ptr_x, app.ptr_y)) menuOrdinalAt(app, app.ptr_x, app.ptr_y) else null;
    for (0..n) |i| {
        const r = menuItemRect(app, n, i);
        const is_hover = hover != null and hover.? == i;
        gpuRect(app, r.x, r.y, r.w, r.h, if (is_hover) 0xFF334155 else 0xFF1E2530);
        if (is_hover) gpuRect(app, r.x, r.y, 3, r.h, 0xFF60A5FA);
        const lbl = fitTextPrefix(items[i].label, r.w - 12, 2);
        const tw = textWidth(lbl, 2);
        const tx = if (r.w > tw) r.x + (r.w - tw) / 2 else r.x + 4;
        const ty = if (r.h > 16) r.y + (r.h - 16) / 2 else r.y + 2;
        gpuText(app, tx, ty, lbl, if (is_hover) 0xFFFFFFFF else 0xFFD1D9E6, 2);
    }
}

fn compositeGpu(app: *App) void {
    if (c.zgpu_begin_frame(0xFF101216) != 0) return;
    drawBackdrop(app);
    uploadGpuTextures(app);
    const W = app.cw;
    const H = app.ch;

    if (app.layout_focus) {
        const idx = app.focused;
        if (idx < app.count) {
            const vm = &app.vms[idx];
            if (vmDisplayRect(app, idx)) |dr| {
                if (vmTex(vm) > 0) {
                    c.zgpu_draw_texture_transform(vmTex(vm), @floatFromInt(dr.x), @floatFromInt(dr.y), @floatFromInt(dr.w), @floatFromInt(dr.h), @intFromBool(vm.flip_x), @intFromBool(vmFlipY(vm)));
                } else {
                    drawPlaceholderGpu(app, dr, vm.state);
                }
            } else {
                drawPlaceholderGpu(app, .{ .x = 0, .y = 0, .w = W, .h = H }, vm.state);
                var lbuf: [96]u8 = undefined;
                const name = vm.name orelse "VM?";
                const l1 = std.fmt.bufPrint(&lbuf, "{s}  {s}", .{ name, stateLabel(vm.state) }) catch "";
                const tw = textWidth(l1, 3);
                if (tw < W) gpuText(app, (W - tw) / 2, H / 2 - 64, l1, 0xFFE5E7EB, 3);
                const hint = "按 Host+0 或 ESC 返回网格";
                const tw2 = textWidth(hint, 2);
                if (tw2 < W) gpuText(app, (W - tw2) / 2, H / 2 + 24, hint, 0xFF9CA3AF, 2);
            }
        }
        if (app.modal != .none) drawModal(app);
        drawCursorGpu(app);
        return;
    }

    const bw = baseBorderWidth(app);
    for (0..GRID_SLOTS) |i| {
        const tile = gridTileRect(app, i);
        if (i >= app.count) {
            drawEmptyTile(app, i, tile);
            continue;
        }
        const vm = &app.vms[i];
        const focused = i == app.focused;
        drawTileBase(app, i, tile, focused);
        const inner = insetRect(tile, bw);
        if (!vm.has_frame or vmTex(vm) == 0) {
            drawPlaceholderGpu(app, inner, vm.state);
        } else if (vmDisplayRect(app, i)) |dr| {
            c.zgpu_draw_texture_transform(vmTex(vm), @floatFromInt(dr.x), @floatFromInt(dr.y), @floatFromInt(dr.w), @floatFromInt(dr.h), @intFromBool(vm.flip_x), @intFromBool(vmFlipY(vm)));
        }
        drawTileOverlay(app, i, tile);
    }
    drawSidebarGpu(app);
    drawContextMenuGpu(app);
    if (app.modal != .none) drawModal(app);
    drawCursorGpu(app);
}


// ---------- Admin UI: create / configure / delete VM + config editing ----------

fn configReadText(app: *App) ?[]const u8 {
    const path = app.config_path orelse return null;
    const pz = std.fmt.allocPrintSentinel(app.arena, "{s}", .{path}, 0) catch return null;
    var len: usize = 0;
    const raw = c.zvmm_read_file_timeout(pz.ptr, &len, 1500);
    if (raw == null) return null;
    defer c.free(@ptrCast(raw));
    return app.arena.dupe(u8, raw[0..len]) catch null;
}

fn configWriteText(app: *App, data: []const u8) bool {
    const path = app.config_path orelse return false;
    const pz = std.fmt.allocPrintSentinel(app.arena, "{s}", .{path}, 0) catch return false;
    const rc = c.zvmm_write_file_timeout(pz.ptr, data.ptr, data.len, 2000);
    if (rc == -2) std.debug.print("ui: config save timed out (filesystem busy)\n", .{});
    return rc == 0;
}

fn setModalError(app: *App, msg: []const u8) void {
    const n = @min(app.modal_error.len, msg.len);
    @memcpy(app.modal_error[0..n], msg[0..n]);
    app.modal_error_len = n;
}

fn setStatus(app: *App, msg: []const u8) void {
    const n = @min(app.status.len, msg.len);
    @memcpy(app.status[0..n], msg[0..n]);
    app.status_len = n;
    app.status_until_ms = nowMs() + 5000;
    app.need_redraw = true;
    std.debug.print("ui: {s}\n", .{msg});
}

/// Persist the per-VM screen mirror/flip flags into the appliance config file
/// (flip_x / flip_y keys of the [[vm]] block).
fn saveVmDisplayFlip(app: *App, idx: usize) bool {
    if (idx >= app.count) return false;
    const name = app.vms[idx].name orelse return false;
    const text = configReadText(app) orelse return false;
    const span = findVmSpan(text, name) orelse return false;
    var block = text[span.start..span.end];
    block = setBlockField(app.arena, block, "flip_x", if (app.vms[idx].flip_x) "true" else "false");
    block = setBlockField(app.arena, block, "flip_y", if (app.vms[idx].flip_y) "true" else "false");
    const out = replaceTextSpan(app.arena, text, span, block);
    const ok = configWriteText(app, out);
    if (ok) vmmSend(app, "reload\n");
    return ok;
}

fn fieldSet(f: *ModalField, text: []const u8) void {
    const n = @min(f.value.len, text.len);
    @memcpy(f.value[0..n], text[0..n]);
    f.len = n;
}

fn fieldSlice(f: *const ModalField) []const u8 {
    return f.value[0..f.len];
}

fn parseBlockField(block: []const u8, key: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, block, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (!std.mem.startsWith(u8, line, key)) continue;
        const rest = std.mem.trimStart(u8, line[key.len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        var v = std.mem.trim(u8, rest[1..], " \t");
        if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
        const n = @min(out.len, v.len);
        @memcpy(out[0..n], v[0..n]);
        return out[0..n];
    }
    return "";
}

const ByteSpan = struct { start: usize, end: usize };

fn findVmSpan(text: []const u8, name: []const u8) ?ByteSpan {
    var line_i: usize = 0;
    var cur_start: ?usize = null;
    var cur_match = false;
    while (line_i <= text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, line_i, '\n') orelse text.len;
        const line = std.mem.trim(u8, text[line_i..nl], " \t\r");
        if (std.mem.eql(u8, line, "[[vm]]")) {
            if (cur_start) |cs| {
                if (cur_match) return .{ .start = cs, .end = line_i };
            }
            cur_start = line_i;
            cur_match = false;
        } else if (cur_start != null and !cur_match) {
            if (std.mem.startsWith(u8, line, "name")) {
                const rest = std.mem.trimStart(u8, line[4..], " \t");
                if (rest.len > 0 and rest[0] == '=') {
                    var v = std.mem.trim(u8, rest[1..], " \t");
                    if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v = v[1 .. v.len - 1];
                    if (std.mem.eql(u8, v, name)) cur_match = true;
                }
            }
        }
        if (nl == text.len) break;
        line_i = nl + 1;
    }
    if (cur_start) |cs| {
        if (cur_match) return .{ .start = cs, .end = text.len };
    }
    return null;
}

fn setBlockField(ally: std.mem.Allocator, block: []const u8, key: []const u8, rhs: []const u8) []const u8 {
    var list: std.ArrayList(u8) = .empty;
    var found = false;
    const cleaned = std.mem.trimEnd(u8, block, " \t\r\n");
    var it = std.mem.splitScalar(u8, cleaned, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        var is_key = false;
        if (std.mem.startsWith(u8, trimmed, key)) {
            const rest = std.mem.trimStart(u8, trimmed[key.len..], " \t");
            if (rest.len > 0 and rest[0] == '=') is_key = true;
        }
        if (is_key and !found) {
            list.appendSlice(ally, key) catch return block;
            list.appendSlice(ally, " = ") catch return block;
            list.appendSlice(ally, rhs) catch return block;
            found = true;
        } else {
            list.appendSlice(ally, line) catch return block;
        }
        list.append(ally, '\n') catch return block;
    }
    if (!found) {
        list.appendSlice(ally, key) catch return block;
        list.appendSlice(ally, " = ") catch return block;
        list.appendSlice(ally, rhs) catch return block;
        list.append(ally, '\n') catch return block;
    }
    return list.toOwnedSlice(ally) catch block;
}

fn removeBlockField(ally: std.mem.Allocator, block: []const u8, key: []const u8) []const u8 {
    var list: std.ArrayList(u8) = .empty;
    const cleaned = std.mem.trimEnd(u8, block, " \t\r\n");
    var it = std.mem.splitScalar(u8, cleaned, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        var is_key = false;
        if (std.mem.startsWith(u8, trimmed, key)) {
            const rest = std.mem.trimStart(u8, trimmed[key.len..], " \t");
            if (rest.len > 0 and rest[0] == '=') is_key = true;
        }
        if (is_key) continue;
        list.appendSlice(ally, line) catch return block;
        list.append(ally, '\n') catch return block;
    }
    return list.toOwnedSlice(ally) catch block;
}

fn replaceTextSpan(ally: std.mem.Allocator, text: []const u8, span: ByteSpan, new_mid: []const u8) []const u8 {
    var list: std.ArrayList(u8) = .empty;
    list.appendSlice(ally, text[0..span.start]) catch return text;
    list.appendSlice(ally, new_mid) catch return text;
    list.appendSlice(ally, text[span.end..]) catch return text;
    return list.toOwnedSlice(ally) catch text;
}

fn validVmName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_';
        if (!ok) return false;
    }
    return true;
}

fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len >= 120) return false;
    for (path) |ch| {
        if (ch == '"' or ch == '\n' or ch == '\r' or ch == 0) return false;
    }
    return true;
}

fn parseNum(text: []const u8, minv: u32, maxv: u32) ?u32 {
    var s = std.mem.trim(u8, text, " \t");
    if (s.len > 1 and (s[s.len - 1] == 'M' or s[s.len - 1] == 'm')) s = s[0 .. s.len - 1];
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    if (v < minv or v > maxv) return null;
    return v;
}

fn parseBoolField(text: []const u8) ?bool {
    const s = std.mem.trim(u8, text, " \t");
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "yes") or std.mem.eql(u8, s, "是")) return true;
    if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "no") or std.mem.eql(u8, s, "否")) return false;
    return null;
}

fn networkField(text: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, text, " \t");
    if (std.mem.eql(u8, s, "user")) return "user";
    if (std.mem.eql(u8, s, "none")) return "none";
    if (std.mem.eql(u8, s, "tap")) return "tap";
    return null;
}

fn closeModal(app: *App) void {
    if (app.modal == .terminal) closeTerminal(app);
    if (app.modal == .plugin_ui) pluginUiClose(app);
    app.modal = .none;
    app.modal_error_len = 0;
    app.shift_down = false;
    app.ctrl_down = false;
}

fn videoField(text: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, text, " \t");
    if (std.mem.eql(u8, s, "virtio-2d")) return "virtio-2d";
    if (std.mem.eql(u8, s, "virtio-gl")) return "virtio-gl";
    if (std.mem.eql(u8, s, "virtio-gl-pci")) return "virtio-gl-pci";
    if (std.mem.eql(u8, s, "vga")) return "vga";
    return null;
}

fn extractHostfwdPort(block: []const u8) ?u32 {
    var buf: [192]u8 = undefined;
    const hf = parseBlockField(block, "hostfwd", &buf);
    if (hf.len == 0) return null;
    const dash = std.mem.lastIndexOfScalar(u8, hf, '-') orelse return null;
    const colon = std.mem.lastIndexOfScalar(u8, hf[0..dash], ':') orelse return null;
    const num = hf[colon + 1 .. dash];
    if (num.len == 0) return null;
    return std.fmt.parseInt(u32, num, 10) catch null;
}

fn setModalField(app: *App, idx: usize, label: []const u8, val: []const u8) void {
    app.modal_fields[idx].label = label;
    app.modal_fields[idx].len = 0;
    fieldSet(&app.modal_fields[idx], val);
}

fn nextVmNumber(app: *App) ?u32 {
    var used = [_]bool{ false, false, false, false, false, false, false, false, false, false };
    for (0..app.count) |i| {
        if (app.vms[i].name) |nm| {
            if (nm.len >= 3 and nm[0] == 'v' and nm[1] == 'm') {
                const n = std.fmt.parseInt(u32, nm[2..], 10) catch 0;
                if (n >= 1 and n <= 9) used[n] = true;
            }
        }
    }
    if (app.count >= 9) return null;
    var n: u32 = 1;
    while (n <= 9) : (n += 1) {
        if (!used[n]) return n;
    }
    return null;
}

fn validAudioSpec(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s.len > 120) return false;
    const allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:._,-/";
    for (s) |ch| {
        if (std.mem.indexOfScalar(u8, allowed, ch) == null) return false;
    }
    return true;
}

fn validUsbBuses(s: []const u8) bool {
    if (s.len == 0) return true;
    if (s.len > 60) return false;
    var digits: usize = 0;
    for (s) |ch| {
        if (ch >= '0' and ch <= '9') { digits += 1; if (digits > 3) return false; }
        else if (ch == ',' or ch == ' ' or ch == '\t') { digits = 0; }
        else return false;
    }
    return true;
}

fn modalPagesFor(kind: ModalKind) usize {
    return if (kind == .create or kind == .config) 5 else 1;
}

fn modalPageTitle(kind: ModalKind, page: u8) []const u8 {
    _ = kind;
    return switch (page) {
        0 => "基本",
        1 => "存储",
        2 => "显示",
        3 => "网络",
        4 => "USB/音频",
        else => "",
    };
}

fn modalPageFields(kind: ModalKind, page: u8, out: *[6]usize) usize {
    switch (kind) {
        .create => {
            switch (page) {
                0 => { out[0] = 0; out[1] = 1; out[2] = 2; out[3] = 7; return 4; },
                1 => { out[0] = 3; out[1] = 4; return 2; },
                2 => { out[0] = 6; return 1; },
                3 => { out[0] = 5; out[1] = 8; return 2; },
                4 => { out[0] = 9; out[1] = 10; return 2; },
                else => return 0,
            }
        },
        .config => {
            switch (page) {
                0 => { out[0] = 0; out[1] = 1; out[2] = 5; return 3; },
                1 => { out[0] = 2; out[1] = 3; return 2; },
                2 => { out[0] = 6; return 1; },
                3 => { out[0] = 4; out[1] = 7; return 2; },
                4 => { out[0] = 8; out[1] = 9; return 2; },
                else => return 0,
            }
        },
        else => return 0,
    }
}

fn modalFieldHint(app: *const App) []const u8 {
    const idx = app.modal_focus;
    if (app.modal == .create) {
        return switch (idx) {
            0 => "名称：仅允许字母/数字/-/_，1..32 字符；创建后写入 zvmm.toml。",
            1 => "内存：建议 Alpine 256-512M，Ubuntu 1024-2048M，Windows 10 4096-8192M；\n修改现有 VM 内存需要重启 VM 才生效。",
            2 => "vCPU：Linux 常用 1-2，Windows 10 建议 2-4；不能超过主机可用核心。",
            3 => "磁盘大小（MB）：创建 qcow2 动态磁盘；建议 Linux ≥1024，Windows ≥30720。",
            4 => "ISO 安装镜像：点击字段或「选择镜像」，在 /mnt/appdata 下选择 .iso 文件。",
            5 => "网络模式：tap=桥接 br0 并自动 DHCP 获取 100.x 地址；\nuser=用户态 NAT（可选 SSH 转发）；none=无网卡。",
            6 => "显示模式：virtio-2d 通用 2D；virtio-gl 支持 OpenGL/Windows 3D；virtio-gl-pci 原生 Linux 3D（virgl/Venus）；vga 兼容旧系统。",
            7 => "自动启动：true=开机由 VMM 自动启动；false=需要手动启动。",
            8 => "SSH 转发端口：仅 user 网络生效，留空自动从 2201-2209 分配。",
            9 => "音频：映射宿主 ALSA 声卡到 guest Intel HDA；例如 plughw:0,0（ALC887 模拟声卡）；\n留空或 none 关闭。",
            10 => "USB 总线：启动 VM 时扫描指定宿主 USB 总线上的设备并直通，例如 7,8；\n热插拔设备后需重启 VM 重新扫描。",
            else => "",
        };
    }
    if (app.modal == .config) {
        return switch (idx) {
            0 => "内存：修改会触发该 VM 重启（VMM reload 自动重启）。",
            1 => "vCPU：修改会触发该 VM 重启。",
            2 => "磁盘路径：qcow2/raw 镜像路径；修改磁盘路径不会自动移动文件。",
            3 => "ISO 安装镜像：可留空移除光驱；点击字段或「选择镜像」选取 .iso。",
            4 => "网络：tap 桥接 br0 / user 用户态 NAT / none 无网卡。",
            5 => "自动启动：true=开机自动启动；false=手动启动。",
            6 => "显示：virtio-2d 通用；virtio-gl 支持 3D；virtio-gl-pci 原生 Linux 3D；vga 兼容旧系统。",
            7 => "SSH 转发端口：仅 user 网络生效，留空自动分配。",
            8 => "音频：ALSA 宿主声卡设备（如 plughw:0,0）；留空移除音频映射。",
            9 => "USB 总线：CSV 列表，如 7,8；重启 VM 时重新扫描并映射设备；留空关闭。",
            else => "",
        };
    }
    return "";
}

fn modalVisibleFields(app: *const App, out: *[6]usize) usize {
    if (app.modal == .create or app.modal == .config) {
        return modalPageFields(app.modal, app.modal_page, out);
    }
    var n: usize = 0;
    while (n < app.modal_field_count and n < out.len) : (n += 1) out[n] = n;
    return n;
}

fn modalCycleFocus(app: *App, delta: i32) void {
    var fields: [6]usize = undefined;
    const n = modalVisibleFields(app, &fields);
    if (n == 0) return;
    var pos: usize = 0;
    for (0..n) |i| {
        if (fields[i] == app.modal_focus) { pos = i; break; }
    }
    if (delta > 0) pos = (pos + 1) % n
    else pos = (pos + n - 1) % n;
    app.modal_focus = fields[pos];
    app.modal_error_len = 0;
}

fn modalSwitchPage(app: *App, delta: i32) void {
    const pages = modalPagesFor(app.modal);
    if (pages <= 1) return;
    if (delta > 0) app.modal_page = @intCast((@as(usize, app.modal_page) + 1) % pages)
    else app.modal_page = @intCast((@as(usize, app.modal_page) + pages - 1) % pages);
    var fields: [6]usize = undefined;
    const n = modalVisibleFields(app, &fields);
    if (n > 0) app.modal_focus = fields[0];
    app.modal_error_len = 0;
    app.need_redraw = true;
}

fn modalTabRect(app: *const App, idx: usize) Rect {
    const r = modalRect(app);
    const pad: u32 = 28;
    const gap: u32 = 8;
    const pages = modalPagesFor(app.modal);
    const cnt: u32 = @intCast(if (pages == 0) 1 else pages);
    const tw = (r.w - 2 * pad - (cnt - 1) * gap) / cnt;
    return .{ .x = r.x + pad + @as(u32, @intCast(idx)) * (tw + gap), .y = r.y + 60, .w = tw, .h = 30 };
}

fn modalTabAt(app: *const App, x: i32, y: i32) ?usize {
    if (app.modal != .create and app.modal != .config) return null;
    const pages = modalPagesFor(app.modal);
    for (0..pages) |i| {
        if (pointerInRect(modalTabRect(app, i), x, y)) return i;
    }
    return null;
}

fn openCreateModal(app: *App) void {
    if (app.config_path == null) {
        setStatus(app, "未找到可写配置文件");
        return;
    }
    const num = nextVmNumber(app) orelse {
        setStatus(app, "最多支持 9 个虚拟机");
        return;
    };
    var namebuf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&namebuf, "vm{d}", .{num}) catch "vm2";
    app.modal = .create;
    app.modal_target = null;
    app.modal_field_count = 11;
    app.modal_focus = 0;
    app.modal_error_len = 0;
    app.modal_page = 0;
    setModalField(app, 0, "名称", name);
    setModalField(app, 1, "内存 MB", "320");
    setModalField(app, 2, "vCPU", "1");
    setModalField(app, 3, "磁盘 MB", "1024");
    setModalField(app, 4, "ISO 安装镜像路径(可空)", "");
    setModalField(app, 5, "网络(user/none/tap)", "tap");
    setModalField(app, 6, "视频(virtio-2d/virtio-gl/virtio-gl-pci/vga)", "virtio-2d");
    setModalField(app, 7, "自动启动(true/false)", "false");
    setModalField(app, 8, "SSH 转发端口(可空=自动)", "");
    setModalField(app, 9, "音频设备(如 plughw:0,0，可空)", "");
    setModalField(app, 10, "USB 总线(如 7,8，可空)", "");
}

fn openConfigModal(app: *App, idx: usize) void {
    if (idx >= app.count) return;
    const vm = &app.vms[idx];
    const name = vm.name orelse {
        setStatus(app, "无法读取虚拟机名称");
        return;
    };
    const text = configReadText(app) orelse {
        setStatus(app, "无法读取配置文件");
        return;
    };
    const span = findVmSpan(text, name) orelse {
        setStatus(app, "配置文件中未找到该虚拟机");
        return;
    };
    const block = text[span.start..span.end];
    var buf: [128]u8 = undefined;
    const memory = parseBlockField(block, "memory", &buf);
    var mem_num: [32]u8 = undefined;
    var mem_slice: []const u8 = memory;
    if (mem_slice.len > 0 and (mem_slice[mem_slice.len - 1] == 'M' or mem_slice[mem_slice.len - 1] == 'm')) mem_slice = mem_slice[0 .. mem_slice.len - 1];
    const mn = @min(mem_num.len, mem_slice.len);
    @memcpy(mem_num[0..mn], mem_slice[0..mn]);
    var vbuf: [128]u8 = undefined;
    const vcpus = parseBlockField(block, "vcpus", &vbuf);
    var dbuf: [128]u8 = undefined;
    const disk = parseBlockField(block, "disk", &dbuf);
    var cbuf: [128]u8 = undefined;
    const cdrom = parseBlockField(block, "cdrom", &cbuf);
    var nbuf: [128]u8 = undefined;
    const net = parseBlockField(block, "network", &nbuf);
    var abuf: [128]u8 = undefined;
    const auto = parseBlockField(block, "autostart", &abuf);
    var vidbuf: [64]u8 = undefined;
    const vid = parseBlockField(block, "video", &vidbuf);
    var portbuf: [32]u8 = undefined;
    const port_opt = extractHostfwdPort(block);
    const port_s: []const u8 = if (port_opt) |pn| (std.fmt.bufPrint(&portbuf, "{d}", .{pn}) catch "") else "";

    var aubuf: [128]u8 = undefined;
    const audio = parseBlockField(block, "audio", &aubuf);
    var ubuf2: [128]u8 = undefined;
    const usbs = parseBlockField(block, "usb_buses", &ubuf2);
    app.modal = .config;
    app.modal_target = idx;
    app.modal_field_count = 10;
    app.modal_focus = 0;
    app.modal_error_len = 0;
    app.modal_page = 0;
    setModalField(app, 0, "内存 MB", if (mn > 0) mem_num[0..mn] else "320");
    setModalField(app, 1, "vCPU", if (vcpus.len > 0) vcpus else "1");
    setModalField(app, 2, "磁盘路径", disk);
    setModalField(app, 3, "ISO 安装镜像路径(可空)", cdrom);
    setModalField(app, 4, "网络(user/none/tap)", if (net.len > 0) net else "none");
    setModalField(app, 5, "自动启动(true/false)", if (auto.len > 0) auto else "false");
    setModalField(app, 6, "视频(virtio-2d/virtio-gl/virtio-gl-pci/vga)", if (vid.len > 0) vid else "virtio-2d");
    setModalField(app, 7, "SSH 转发端口", port_s);
    setModalField(app, 8, "音频设备(如 plughw:0,0，可空)", audio);
    setModalField(app, 9, "USB 总线(如 7,8，可空)", usbs);
}

fn openDeleteModal(app: *App, idx: usize) void {
    if (idx >= app.count) return;
    app.modal = .delete;
    app.modal_target = idx;
    app.modal_field_count = 1;
    app.modal_focus = 0;
    app.modal_error_len = 0;
    setModalField(app, 0, "输入 DELETE 确认", "");
}

fn allocPathSentinel(app: *App, path: []const u8) ?[:0]const u8 {
    return app.arena.dupeSentinel(u8, path, 0) catch null;
}

fn chooseHostfwdPort(text: []const u8) u32 {
    var port: u32 = 2201;
    while (port <= 2209) : (port += 1) {
        var needle: [32]u8 = undefined;
        const ns = std.fmt.bufPrint(&needle, ":{d}-:22", .{port}) catch "";
        if (ns.len > 0 and std.mem.indexOf(u8, text, ns) == null) return port;
    }
    return 2201;
}

fn modalConfirm(app: *App) void {
    switch (app.modal) {
        .none => {},
        .create => confirmCreate(app),
        .config => confirmConfig(app),
        .delete => confirmDelete(app),
        .prompt => confirmPrompt(app),
        .edit => editorSave(app),
        .network, .terminal, .files, .filepick, .plugins, .plugin_ui => {},
    }
}

fn confirmCreate(app: *App) void {
    const name = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    if (!validVmName(name)) { setModalError(app, "名称仅允许字母/数字/-/_，长度 1..32"); return; }
    for (0..app.count) |i| {
        if (app.vms[i].name) |nm| {
            if (std.mem.eql(u8, nm, name)) { setModalError(app, "同名虚拟机已存在"); return; }
        }
    }
    const mem = parseNum(fieldSlice(&app.modal_fields[1]), 64, 8192) orelse { setModalError(app, "内存需为 64..8192 MB"); return; };
    const vcpus = parseNum(fieldSlice(&app.modal_fields[2]), 1, 8) orelse { setModalError(app, "vCPU 需为 1..8"); return; };
    const disk_mb = parseNum(fieldSlice(&app.modal_fields[3]), 64, 65536) orelse { setModalError(app, "磁盘需为 64..65536 MB"); return; };
    const iso = std.mem.trim(u8, fieldSlice(&app.modal_fields[4]), " \t");
    if (iso.len > 0 and !validPath(iso)) { setModalError(app, "ISO 路径无效"); return; }
    const net = networkField(fieldSlice(&app.modal_fields[5])) orelse { setModalError(app, "网络只能是 user、none 或 tap"); return; };
    const video = videoField(fieldSlice(&app.modal_fields[6])) orelse { setModalError(app, "视频只能是 virtio-2d、virtio-gl、virtio-gl-pci 或 vga"); return; };
    const autostart = parseBoolField(fieldSlice(&app.modal_fields[7])) orelse { setModalError(app, "自动启动只能是 true 或 false"); return; };
    const audio = std.mem.trim(u8, fieldSlice(&app.modal_fields[9]), " \t");
    if (!validAudioSpec(audio)) { setModalError(app, "音频设备格式无效（示例 plughw:0,0）"); return; }
    const usb_buses = std.mem.trim(u8, fieldSlice(&app.modal_fields[10]), " \t");
    if (!validUsbBuses(usb_buses)) { setModalError(app, "USB 总线格式应为逗号分隔的数字，如 7,8"); return; }
    const text = configReadText(app) orelse { setModalError(app, "无法读取配置文件"); return; };

    var port: u32 = 0;
    if (std.mem.eql(u8, net, "user")) {
        const port_s = std.mem.trim(u8, fieldSlice(&app.modal_fields[8]), " \t");
        if (port_s.len == 0) {
            port = chooseHostfwdPort(text);
        } else {
            port = parseNum(port_s, 1, 65535) orelse { setModalError(app, "SSH 转发端口需为 1..65535"); return; };
            var needle: [32]u8 = undefined;
            const ns = std.fmt.bufPrint(&needle, ":{d}-:22", .{port}) catch "";
            if (std.mem.indexOf(u8, text, ns) != null) { setModalError(app, "该 SSH 转发端口已被占用"); return; }
        }
    }

    var disk_buf: [200]u8 = undefined;
    const disk = std.fmt.bufPrint(&disk_buf, "/mnt/appdata/disks/alpine-{s}.qcow2", .{name}) catch { setModalError(app, "路径过长"); return; };
    const dz = allocPathSentinel(app, disk) orelse { setModalError(app, "内存不足"); return; };
    if (c.zvmm_path_exists(dz.ptr) != 0) { setModalError(app, "目标磁盘已存在"); return; }
    if (c.zvmm_create_disk(dz.ptr, @intCast(disk_mb)) != 0) { setModalError(app, "qemu-img 创建磁盘失败"); return; }

    var blk: std.ArrayList(u8) = .empty;
    const ally = app.arena;
    const appendFmt = struct {
        fn add(list: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
            const s2 = std.fmt.allocPrint(a, fmt, args) catch return;
            list.appendSlice(a, s2) catch {};
        }
    }.add;
    appendFmt(&blk, ally, "\n[[vm]]\nname = \"{s}\"\nmemory = \"{d}M\"\nvcpus = {d}\nvideo = \"{s}\"\ndisk = \"{s}\"\ndisk_if = \"virtio\"\n", .{ name, mem, vcpus, video, disk });
    if (iso.len > 0) appendFmt(&blk, ally, "cdrom = \"{s}\"\n", .{iso});
    appendFmt(&blk, ally, "serial = true\nnetwork = \"{s}\"\n", .{net});
    if (std.mem.eql(u8, net, "user")) appendFmt(&blk, ally, "hostfwd = [\"tcp:0.0.0.0:{d}-:22\"]\n", .{port});
    if (audio.len > 0) appendFmt(&blk, ally, "audio = \"{s}\"\n", .{audio});
    if (usb_buses.len > 0) appendFmt(&blk, ally, "usb_buses = \"{s}\"\n", .{usb_buses});
    appendFmt(&blk, ally, "autostart = {s}\ngrid = true\n", .{if (autostart) "true" else "false"});
    const block = blk.toOwnedSlice(ally) catch { setModalError(app, "内存不足"); return; };

    var newtext: std.ArrayList(u8) = .empty;
    newtext.appendSlice(ally, text) catch { setModalError(app, "内存不足"); return; };
    if (text.len > 0 and text[text.len - 1] != '\n') newtext.append(ally, '\n') catch {};
    newtext.appendSlice(ally, block) catch { setModalError(app, "内存不足"); return; };
    const out = newtext.toOwnedSlice(ally) catch { setModalError(app, "内存不足"); return; };
    if (!configWriteText(app, out)) { setModalError(app, "写入配置失败"); _ = c.zvmm_remove_file(dz.ptr); return; }
    vmmSend(app, "reload\n");
    setStatus(app, "已创建虚拟机，正在重载配置");
    logEvent(app, 3, "已创建 {s}", .{name});
    closeModal(app);
}

fn confirmConfig(app: *App) void {
    const idx = app.modal_target orelse { closeModal(app); return; };
    if (idx >= app.count) { closeModal(app); return; }
    const name = app.vms[idx].name orelse { closeModal(app); return; };
    const mem = parseNum(fieldSlice(&app.modal_fields[0]), 64, 8192) orelse { setModalError(app, "内存需为 64..8192 MB"); return; };
    const vcpus = parseNum(fieldSlice(&app.modal_fields[1]), 1, 8) orelse { setModalError(app, "vCPU 需为 1..8"); return; };
    const disk = std.mem.trim(u8, fieldSlice(&app.modal_fields[2]), " \t");
    if (!validPath(disk)) { setModalError(app, "磁盘路径无效"); return; }
    const iso = std.mem.trim(u8, fieldSlice(&app.modal_fields[3]), " \t");
    if (iso.len > 0 and !validPath(iso)) { setModalError(app, "ISO 路径无效"); return; }
    const net = networkField(fieldSlice(&app.modal_fields[4])) orelse { setModalError(app, "网络只能是 user、none 或 tap"); return; };
    const auto = parseBoolField(fieldSlice(&app.modal_fields[5])) orelse { setModalError(app, "自动启动只能是 true 或 false"); return; };
    const video = videoField(fieldSlice(&app.modal_fields[6])) orelse { setModalError(app, "视频只能是 virtio-2d、virtio-gl、virtio-gl-pci 或 vga"); return; };
    const audio_cfg = std.mem.trim(u8, fieldSlice(&app.modal_fields[8]), " \t");
    if (!validAudioSpec(audio_cfg)) { setModalError(app, "音频设备格式无效（示例 plughw:0,0）"); return; }
    const usb_cfg = std.mem.trim(u8, fieldSlice(&app.modal_fields[9]), " \t");
    if (!validUsbBuses(usb_cfg)) { setModalError(app, "USB 总线格式应为逗号分隔的数字，如 7,8"); return; }
    const text = configReadText(app) orelse { setModalError(app, "无法读取配置文件"); return; };
    const span = findVmSpan(text, name) orelse { setModalError(app, "配置文件中未找到该虚拟机"); return; };
    var block = text[span.start..span.end];
    const old_port = extractHostfwdPort(block);
    const port_s = std.mem.trim(u8, fieldSlice(&app.modal_fields[7]), " \t");
    var port: u32 = 0;
    if (std.mem.eql(u8, net, "user")) {
        if (port_s.len == 0) {
            port = old_port orelse chooseHostfwdPort(text);
        } else {
            port = parseNum(port_s, 1, 65535) orelse { setModalError(app, "SSH 转发端口需为 1..65535"); return; };
        }
    }
    var mem_rhs: [64]u8 = undefined;
    const mem_s = std.fmt.bufPrint(&mem_rhs, "\"{d}M\"", .{mem}) catch "\"320M\"";
    block = setBlockField(app.arena, block, "memory", mem_s);
    var vc_rhs: [32]u8 = undefined;
    const vc_s = std.fmt.bufPrint(&vc_rhs, "{d}", .{vcpus}) catch "1";
    block = setBlockField(app.arena, block, "vcpus", vc_s);
    const disk_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{disk}) catch { setModalError(app, "内存不足"); return; };
    block = setBlockField(app.arena, block, "disk", disk_rhs);
    if (iso.len > 0) {
        const iso_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{iso}) catch { setModalError(app, "内存不足"); return; };
        block = setBlockField(app.arena, block, "cdrom", iso_rhs);
    } else {
        block = removeBlockField(app.arena, block, "cdrom");
    }
    const net_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{net}) catch { setModalError(app, "内存不足"); return; };
    block = setBlockField(app.arena, block, "network", net_rhs);
    const vid_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{video}) catch { setModalError(app, "内存不足"); return; };
    block = setBlockField(app.arena, block, "video", vid_rhs);
    block = setBlockField(app.arena, block, "autostart", if (auto) "true" else "false");
    if (audio_cfg.len > 0) {
        const a_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{audio_cfg}) catch { setModalError(app, "内存不足"); return; };
        block = setBlockField(app.arena, block, "audio", a_rhs);
    } else block = removeBlockField(app.arena, block, "audio");
    if (usb_cfg.len > 0) {
        const u_rhs = std.fmt.allocPrint(app.arena, "\"{s}\"", .{usb_cfg}) catch { setModalError(app, "内存不足"); return; };
        block = setBlockField(app.arena, block, "usb_buses", u_rhs);
    } else block = removeBlockField(app.arena, block, "usb_buses");
    if (std.mem.eql(u8, net, "user")) {
        const hf_rhs = std.fmt.allocPrint(app.arena, "[\"tcp:0.0.0.0:{d}-:22\"]", .{port}) catch { setModalError(app, "内存不足"); return; };
        block = setBlockField(app.arena, block, "hostfwd", hf_rhs);
    } else {
        block = removeBlockField(app.arena, block, "hostfwd");
    }
    const out = replaceTextSpan(app.arena, text, span, block);
    if (!configWriteText(app, out)) { setModalError(app, "写入配置失败"); return; }
    vmmSend(app, "reload\n");
    setStatus(app, "配置已保存，正在重载/重启虚拟机");
    logEvent(app, 0, "已更新 {s} 配置", .{name});
    closeModal(app);
}

fn confirmDelete(app: *App) void {
    const idx = app.modal_target orelse { closeModal(app); return; };
    if (idx >= app.count) { closeModal(app); return; }
    const confirm = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    if (!std.mem.eql(u8, confirm, "DELETE")) { setModalError(app, "请输入大写 DELETE 确认删除"); return; }
    const name = app.vms[idx].name orelse { closeModal(app); return; };
    const text = configReadText(app) orelse { setModalError(app, "无法读取配置文件"); return; };
    const span = findVmSpan(text, name) orelse { setModalError(app, "配置文件中未找到该虚拟机"); return; };
    const block = text[span.start..span.end];
    var dbuf: [220]u8 = undefined;
    const disk = parseBlockField(block, "disk", &dbuf);
    var cbuf: [220]u8 = undefined;
    const cdrom = parseBlockField(block, "cdrom", &cbuf);
    const out = replaceTextSpan(app.arena, text, span, "");
    if (!configWriteText(app, out)) { setModalError(app, "写入配置失败"); return; }
    vmmSendFmt(app, "stop {s}\n", .{name});
    vmmSend(app, "reload\n");
    // schedule file deletion after VMM stopped/removed VM
    if (std.mem.startsWith(u8, disk, "/mnt/appdata/disks/") and !std.mem.endsWith(u8, disk, "alpine-base.qcow2")) {
        const n = @min(app.pending_del_disk.len, disk.len);
        @memcpy(app.pending_del_disk[0..n], disk[0..n]);
        app.pending_del_disk_len = n;
    }
    if (std.mem.startsWith(u8, cdrom, "/mnt/appdata/seeds/")) {
        const n = @min(app.pending_del_iso.len, cdrom.len);
        @memcpy(app.pending_del_iso[0..n], cdrom[0..n]);
        app.pending_del_iso_len = n;
    }
    app.pending_del_at_ms = nowMs() + 1500;
    setStatus(app, "虚拟机已删除");
    logEvent(app, 1, "已删除 {s}", .{name});
    closeModal(app);
}

fn processPendingDelete(app: *App) void {
    if (app.pending_del_at_ms == 0) return;
    const now = nowMs();
    if (now < app.pending_del_at_ms) return;
    if (app.pending_del_disk_len > 0) {
        if (allocPathSentinel(app, app.pending_del_disk[0..app.pending_del_disk_len])) |pz| {
            _ = c.zvmm_remove_file(pz.ptr);
        }
        app.pending_del_disk_len = 0;
    }
    if (app.pending_del_iso_len > 0) {
        if (allocPathSentinel(app, app.pending_del_iso[0..app.pending_del_iso_len])) |pz| {
            _ = c.zvmm_remove_file(pz.ptr);
        }
        app.pending_del_iso_len = 0;
    }
    app.pending_del_at_ms = 0;
}

fn copyFixed(dst: []u8, lenp: *usize, text: []const u8) void {
    const n = @min(dst.len, text.len);
    if (n > 0) {
        const dp = @intFromPtr(dst.ptr);
        const sp = @intFromPtr(text.ptr);
        if (sp < dp + n and dp < sp + n) {
            if (dp <= sp) {
                std.mem.copyForwards(u8, dst[0..n], text[0..n]);
            } else {
                std.mem.copyBackwards(u8, dst[0..n], text[0..n]);
            }
        } else {
            @memcpy(dst[0..n], text[0..n]);
        }
    }
    lenp.* = n;
}

fn refreshNetwork(app: *App) void {
    const n = c.zvmm_net_info(@ptrCast(&app.net_info), app.net_info.len);
    app.net_info_len = if (n > 0) @intCast(n) else 0;
}

fn netInfoField(app: *const App, key: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (line.len <= key.len) continue;
        if (!std.mem.startsWith(u8, line, key)) continue;
        if (line[key.len] != ' ') continue;
        const rest = std.mem.trim(u8, line[key.len + 1 ..], " \t\r");
        const n = @min(out.len, rest.len);
        @memcpy(out[0..n], rest[0..n]);
        return out[0..n];
    }
    return "";
}

fn ifaceIsVirtual(name: []const u8) bool {
    if (std.mem.eql(u8, name, "lo")) return true;
    const prefixes = [_][]const u8{ "br", "virbr", "docker", "veth", "tap", "tun", "ztr" };
    for (prefixes) |pfx| {
        if (std.mem.startsWith(u8, name, pfx)) return true;
    }
    return false;
}

fn netIfName(app: *const App, out: []u8) []const u8 {
    var first: []const u8 = "";
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "IF ")) continue;
        const rest = line[3..];
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        if (sp == 0) continue;
        const name = rest[0..sp];
        if (first.len == 0) first = name;
        if (!ifaceIsVirtual(name)) {
            const n = @min(out.len, name.len);
            @memcpy(out[0..n], name[0..n]);
            return out[0..n];
        }
    }
    if (first.len > 0) {
        const n = @min(out.len, first.len);
        @memcpy(out[0..n], first[0..n]);
        return out[0..n];
    }
    const n = @min(out.len, 4);
    @memcpy(out[0..n], "eth0"[0..n]);
    return out[0..n];
}

fn findSectionSpan(text: []const u8, header: []const u8) ?ByteSpan {
    var pos: usize = 0;
    var start: ?usize = null;
    while (pos <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = std.mem.trim(u8, text[pos..end], " \t\r");
        if (start == null) {
            if (std.mem.eql(u8, line, header)) start = pos;
        } else if (line.len > 0 and line[0] == '[') {
            return .{ .start = start.?, .end = pos };
        }
        if (end == text.len) break;
        pos = end + 1;
    }
    if (start) |st| return .{ .start = st, .end = text.len };
    return null;
}

fn getSystemField(app: *App, key: []const u8, out: []u8) []const u8 {
    const text = configReadText(app) orelse return "";
    const span = findSectionSpan(text, "[system]") orelse return "";
    return parseBlockField(text[span.start..span.end], key, out);
}

fn validIPv4(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    var parts: usize = 0;
    while (it.next()) |p| {
        if (p.len == 0 or p.len > 3) return false;
        parts += 1;
        const v = std.fmt.parseInt(u32, p, 10) catch return false;
        if (v > 255) return false;
    }
    return parts == 4;
}

fn validCidr(s: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return false;
    if (!validIPv4(s[0..slash])) return false;
    const prefix = std.fmt.parseInt(u32, s[slash + 1 ..], 10) catch return false;
    return prefix <= 32;
}

fn validIfaceName(s: []const u8) bool {
    if (s.len == 0 or s.len > 15) return false;
    for (s) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return false;
    }
    return true;
}

fn readFileArena(app: *App, path: []const u8) ?[]const u8 {
    const pz = allocPathSentinel(app, path) orelse return null;
    var len: usize = 0;
    const raw = c.zvmm_read_file(pz.ptr, &len);
    if (raw == null) return null;
    defer c.free(@ptrCast(raw));
    return app.arena.dupe(u8, raw[0..len]) catch null;
}

fn writePathFile(app: *App, path: []const u8, data: []const u8) bool {
    const pz = allocPathSentinel(app, path) orelse return false;
    return c.zvmm_write_file(pz.ptr, data.ptr, data.len) == 0;
}

fn backupConfigFile(app: *App, path: []const u8) void {
    const old = readFileArena(app, path) orelse return;
    if (old.len == 0) return;
    var bp: [260]u8 = undefined;
    const bpath = std.fmt.bufPrint(&bp, "{s}.bak", .{path}) catch return;
    _ = writePathFile(app, bpath, old);
}

fn confTextVal(text: []const u8, key: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len <= key.len) continue;
        if (!std.mem.startsWith(u8, line, key)) continue;
        if (line[key.len] != '=') continue;
        const v = std.mem.trim(u8, line[key.len + 1 ..], " \t\r");
        const n = @min(out.len, v.len);
        @memcpy(out[0..n], v[0..n]);
        return out[0..n];
    }
    return "";
}

fn netInfoValue(app: *const App, prefix: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const v = std.mem.trim(u8, line[prefix.len..], " \t\r");
        const n = @min(out.len, v.len);
        @memcpy(out[0..n], v[0..n]);
        return out[0..n];
    }
    return "";
}

fn netInfoAllDns(app: *const App, out: []u8) []const u8 {
    var used: usize = 0;
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "DNS ")) continue;
        const v = std.mem.trim(u8, line[4..], " \t\r");
        if (v.len == 0) continue;
        if (used > 0 and used + 2 < out.len) {
            out[used] = ','; out[used + 1] = ' '; used += 2;
        }
        const n = @min(out.len - used, v.len);
        @memcpy(out[used .. used + n], v[0..n]);
        used += n;
    }
    return out[0..used];
}

fn netFindIfaceLine(app: *const App, iface: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "IF ")) continue;
        var tok = std.mem.tokenizeAny(u8, line, " \t");
        _ = tok.next() orelse continue;
        const nm = tok.next() orelse continue;
        if (!std.mem.eql(u8, nm, iface)) continue;
        const n = @min(out.len, line.len);
        @memcpy(out[0..n], line[0..n]);
        return out[0..n];
    }
    return "";
}

fn netLineVal(line: []const u8, key: []const u8, out: []u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    while (it.next()) |tok| {
        if (tok.len <= key.len) continue;
        if (!std.mem.startsWith(u8, tok, key)) continue;
        if (tok[key.len] != '=') continue;
        const v = tok[key.len + 1 ..];
        const n = @min(out.len, v.len);
        @memcpy(out[0..n], v[0..n]);
        return out[0..n];
    }
    return "";
}

fn netIfaceIpPrefix(app: *const App, iface: []const u8, out: []u8) []const u8 {
    var lbuf: [512]u8 = undefined;
    const line = netFindIfaceLine(app, iface, &lbuf);
    if (line.len == 0) return "";
    var tok = std.mem.tokenizeAny(u8, line, " \t");
    _ = tok.next() orelse return "";
    _ = tok.next() orelse return "";
    const ip = tok.next() orelse return "";
    if (std.mem.eql(u8, ip, "-")) return "";
    const n = @min(out.len, ip.len);
    @memcpy(out[0..n], ip[0..n]);
    return out[0..n];
}

fn netFirstWifiIface(app: *const App, out: []u8) []const u8 {
    var fallback: []const u8 = "";
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "IF ")) continue;
        var kvbuf: [32]u8 = undefined;
        if (!std.mem.eql(u8, netLineVal(line, "type", &kvbuf), "wifi")) continue;
        var tok = std.mem.tokenizeAny(u8, line, " \t");
        _ = tok.next() orelse continue;
        const nm = tok.next() orelse continue;
        if (std.mem.eql(u8, nm, "wlan0")) {
            const n = @min(out.len, nm.len);
            @memcpy(out[0..n], nm[0..n]);
            return out[0..n];
        }
        if (fallback.len == 0) fallback = nm;
    }
    if (fallback.len > 0) {
        const n = @min(out.len, fallback.len);
        @memcpy(out[0..n], fallback[0..n]);
        return out[0..n];
    }
    const def = "wlan0";
    const n = @min(out.len, def.len);
    @memcpy(out[0..n], def[0..n]);
    return out[0..n];
}

fn ipv4ToU32(s: []const u8) ?u32 {
    if (!validIPv4(s)) return null;
    var it = std.mem.splitScalar(u8, s, '.');
    var v: u32 = 0;
    while (it.next()) |p| {
        const n = std.fmt.parseInt(u32, p, 10) catch return null;
        v = (v << 8) | (n & 0xFF);
    }
    return v;
}

fn validDnsList(s: []const u8) bool {
    if (s.len == 0) return false;
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and (s[i] == ',' or s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
        if (i >= s.len) break;
        const st = i;
        while (i < s.len and s[i] != ',' and s[i] != ' ' and s[i] != '\t') : (i += 1) {}
        if (!validIPv4(s[st..i])) return false;
        count += 1;
    }
    return count > 0;
}

fn setNetErrorFromLog(app: *App, prefix: []const u8, log_path: []const u8) void {
    var buf: [200]u8 = undefined;
    var detail: []const u8 = "";
    if (readFileArena(app, log_path)) |txt| {
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            detail = line;
            break;
        }
    }
    const msg = if (detail.len > 0)
        std.fmt.bufPrint(&buf, "{s}: {s}", .{ prefix, detail }) catch prefix
    else
        prefix;
    setModalError(app, msg);
}

fn netTabRect(app: *const App, idx: usize) Rect {
    const r = modalRect(app);
    const pad: u32 = 28;
    const gap: u32 = 8;
    const tw = (r.w - 2 * pad - 3 * gap) / 4;
    return .{ .x = r.x + pad + @as(u32, @intCast(idx)) * (tw + gap), .y = r.y + 60, .w = tw, .h = 32 };
}

fn netTabAt(app: *const App, x: i32, y: i32) ?usize {
    if (app.modal != .network) return null;
    for (0..4) |i| {
        if (pointerInRect(netTabRect(app, i), x, y)) return i;
    }
    return null;
}

fn copyTrunc(out: []u8, src: []const u8) []const u8 {
    const n = @min(out.len, src.len);
    @memcpy(out[0..n], src[0..n]);
    return out[0..n];
}

fn loadNetworkTab(app: *App, tab: u8) void {
    refreshNetwork(app);
    app.modal = .network;
    app.net_tab = tab;
    app.modal_error_len = 0;
    app.modal_focus = 0;
    switch (tab) {
        0 => {
            app.modal_field_count = 4;
            var hbuf: [64]u8 = undefined;
            var host = netInfoValue(app, "HOST ", &hbuf);
            if (host.len == 0) {
                var ifb: [64]u8 = undefined;
                host = netIfName(app, &ifb);
                // copy to persistent-ish buffer below via setModalField
                setModalField(app, 0, "主机接口(如 eth0/wlan0)", host);
            } else {
                setModalField(app, 0, "主机接口(如 eth0/wlan0)", host);
            }
            var ib: [64]u8 = undefined;
            const ip = netIfaceIpPrefix(app, host, &ib);
            var gwb: [64]u8 = undefined;
            var gw = netInfoValue(app, "GW ", &gwb);
            if (std.mem.eql(u8, gw, "-")) gw = "";
            var dnsb: [256]u8 = undefined;
            const dns = netInfoAllDns(app, &dnsb);
            setModalField(app, 1, "主机 IPv4/前缀(留空=DHCP)", ip);
            setModalField(app, 2, "主机网关", gw);
            setModalField(app, 3, "主机 DNS(逗号分隔)", dns);
        },
        1 => {
            app.modal_field_count = 8;
            const txt = readFileArena(app, "/mnt/appdata/config/bridge.conf");
            var brbuf: [512]u8 = undefined;
            var brline: []const u8 = "";
            var lit = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
            while (lit.next()) |line| {
                if (std.mem.startsWith(u8, line, "BRIDGE ")) {
                    const n = @min(brbuf.len, line.len);
                    @memcpy(brbuf[0..n], line[0..n]);
                    brline = brbuf[0..n];
                    break;
                }
            }
            var b_name: [64]u8 = undefined;
            var b_addr: [64]u8 = undefined;
            var b_ps: [64]u8 = undefined;
            var b_pe: [64]u8 = undefined;
            var b_lease: [32]u8 = undefined;
            var b_dns: [256]u8 = undefined;
            var b_up: [64]u8 = undefined;
            var b_tmp: [256]u8 = undefined;
            var name: []const u8 = if (txt) |t| confTextVal(t, "name", &b_name) else "";
            if (name.len == 0) name = copyTrunc(&b_name, if (brline.len > 0) blk: {
                const v = netLineVal(brline, "name", &b_tmp);
                break :blk if (v.len > 0) v else "br0";
            } else "br0");
            var addr: []const u8 = if (txt) |t| confTextVal(t, "addr", &b_addr) else "";
            if (addr.len == 0) {
                var defaddr: []const u8 = "192.168.100.1/24";
                if (brline.len > 0) {
                    const v = netLineVal(brline, "ip", &b_tmp);
                    if (v.len > 0 and !std.mem.eql(u8, v, "-")) defaddr = v;
                }
                addr = copyTrunc(&b_addr, defaddr);
            }
            var ps: []const u8 = if (txt) |t| confTextVal(t, "pool_start", &b_ps) else "";
            var pe: []const u8 = if (txt) |t| confTextVal(t, "pool_end", &b_pe) else "";
            if (ps.len == 0 or pe.len == 0) {
                var need_ps = ps.len == 0;
                var need_pe = pe.len == 0;
                var pool_start_s: []const u8 = "192.168.100.100";
                var pool_end_s: []const u8 = "192.168.100.199";
                if (brline.len > 0) {
                    const pool = netLineVal(brline, "pool", &b_tmp);
                    if (std.mem.indexOfScalar(u8, pool, '-')) |dash| {
                        pool_start_s = pool[0..dash];
                        pool_end_s = pool[dash + 1 ..];
                    }
                }
                if (need_ps) { ps = copyTrunc(&b_ps, pool_start_s); need_ps = false; }
                if (need_pe) { pe = copyTrunc(&b_pe, pool_end_s); need_pe = false; }
            }
            var lease_s: []const u8 = if (txt) |t| confTextVal(t, "lease", &b_lease) else "";
            if (lease_s.len == 0) {
                var deflease: []const u8 = "86400";
                if (brline.len > 0) {
                    const v = netLineVal(brline, "lease", &b_tmp);
                    if (v.len > 0) deflease = v;
                }
                lease_s = copyTrunc(&b_lease, deflease);
            }
            var dns: []const u8 = if (txt) |t| confTextVal(t, "dns", &b_dns) else "";
            if (dns.len == 0 and brline.len > 0) {
                const v = netLineVal(brline, "dns", &b_tmp);
                if (v.len > 0 and !std.mem.eql(u8, v, "-")) dns = copyTrunc(&b_dns, v);
            }
            if (dns.len == 0) dns = netInfoAllDns(app, &b_dns);
            var nat0_b: [32]u8 = undefined;
            var nat0: []const u8 = if (txt) |t| confTextVal(t, "nat", &nat0_b) else "";
            if (nat0.len == 0 and brline.len > 0) {
                const v = netLineVal(brline, "nat", &b_tmp);
                if (std.mem.eql(u8, v, "off")) nat0 = copyTrunc(&nat0_b, "0") else if (std.mem.eql(u8, v, "on")) nat0 = copyTrunc(&nat0_b, "1");
            }
            var up0: []const u8 = if (txt) |t| confTextVal(t, "uplink", &b_up) else "";
            if (up0.len == 0 and brline.len > 0) {
                const v = netLineVal(brline, "uplink", &b_tmp);
                if (v.len > 0 and !std.mem.eql(u8, v, "-")) up0 = copyTrunc(&b_up, v);
            }
            var nat_field_b: [64]u8 = undefined;
            var nat_field: []const u8 = "auto";
            if (std.mem.eql(u8, nat0, "0") or std.mem.eql(u8, nat0, "off")) {
                nat_field = copyTrunc(&nat_field_b, "none");
            } else if (up0.len > 0 and !std.mem.eql(u8, up0, "auto")) {
                nat_field = copyTrunc(&nat_field_b, up0);
            } else {
                nat_field = copyTrunc(&nat_field_b, "auto");
            }
            var defnet: []const u8 = "tap";
            if (configReadText(app)) |text| {
                if (findVmSpan(text, "vm1")) |sp| {
                    var nb: [32]u8 = undefined;
                    const nm = parseBlockField(text[sp.start..sp.end], "network", &nb);
                    if (nm.len > 0) defnet = if (networkField(nm)) |v| v else "tap";
                }
            }
            setModalField(app, 0, "网桥名", name);
            setModalField(app, 1, "网桥 IPv4/前缀", addr);
            setModalField(app, 2, "DHCP 起始 IP", ps);
            setModalField(app, 3, "DHCP 结束 IP", pe);
            setModalField(app, 4, "DHCP 租期(秒)", lease_s);
            setModalField(app, 5, "下发 VM 的 DNS(逗号分隔)", dns);
            setModalField(app, 6, "NAT 出口(auto/网卡/none)", nat_field);
            setModalField(app, 7, "默认 VM 网络(user/none/tap)", defnet);
        },
        2 => {
            app.modal_field_count = 3;
            var wb: [64]u8 = undefined;
            const wif = netFirstWifiIface(app, &wb);
            setModalField(app, 0, "无线接口(wlan0/wlan1)", wif);
            setModalField(app, 1, "Wi-Fi SSID", "");
            setModalField(app, 2, "密码(WPA2/3，开放网络留空)", "");
        },
        else => {
            app.modal_field_count = 0;
        },
    }
    app.need_redraw = true;
}

fn openNetworkModal(app: *App) void {
    loadNetworkTab(app, 0);
}

fn applyHostNetwork(app: *App) void {
    if (app.modal_field_count < 4) return;
    const iface = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    const ip = std.mem.trim(u8, fieldSlice(&app.modal_fields[1]), " \t");
    const gw = std.mem.trim(u8, fieldSlice(&app.modal_fields[2]), " \t");
    const dns = std.mem.trim(u8, fieldSlice(&app.modal_fields[3]), " \t");
    if (!validIfaceName(iface)) { setModalError(app, "接口名无效（仅字母/数字/._-，长度<=15）"); return; }
    var lbuf: [512]u8 = undefined;
    if (netFindIfaceLine(app, iface, &lbuf).len == 0) { setModalError(app, "未找到该网络接口"); return; }
    if (ip.len > 0 and !validCidr(ip)) { setModalError(app, "主机 IP 格式应为 a.b.c.d/前缀"); return; }
    if (gw.len > 0 and !validIPv4(gw)) { setModalError(app, "网关格式应为 IPv4"); return; }
    if (dns.len > 0 and !validDnsList(dns)) { setModalError(app, "DNS 需为逗号/空格分隔的多个 IPv4"); return; }
    backupConfigFile(app, "/mnt/appdata/config/network.conf");
    const ifz = app.arena.dupeSentinel(u8, iface, 0) catch { setModalError(app, "内存不足"); return; };
    const ipz = app.arena.dupeSentinel(u8, ip, 0) catch { setModalError(app, "内存不足"); return; };
    const gwz = app.arena.dupeSentinel(u8, gw, 0) catch { setModalError(app, "内存不足"); return; };
    const dnsz = app.arena.dupeSentinel(u8, dns, 0) catch { setModalError(app, "内存不足"); return; };
    const rc = c.zvmm_host_net_apply(ifz.ptr, ipz.ptr, gwz.ptr, dnsz.ptr);
    if (rc != 0) {
        setNetErrorFromLog(app, "应用主机网络失败", "/run/zvmm-host-net-last.log");
        return;
    }
    var conf: [768]u8 = undefined;
    const cs = if (ip.len == 0)
        std.fmt.bufPrint(&conf, "mode=dhcp\niface={s}\n", .{iface}) catch ""
    else
        std.fmt.bufPrint(&conf, "mode=static\niface={s}\naddr={s}\ngw={s}\ndns={s}\n", .{ iface, ip, gw, dns }) catch "";
    if (cs.len > 0) _ = writePathFile(app, "/mnt/appdata/config/network.conf", cs);
    refreshNetwork(app);
    app.modal_error_len = 0;
    setStatus(app, if (ip.len == 0) "主机网络已切换为 DHCP" else "主机静态网络已应用（旧配置备份为 .bak）");
    logEvent(app, 3, "主机网络 {s}: {s}", .{ iface, if (ip.len == 0) "DHCP" else ip });
    app.need_redraw = true;
}

fn restoreHostBackup(app: *App) void {
    const bak = readFileArena(app, "/mnt/appdata/config/network.conf.bak") orelse {
        setModalError(app, "没有可恢复的配置备份 network.conf.bak");
        return;
    };
    var ifb: [64]u8 = undefined;
    var modeb: [32]u8 = undefined;
    var addrb: [64]u8 = undefined;
    var gwb: [64]u8 = undefined;
    var dnsb: [256]u8 = undefined;
    const iface = confTextVal(bak, "iface", &ifb);
    const mode = confTextVal(bak, "mode", &modeb);
    const addr = confTextVal(bak, "addr", &addrb);
    const gw = confTextVal(bak, "gw", &gwb);
    const dns = confTextVal(bak, "dns", &dnsb);
    if (!validIfaceName(iface)) { setModalError(app, "备份配置缺少有效 iface"); return; }
    const static = std.mem.eql(u8, mode, "static") and addr.len > 0;
    if (static and !validCidr(addr)) { setModalError(app, "备份配置 addr 无效"); return; }
    if (static and gw.len > 0 and !validIPv4(gw)) { setModalError(app, "备份配置 gw 无效"); return; }
    if (static and dns.len > 0 and !validDnsList(dns)) { setModalError(app, "备份配置 dns 无效"); return; }
    const ifz = app.arena.dupeSentinel(u8, iface, 0) catch return;
    const ipz = app.arena.dupeSentinel(u8, if (static) addr else "", 0) catch return;
    const gwz = app.arena.dupeSentinel(u8, if (static) gw else "", 0) catch return;
    const dnsz = app.arena.dupeSentinel(u8, if (static) dns else "", 0) catch return;
    if (c.zvmm_host_net_apply(ifz.ptr, ipz.ptr, gwz.ptr, dnsz.ptr) != 0) {
        setNetErrorFromLog(app, "恢复备份失败", "/run/zvmm-host-net-last.log");
        return;
    }
    _ = writePathFile(app, "/mnt/appdata/config/network.conf", bak);
    refreshNetwork(app);
    app.modal_error_len = 0;
    setStatus(app, "已恢复上次主机网络配置");
    app.need_redraw = true;
}

fn applyVirtualNetwork(app: *App) void {
    if (app.modal_field_count < 8) return;
    const bridge = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    const addr = std.mem.trim(u8, fieldSlice(&app.modal_fields[1]), " \t");
    const pstart = std.mem.trim(u8, fieldSlice(&app.modal_fields[2]), " \t");
    const pend = std.mem.trim(u8, fieldSlice(&app.modal_fields[3]), " \t");
    const lease_s = std.mem.trim(u8, fieldSlice(&app.modal_fields[4]), " \t");
    const dns = std.mem.trim(u8, fieldSlice(&app.modal_fields[5]), " \t");
    const nat_field = std.mem.trim(u8, fieldSlice(&app.modal_fields[6]), " \t");
    const mode_in = std.mem.trim(u8, fieldSlice(&app.modal_fields[7]), " \t");
    const mode = networkField(mode_in) orelse { setModalError(app, "默认 VM 网络只能是 user、none 或 tap"); return; };
    if (!validIfaceName(bridge)) { setModalError(app, "网桥名仅允许字母/数字/._-，长度<=15"); return; }
    if (!validCidr(addr)) { setModalError(app, "网桥地址格式应为 a.b.c.d/前缀"); return; }
    const slash = std.mem.indexOfScalar(u8, addr, '/') orelse return;
    const host_ip_s = addr[0..slash];
    const prefix = std.fmt.parseInt(u32, addr[slash + 1 ..], 10) catch { setModalError(app, "网桥前缀无效"); return; };
    if (prefix > 32) { setModalError(app, "网桥前缀无效"); return; }
    const host_u = ipv4ToU32(host_ip_s) orelse { setModalError(app, "网桥 IP 无效"); return; };
    const ps_u = ipv4ToU32(pstart) orelse { setModalError(app, "DHCP 起始 IP 无效"); return; };
    const pe_u = ipv4ToU32(pend) orelse { setModalError(app, "DHCP 结束 IP 无效"); return; };
    const mask: u32 = if (prefix == 0) 0 else (@as(u32, 0xFFFFFFFF) << @intCast(32 - prefix));
    const net_u = host_u & mask;
    if ((ps_u & mask) != net_u or (pe_u & mask) != net_u) { setModalError(app, "DHCP 地址池必须与网桥在同一网段"); return; }
    if (ps_u == host_u or pe_u == host_u) { setModalError(app, "DHCP 地址池不能包含网桥宿主 IP"); return; }
    if (ps_u > pe_u) { setModalError(app, "DHCP 起始 IP 不能大于结束 IP"); return; }
    const lease = std.fmt.parseInt(u32, lease_s, 10) catch { setModalError(app, "DHCP 租期应为 600-604800 秒"); return; };
    if (lease < 600 or lease > 604800) { setModalError(app, "DHCP 租期应为 600-604800 秒"); return; }
    if (dns.len > 0 and !validDnsList(dns)) { setModalError(app, "VM DNS 需为逗号/空格分隔的 IPv4"); return; }
    var nat_en: u8 = 1;
    var uplink: []const u8 = "auto";
    if (nat_field.len == 0 or std.ascii.eqlIgnoreCase(nat_field, "auto")) {
        nat_en = 1; uplink = "auto";
    } else if (std.ascii.eqlIgnoreCase(nat_field, "none") or std.ascii.eqlIgnoreCase(nat_field, "off") or std.mem.eql(u8, nat_field, "0")) {
        nat_en = 0; uplink = "";
    } else if (validIfaceName(nat_field)) {
        nat_en = 1; uplink = nat_field;
    } else {
        setModalError(app, "NAT 出口应为 auto、none 或网卡名");
        return;
    }
    backupConfigFile(app, "/mnt/appdata/config/bridge.conf");
    var buf: [1024]u8 = undefined;
    const cs = std.fmt.bufPrint(&buf,
        "name={s}\naddr={s}\npool_start={s}\npool_end={s}\nlease={d}\ndns={s}\nnat={d}\nuplink={s}\n",
        .{ bridge, addr, pstart, pend, lease, dns, nat_en, uplink }) catch { setModalError(app, "配置过长"); return; };
    if (!writePathFile(app, "/mnt/appdata/config/bridge.conf", cs)) { setModalError(app, "写入 bridge.conf 失败"); return; }
    const bz = app.arena.dupeSentinel(u8, bridge, 0) catch { setModalError(app, "内存不足"); return; };
    if (c.zvmm_bridge_ensure(bz.ptr) != 0) {
        setNetErrorFromLog(app, "应用虚拟网络失败", "/run/zvmm-bridge-last.log");
        return;
    }
    if (!configApplyNetwork(app, bridge, mode)) { setModalError(app, "写入 QEMU 网络配置失败"); return; }
    vmmSend(app, "reload\n");
    refreshNetwork(app);
    app.modal_error_len = 0;
    setStatus(app, "虚拟网络配置已应用（网桥/DHCP/NAT/VMM reload）");
    logEvent(app, 3, "虚拟网络已应用 {s}", .{bridge});
    app.need_redraw = true;
}

fn wifiScan(app: *App) void {
    if (app.modal_field_count < 1) return;
    const iface = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    if (!validIfaceName(iface)) { setModalError(app, "无线接口无效"); return; }
    const ifz = app.arena.dupeSentinel(u8, iface, 0) catch return;
    const rc = c.zvmm_wifi_scan(ifz.ptr, @ptrCast(&app.net_tab_buf), app.net_tab_buf.len);
    app.net_tab_len = std.mem.indexOfScalar(u8, app.net_tab_buf[0..], 0) orelse app.net_tab_buf.len;
    if (rc < 0) {
        setModalError(app, if (app.net_tab_len > 0) app.net_tab_buf[0..@min(150, app.net_tab_len)] else "Wi-Fi 扫描失败");
    } else {
        app.modal_error_len = 0;
        setStatus(app, "Wi-Fi 扫描完成");
    }
    refreshNetwork(app);
    app.need_redraw = true;
}

fn wifiConnect(app: *App) void {
    if (app.modal_field_count < 3) return;
    const iface = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    const ssid = std.mem.trim(u8, fieldSlice(&app.modal_fields[1]), " \t");
    const pass = std.mem.trim(u8, fieldSlice(&app.modal_fields[2]), " \t");
    if (!validIfaceName(iface)) { setModalError(app, "无线接口无效"); return; }
    if (ssid.len == 0 or ssid.len > 32) { setModalError(app, "SSID 长度应为 1-32 字节"); return; }
    if (pass.len > 0 and (pass.len < 8 or pass.len > 63)) { setModalError(app, "WPA 密码长度应为 8-63 或留空（开放网络）"); return; }
    const ifz = app.arena.dupeSentinel(u8, iface, 0) catch return;
    const sz = app.arena.dupeSentinel(u8, ssid, 0) catch return;
    const pz = app.arena.dupeSentinel(u8, pass, 0) catch return;
    const rc = c.zvmm_wifi_connect(ifz.ptr, sz.ptr, pz.ptr);
    if (rc != 0) {
        setNetErrorFromLog(app, if (rc == -3) "密码长度无效" else "Wi-Fi 连接失败", "/run/zvmm-wifi-last.log");
        // keep log visible in tab buffer
        if (readFileArena(app, "/run/zvmm-wifi-last.log")) |txt| {
            const n = @min(app.net_tab_buf.len, txt.len);
            @memcpy(app.net_tab_buf[0..n], txt[0..n]);
            app.net_tab_len = n;
        }
        refreshNetwork(app);
        app.need_redraw = true;
        return;
    }
    const n = c.zvmm_wifi_status(ifz.ptr, @ptrCast(&app.net_tab_buf), app.net_tab_buf.len);
    app.net_tab_len = if (n > 0) @min(@as(usize, @intCast(n)), app.net_tab_buf.len) else 0;
    app.modal_error_len = 0;
    setStatus(app, "Wi-Fi 已连接并获取 DHCP");
    logEvent(app, 3, "Wi-Fi 已连接 {s}", .{ssid});
    refreshNetwork(app);
    app.need_redraw = true;
}

fn wifiDisconnect(app: *App) void {
    if (app.modal_field_count < 1) return;
    const iface = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    if (!validIfaceName(iface)) { setModalError(app, "无线接口无效"); return; }
    const ifz = app.arena.dupeSentinel(u8, iface, 0) catch return;
    _ = c.zvmm_wifi_disconnect(ifz.ptr);
    app.modal_error_len = 0;
    setStatus(app, "已断开 Wi-Fi");
    refreshNetwork(app);
    app.need_redraw = true;
}

fn runNetworkDiag(app: *App) void {
    const cmd =
        "echo '=== 默认路由 ==='; /bin/busybox ip route 2>&1; " ++
        "echo '=== DNS ==='; /bin/busybox cat /etc/resolv.conf 2>&1; " ++
        "GW=$(/bin/busybox ip route 2>/dev/null | /bin/busybox awk '$1==\"default\"{for(i=1;i<=NF;i++) if($i==\"via\" && $(i+1)!=\"\"){print $(i+1); exit}}'); " ++
        "echo \"=== 网关连通性 (${GW:-无}) ===\"; if [ -n \"$GW\" ]; then /bin/busybox ping -c 2 -W 1 \"$GW\" 2>&1; else echo '无默认网关'; fi; " ++
        "echo '=== 外网连通性 (223.5.5.5) ==='; /bin/busybox ping -c 2 -W 1 223.5.5.5 2>&1; " ++
        "echo '=== DNS 解析 (baidu.com) ==='; /bin/busybox nslookup baidu.com 223.5.5.5 2>&1 | /bin/busybox head -6; " ++
        "echo '=== 接口统计 ==='; for n in eth0 wlan0 wlan1 br0; do d=/sys/class/net/$n; [ -d \"$d\" ] || continue; echo \"$n rx=$(/bin/busybox cat $d/statistics/rx_bytes)B tx=$(/bin/busybox cat $d/statistics/tx_bytes)B err=$(/bin/busybox cat $d/statistics/rx_errors)/$(/bin/busybox cat $d/statistics/tx_errors)\"; done; " ++
        "echo '=== 监听端口 ==='; /bin/busybox netstat -tuln 2>/dev/null | /bin/busybox head -20";
    const cz = app.arena.dupeSentinel(u8, cmd, 0) catch return;
    const rc = c.zvmm_shell_exec(cz.ptr, @ptrCast(&app.net_tab_buf), app.net_tab_buf.len, 8000);
    app.net_tab_len = std.mem.indexOfScalar(u8, app.net_tab_buf[0..], 0) orelse app.net_tab_buf.len;
    refreshNetwork(app);
    app.modal_error_len = 0;
    setStatus(app, if (rc == 0) "网络诊断完成" else "网络诊断完成（部分项失败）");
    app.need_redraw = true;
}

fn networkButtonLabel(app: *const App, idx: usize) []const u8 {
    return switch (app.net_tab) {
        0 => switch (idx) { 0 => "刷新", 1 => "应用主机", 2 => "恢复备份", else => "关闭" },
        1 => switch (idx) { 0 => "刷新", 1 => "应用虚拟网络", 2 => "重载VMM", else => "关闭" },
        2 => switch (idx) { 0 => "扫描", 1 => "连接", 2 => "断开", else => "关闭" },
        else => switch (idx) { 0 => "运行诊断", 1 => "刷新", 2 => "清空", else => "关闭" },
    };
}

fn networkPrimaryButton(app: *const App) usize {
    return switch (app.net_tab) {
        0, 1, 2 => 1,
        else => 0,
    };
}

fn networkButtonClick(app: *App, bi: usize) void {
    if (bi == 3) { closeModal(app); return; }
    switch (app.net_tab) {
        0 => {
            if (bi == 0) {
                refreshNetwork(app);
                app.modal_error_len = 0;
                setStatus(app, "网络状态已刷新");
                app.need_redraw = true;
            } else if (bi == 1) applyHostNetwork(app) else if (bi == 2) restoreHostBackup(app);
        },
        1 => {
            if (bi == 0) {
                refreshNetwork(app);
                app.modal_error_len = 0;
                setStatus(app, "网络状态已刷新");
                app.need_redraw = true;
            } else if (bi == 1) applyVirtualNetwork(app) else if (bi == 2) {
                vmmSend(app, "reload\n");
                setStatus(app, "已发送 VMM reload");
                app.need_redraw = true;
            }
        },
        2 => {
            if (bi == 0) wifiScan(app) else if (bi == 1) wifiConnect(app) else if (bi == 2) wifiDisconnect(app);
        },
        else => {
            if (bi == 0) runNetworkDiag(app) else if (bi == 1) {
                refreshNetwork(app);
                setStatus(app, "网络状态已刷新");
                app.need_redraw = true;
            } else if (bi == 2) {
                app.net_tab_len = 0;
                app.net_tab_buf[0] = 0;
                app.need_redraw = true;
            }
        },
    }
}

fn configApplyNetwork(app: *App, bridge: []const u8, mode: []const u8) bool {
    const text = configReadText(app) orelse return false;
    var out: std.ArrayList(u8) = .empty;
    const ally = app.arena;
    var in_sys = false;
    var in_vm = false;
    var sys_bridge_done = false;
    var vm_net_done = false;
    var pos: usize = 0;
    while (pos <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const raw = text[pos..end];
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len > 0 and t[0] == '[') {
            if (in_sys and !sys_bridge_done and bridge.len > 0) {
                out.appendSlice(ally, "bridge = \"") catch return false;
                out.appendSlice(ally, bridge) catch return false;
                out.appendSlice(ally, "\"\n") catch return false;
            }
            if (in_vm and !vm_net_done) {
                out.appendSlice(ally, "network = \"") catch return false;
                out.appendSlice(ally, mode) catch return false;
                out.appendSlice(ally, "\"\n") catch return false;
            }
            in_sys = std.mem.eql(u8, t, "[system]");
            in_vm = std.mem.eql(u8, t, "[[vm]]");
            sys_bridge_done = false;
            vm_net_done = false;
            out.appendSlice(ally, raw) catch return false;
            if (end < text.len) out.append(ally, '\n') catch return false;
            if (in_sys and bridge.len > 0) {
                // insert bridge right after [system] header (before its keys)
            }
            pos = if (end < text.len) end + 1 else text.len + 1;
            if (end == text.len) break;
            continue;
        }
        if (in_sys) {
            var is_bridge = false;
            if (std.mem.startsWith(u8, t, "bridge")) {
                const rest = std.mem.trimStart(u8, t[6..], " \t");
                if (rest.len > 0 and rest[0] == '=') is_bridge = true;
                if (t.len == 6) is_bridge = true;
            }
            if (is_bridge) {
                if (bridge.len > 0) {
                    out.appendSlice(ally, "bridge = \"") catch return false;
                    out.appendSlice(ally, bridge) catch return false;
                    out.appendSlice(ally, "\"\n") catch return false;
                }
                sys_bridge_done = true;
                pos = if (end < text.len) end + 1 else text.len + 1;
                if (end == text.len) break;
                continue;
            }
        }
        if (in_vm) {
            var is_net = false;
            if (std.mem.startsWith(u8, t, "network")) {
                const rest = std.mem.trimStart(u8, t[7..], " \t");
                if (rest.len > 0 and rest[0] == '=') is_net = true;
            }
            if (is_net) {
                out.appendSlice(ally, "network = \"") catch return false;
                out.appendSlice(ally, mode) catch return false;
                out.appendSlice(ally, "\"\n") catch return false;
                vm_net_done = true;
                pos = if (end < text.len) end + 1 else text.len + 1;
                if (end == text.len) break;
                continue;
            }
        }
        out.appendSlice(ally, raw) catch return false;
        if (end < text.len) out.append(ally, '\n') catch return false;
        if (end == text.len) break;
        pos = end + 1;
    }
    if (in_sys and !sys_bridge_done and bridge.len > 0) {
        out.appendSlice(ally, "bridge = \"") catch return false;
        out.appendSlice(ally, bridge) catch return false;
        out.appendSlice(ally, "\"\n") catch return false;
    }
    if (in_vm and !vm_net_done) {
        out.appendSlice(ally, "network = \"") catch return false;
        out.appendSlice(ally, mode) catch return false;
        out.appendSlice(ally, "\"\n") catch return false;
    }
    const result = out.toOwnedSlice(ally) catch return false;
    return configWriteText(app, result);
}

fn applyQemuNetwork(app: *App) void {
    const bridge_in = std.mem.trim(u8, fieldSlice(&app.modal_fields[3]), " \t");
    const mode = networkField(fieldSlice(&app.modal_fields[4])) orelse { setModalError(app, "默认 VM 网络只能是 user、none 或 tap"); return; };
    var bridge = bridge_in;
    if (bridge.len == 0 and std.mem.eql(u8, mode, "tap")) bridge = "br0";
    if (bridge.len > 0 and !validIfaceName(bridge)) { setModalError(app, "网桥名仅允许字母/数字/._-，长度<=15"); return; }
    if (bridge.len > 0) {
        const bz = app.arena.dupeSentinel(u8, bridge, 0) catch { setModalError(app, "内存不足"); return; };
        if (c.zvmm_bridge_ensure(bz.ptr) != 0) {
            var eb: [160]u8 = undefined;
            const es = std.fmt.bufPrint(&eb, "无法创建/启用网桥 {s}（请检查 bridge 模块与权限）", .{bridge}) catch "无法创建网桥";
            setModalError(app, es);
            return;
        }
    }
    if (!configApplyNetwork(app, bridge, mode)) { setModalError(app, "写入 QEMU 网络配置失败"); return; }
    vmmSend(app, "reload\n");
    app.modal_error_len = 0;
    if (bridge.len > 0) {
        var sbuf: [128]u8 = undefined;
        const st = std.fmt.bufPrint(&sbuf, "QEMU 网络已保存并重载（网桥 {s} 就绪）", .{bridge}) catch "QEMU 网络配置已保存并重载";
        setStatus(app, st);
    } else {
        setStatus(app, "QEMU 网络配置已保存并重载（VM 重启后生效）");
    }
    openNetworkModal(app);
}

fn openTerminalModal(app: *App) void {
    app.modal = .terminal;
    app.modal_field_count = 0;
    app.modal_error_len = 0;
    if (app.term_fd < 0) startTerminal(app);
}

// ===================== PTY xterm terminal =====================

fn termColorFg(idx: u32, bright: bool) u32 {
    const base = [8]u32{ 0xFF3B4252, 0xFFEF4444, 0xFF22C55E, 0xFFEAB308, 0xFF60A5FA, 0xFFC084FC, 0xFF22D3EE, 0xFFE5E7EB };
    const hi = [8]u32{ 0xFF64748B, 0xFFF87171, 0xFF4ADE80, 0xFFFDE047, 0xFF93C5FD, 0xFFD8B4FE, 0xFF67E8F9, 0xFFFFFFFF };
    if (idx >= 8) return 0xFFE5E7EB;
    return if (bright) hi[idx] else base[idx];
}

fn termColorBg(idx: u32, bright: bool) u32 {
    const base = [8]u32{ 0xFF111827, 0xFF7F1D1D, 0xFF14532D, 0xFF713F12, 0xFF1E3A8A, 0xFF581C87, 0xFF164E63, 0xFF334155 };
    const hi = [8]u32{ 0xFF374151, 0xFF991B1B, 0xFF166534, 0xFF854D0E, 0xFF1D4ED8, 0xFF7E22CE, 0xFF0E7490, 0xFF475569 };
    if (idx >= 8) return 0xFF0B1020;
    return if (bright) hi[idx] else base[idx];
}

fn termClearCell(cell: *TermCell, bg: u32) void {
    cell.ch = ' ';
    cell.cont = false;
    cell.fg = 0xFFE5E7EB;
    cell.bg = bg;
}

fn termCharWidth(cp: u32) usize {
    if (cp >= 0x1100 and (cp <= 0x115F or cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0xA4CF and cp != 0x303F) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFD))) return 2;
    return 1;
}

fn termReset(app: *App) void {
    for (&app.term_grid) |*cell| cell.* = .{};
    app.term_cx = 0;
    app.term_cy = 0;
    app.term_fg = 0xFFE5E7EB;
    app.term_bg = 0xFF0B1020;
    app.term_state = 0;
    app.term_utf8_need = 0;
    app.term_utf8_cp = 0;
    app.term_nparams = 0;
    app.term_param_cur = 0;
    app.term_param_has = false;
    app.term_osc_esc = false;
    app.term_dirty = true;
}

fn termScroll(app: *App) void {
    const n = (TERM_ROWS - 1) * TERM_COLS;
    std.mem.copyForwards(TermCell, app.term_grid[0..n], app.term_grid[TERM_COLS .. TERM_COLS + n]);
    for (app.term_grid[n .. n + TERM_COLS]) |*cell| cell.* = .{};
    app.term_cy = TERM_ROWS - 1;
}

fn termPutChar(app: *App, ch: u32) void {
    const w = termCharWidth(ch);
    if (app.term_cx + w > TERM_COLS) {
        app.term_cx = 0;
        app.term_cy += 1;
        if (app.term_cy >= TERM_ROWS) termScroll(app);
    }
    const idx = app.term_cy * TERM_COLS + app.term_cx;
    app.term_grid[idx].ch = ch;
    app.term_grid[idx].cont = false;
    app.term_grid[idx].fg = app.term_fg;
    app.term_grid[idx].bg = app.term_bg;
    if (w == 2 and app.term_cx + 1 < TERM_COLS) {
        app.term_grid[idx + 1].ch = 0;
        app.term_grid[idx + 1].cont = true;
        app.term_grid[idx + 1].fg = app.term_fg;
        app.term_grid[idx + 1].bg = app.term_bg;
    }
    app.term_cx += w;
    app.term_dirty = true;
}

fn termCsiFinal(app: *App, final: u8) void {
    var n = app.term_nparams;
    if (app.term_param_has or n == 0) {
        if (n < app.term_params.len) {
            app.term_params[n] = app.term_param_cur;
            n += 1;
        }
    }
    const p0: i32 = if (n > 0) app.term_params[0] else 0;
    const p1: i32 = if (n > 1) app.term_params[1] else 0;
    switch (final) {
        'm' => {
            if (n == 0) {
                app.term_fg = 0xFFE5E7EB;
                app.term_bg = 0xFF0B1020;
            }
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const p = app.term_params[i];
                if (p == 0) { app.term_fg = 0xFFE5E7EB; app.term_bg = 0xFF0B1020; }
                else if (p >= 30 and p <= 37) app.term_fg = termColorFg(@intCast(p - 30), false)
                else if (p >= 90 and p <= 97) app.term_fg = termColorFg(@intCast(p - 90), true)
                else if (p == 39) app.term_fg = 0xFFE5E7EB
                else if (p >= 40 and p <= 47) app.term_bg = termColorBg(@intCast(p - 40), false)
                else if (p >= 100 and p <= 107) app.term_bg = termColorBg(@intCast(p - 100), true)
                else if (p == 49) app.term_bg = 0xFF0B1020;
            }
        },
        'J' => {
            if (p0 == 2 or p0 == 3) {
                for (&app.term_grid) |*cell| cell.* = .{ .bg = app.term_bg };
                app.term_cx = 0;
                app.term_cy = 0;
            } else if (p0 == 0) {
                var x = app.term_cx;
                while (x < TERM_COLS) : (x += 1) {
                    app.term_grid[app.term_cy * TERM_COLS + x] = .{ .bg = app.term_bg };
                }
                var y = app.term_cy + 1;
                while (y < TERM_ROWS) : (y += 1) {
                    for (0..TERM_COLS) |xx| app.term_grid[y * TERM_COLS + xx] = .{ .bg = app.term_bg };
                }
            }
        },
        'K' => {
            if (p0 == 2) {
                for (0..TERM_COLS) |x| app.term_grid[app.term_cy * TERM_COLS + x] = .{ .bg = app.term_bg };
            } else if (p0 == 0) {
                var x = app.term_cx;
                while (x < TERM_COLS) : (x += 1) app.term_grid[app.term_cy * TERM_COLS + x] = .{ .bg = app.term_bg };
            } else if (p0 == 1) {
                const endx = @min(TERM_COLS, app.term_cx + 1);
                for (0..endx) |x| app.term_grid[app.term_cy * TERM_COLS + x] = .{ .bg = app.term_bg };
            }
        },
        'H', 'f' => {
            const r: usize = @intCast(@max(1, p0));
            const col: usize = @intCast(@max(1, p1));
            app.term_cy = @min(TERM_ROWS - 1, r - 1);
            app.term_cx = @min(TERM_COLS - 1, col - 1);
        },
        'A' => app.term_cy -|= @intCast(@max(1, p0)),
        'B' => app.term_cy = @min(TERM_ROWS - 1, app.term_cy + @as(usize, @intCast(@max(1, p0)))),
        'C' => app.term_cx = @min(TERM_COLS - 1, app.term_cx + @as(usize, @intCast(@max(1, p0)))),
        'D' => app.term_cx -|= @intCast(@max(1, p0)),
        'G' => app.term_cx = @min(TERM_COLS - 1, @as(usize, @intCast(@max(1, p0) - 1))),
        'd' => app.term_cy = @min(TERM_ROWS - 1, @as(usize, @intCast(@max(1, p0) - 1))),
        'X' => {
            const cnt: usize = @intCast(@max(1, p0));
            var x = app.term_cx;
            while (x < TERM_COLS and x < app.term_cx + cnt) : (x += 1) app.term_grid[app.term_cy * TERM_COLS + x] = .{ .bg = app.term_bg };
        },
        'S' => {
            const cnt: usize = @intCast(@max(1, p0));
            var k: usize = 0;
            while (k < cnt) : (k += 1) termScroll(app);
        },
        else => {},
    }
    app.term_nparams = 0;
    app.term_param_cur = 0;
    app.term_param_has = false;
    app.term_dirty = true;
}

fn termFeed(app: *App, data: []const u8) void {
    for (data) |b| {
        if (app.term_state == 3) {
            if (app.term_osc_esc and b == '\\') {
                app.term_state = 0;
                app.term_osc_esc = false;
            } else {
                app.term_osc_esc = b == 0x1b;
                if (b == 0x07) app.term_state = 0;
            }
            continue;
        }
        if (app.term_state == 1) {
            if (b == '[') {
                app.term_state = 2;
                app.term_nparams = 0;
                app.term_param_cur = 0;
                app.term_param_has = false;
            } else if (b == ']') {
                app.term_state = 3;
                app.term_osc_esc = false;
            } else {
                app.term_state = 0;
            }
            continue;
        }
        if (app.term_state == 2) {
            if (b >= '0' and b <= '9') {
                app.term_param_cur = app.term_param_cur * 10 + @as(i32, b - '0');
                app.term_param_has = true;
            } else if (b == ';') {
                if (app.term_nparams < app.term_params.len) {
                    app.term_params[app.term_nparams] = app.term_param_cur;
                    app.term_nparams += 1;
                }
                app.term_param_cur = 0;
                app.term_param_has = false;
            } else if (b >= 0x40 and b <= 0x7e) {
                termCsiFinal(app, b);
                app.term_state = 0;
            }
            continue;
        }
        if (app.term_utf8_need > 0) {
            if ((b & 0xC0) == 0x80) {
                app.term_utf8_cp = (app.term_utf8_cp << 6) | @as(u32, b & 0x3F);
                app.term_utf8_need -= 1;
                if (app.term_utf8_need == 0) {
                    const cp = app.term_utf8_cp;
                    if (cp >= 32 and cp != 0x7f) termPutChar(app, cp);
                }
            } else {
                app.term_utf8_need = 0;
                app.term_utf8_cp = 0;
            }
            continue;
        }
        if (b == 0x1b) {
            app.term_state = 1;
        } else if (b == '\r') {
            app.term_cx = 0;
        } else if (b == '\n') {
            app.term_cy += 1;
            if (app.term_cy >= TERM_ROWS) termScroll(app);
            app.term_dirty = true;
        } else if (b == 0x08) {
            app.term_cx -|= 1;
        } else if (b == '\t') {
            const nx = (app.term_cx / 8 + 1) * 8;
            app.term_cx = @min(TERM_COLS - 1, nx);
        } else if (b == 0x07) {
            // bell ignored
        } else if (b >= 32 and b < 127) {
            termPutChar(app, @as(u32, b));
        } else if (b >= 0xC2 and b < 0xE0) {
            app.term_utf8_cp = @as(u32, b & 0x1F);
            app.term_utf8_need = 1;
        } else if (b >= 0xE0 and b < 0xF0) {
            app.term_utf8_cp = @as(u32, b & 0x0F);
            app.term_utf8_need = 2;
        } else if (b >= 0xF0 and b < 0xF5) {
            app.term_utf8_cp = @as(u32, b & 0x07);
            app.term_utf8_need = 3;
        } else if (b >= 0x80 and b < 0xC2) {
            // stray continuation byte: ignore
        }
    }
}

fn startTerminal(app: *App) void {
    closeTerminal(app);
    termReset(app);
    var pid: c_int = 0;
    const fd = c.zvmm_pty_open(@intCast(TERM_ROWS), @intCast(TERM_COLS), &pid);
    if (fd < 0) {
        app.term_fd = -1;
        setStatus(app, "无法启动终端 PTY");
        return;
    }
    app.term_fd = fd;
    app.term_pid = pid;
    app.term_dirty = true;
}

fn closeTerminal(app: *App) void {
    if (app.term_fd >= 0) {
        _ = c.zvmm_pty_close(app.term_fd);
        app.term_fd = -1;
    }
    if (app.term_pid > 0) {
        _ = c.zvmm_kill(app.term_pid, c.SIGTERM);
        app.term_pid = 0;
    }
}

fn terminalSend(app: *App, data: []const u8) void {
    if (app.term_fd < 0) return;
    _ = c.zvmm_pty_write(app.term_fd, data.ptr, @intCast(data.len));
}

fn terminalTick(app: *App) void {
    if (app.term_fd < 0) return;
    var buf: [4096]u8 = undefined;
    var loops: usize = 0;
    while (loops < 16) : (loops += 1) {
        const n = c.zvmm_pty_read(app.term_fd, @ptrCast(&buf), @intCast(buf.len));
        if (n > 0) {
            termFeed(app, buf[0..@intCast(n)]);
            app.term_dirty = true;
            app.need_redraw = true;
        } else {
            if (n < 0) {
                _ = c.zvmm_pty_close(app.term_fd);
                app.term_fd = -1;
                app.term_dirty = true;
            }
            break;
        }
    }
}

fn termPutPixel(buf: []u32, w: u32, x: u32, y: u32, color: u32) void {
    if (x >= w) return;
    buf[y * w + x] = color;
}

fn termEncodeUtf8(cp: u32, out: *[4]u8) usize {
    if (cp < 0x80) { out[0] = @intCast(cp); return 1; }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

fn termRender(app: *App) void {
    if (app.term_canvas.len == 0) {
        const w: u32 = TERM_COLS * TERM_CELL_W;
        const h: u32 = TERM_ROWS * TERM_CELL_H;
        app.term_canvas = app.arena.alloc(u32, w * h) catch return;
        app.term_canvas_w = w;
        app.term_canvas_h = h;
    }
    const w = app.term_canvas_w;
    const h = app.term_canvas_h;
    const cbytes: []u8 = @as([*]u8, @ptrCast(app.term_canvas.ptr))[0 .. app.term_canvas.len * 4];
    fillRect(cbytes, w, 0, 0, w, h, 0xFF0B1020);
    const cell_bg_default: u32 = 0xFF0B1020;
    for (0..TERM_ROWS) |row| {
        for (0..TERM_COLS) |col| {
            const cell = app.term_grid[row * TERM_COLS + col];
            const cx = @as(u32, @intCast(col)) * TERM_CELL_W;
            const cy = @as(u32, @intCast(row)) * TERM_CELL_H;
            if (cell.bg != cell_bg_default) {
                fillRect(cbytes, w, cx, cy, TERM_CELL_W, TERM_CELL_H, cell.bg);
            }
            if (cell.ch < 32 or cell.cont) continue;
            const wide = termCharWidth(cell.ch) == 2;
            const span_w: u32 = if (wide) TERM_CELL_W * 2 else TERM_CELL_W;
            if (g_text_font) {
                var ub: [4]u8 = undefined;
                const n = termEncodeUtf8(cell.ch, &ub);
                const px: c_int = 16;
                const gw = c.ztext_measure(@ptrCast(&ub), @intCast(n), px);
                const gx: i32 = @as(i32, @intCast(cx)) + @divTrunc(@as(i32, @intCast(span_w)) - gw, 2);
                const gy: u32 = cy + 1;
                c.ztext_draw_cpu(@ptrCast(cbytes.ptr), @intCast(w), @intCast(h), if (gx < 0) 0 else gx, @intCast(gy), @ptrCast(&ub), @intCast(n), cell.fg, px);
            } else if (cell.ch < 127) {
                const g = font.glyphs[@intCast(cell.ch - 32)];
                var gy: u32 = 0;
                while (gy < 8) : (gy += 1) {
                    var gx: u32 = 0;
                    while (gx < 6) : (gx += 1) {
                        if ((g[gy] & (@as(u8, 1) << @intCast(gx))) == 0) continue;
                        const px = cx + gx * 2;
                        const py = cy + 1 + gy * 2;
                        termPutPixel(app.term_canvas, w, px, py, cell.fg);
                        termPutPixel(app.term_canvas, w, px + 1, py, cell.fg);
                        termPutPixel(app.term_canvas, w, px, py + 1, cell.fg);
                        termPutPixel(app.term_canvas, w, px + 1, py + 1, cell.fg);
                    }
                }
            }
        }
    }
    if (app.term_fd >= 0) {
        const col = @min(app.term_cx, TERM_COLS - 1);
        const ccx = @as(u32, @intCast(col)) * TERM_CELL_W;
        const ccy = @as(u32, @intCast(@min(app.term_cy, TERM_ROWS - 1))) * TERM_CELL_H;
        var cw: u32 = TERM_CELL_W;
        if (col + 1 < TERM_COLS and app.term_grid[@min(app.term_cy, TERM_ROWS - 1) * TERM_COLS + col + 1].cont) cw = TERM_CELL_W * 2;
        fillRect(cbytes, w, ccx, ccy, cw, 2, 0xFF93C5FD);
        fillRect(cbytes, w, ccx, ccy + TERM_CELL_H - 2, cw, 2, 0xFF93C5FD);
        fillRect(cbytes, w, ccx, ccy, 2, TERM_CELL_H, 0xFF93C5FD);
        fillRect(cbytes, w, ccx + cw - 2, ccy, 2, TERM_CELL_H, 0xFF93C5FD);
    }
    app.term_dirty = false;
}

// ===================== File manager / editor =====================

fn strlenC(buf: []const u8) usize {
    for (buf, 0..) |ch, i| {
        if (ch == 0) return i;
    }
    return buf.len;
}

fn reloadFileDir(app: *App) void {
    var list_buf: [20000]u8 = undefined;
    const pz = app.arena.dupeSentinel(u8, app.file_cwd[0..app.file_cwd_len], 0) catch return;
    _ = c.zvmm_list_dir(pz.ptr, @ptrCast(&list_buf), list_buf.len);
    const len = strlenC(&list_buf);
    app.file_count = 0;
    var lines = std.mem.splitScalar(u8, list_buf[0..len], '\n');
    while (lines.next()) |line| {
        if (line.len < 3) continue;
        const is_dir = line[0] == 'D';
        var it = std.mem.splitScalar(u8, line, '\t');
        _ = it.next();
        const name = it.next() orelse continue;
        const size_s = it.next() orelse "0";
        if (app.modal == .filepick and !is_dir) {
            const lower_iso = name.len >= 4 and std.ascii.eqlIgnoreCase(name[name.len - 4 ..], ".iso");
            if (!lower_iso) continue;
        }
        if (app.file_count >= app.file_entries.len) break;
        var e = &app.file_entries[app.file_count];
        e.* = .{};
        const n = @min(e.name.len, name.len);
        @memcpy(e.name[0..n], name[0..n]);
        e.name_len = n;
        e.is_dir = is_dir;
        e.size = std.fmt.parseInt(u64, size_s, 10) catch 0;
        app.file_count += 1;
    }
    if (app.file_sel >= app.file_count) app.file_sel = if (app.file_count > 0) app.file_count - 1 else 0;
    app.file_scroll = 0;
}

fn openFileModal(app: *App, start_path: []const u8, kind: ModalKind, ret_kind: ModalKind, ret_field: usize) void {
    if (kind == .filepick) {
        app.file_return_count = app.modal_field_count;
        app.file_return_focus = app.modal_focus;
    }
    app.modal = kind;
    app.modal_field_count = 0;
    app.modal_error_len = 0;
    app.file_return = ret_kind;
    app.file_field = ret_field;
    copyFixed(&app.file_cwd, &app.file_cwd_len, start_path);
    app.file_sel = 0;
    app.file_scroll = 0;
    reloadFileDir(app);
}

fn fileParent(app: *App) void {
    var p = app.file_cwd[0..app.file_cwd_len];
    if (p.len <= 1) return;
    if (app.modal == .filepick and std.mem.eql(u8, p, "/mnt/appdata")) return;
    while (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |idx| {
        if (idx == 0) copyFixed(&app.file_cwd, &app.file_cwd_len, "/") else copyFixed(&app.file_cwd, &app.file_cwd_len, p[0..idx]);
    }
    app.file_sel = 0;
    app.file_scroll = 0;
    reloadFileDir(app);
}

fn fileEntryFullPath(app: *App, idx: usize, out: []u8) []const u8 {
    if (idx >= app.file_count) return "";
    const e = &app.file_entries[idx];
    const cwd = app.file_cwd[0..app.file_cwd_len];
    if (std.mem.eql(u8, cwd, "/")) {
        return std.fmt.bufPrint(out, "/{s}", .{e.name[0..e.name_len]}) catch "";
    }
    return std.fmt.bufPrint(out, "{s}/{s}", .{ cwd, e.name[0..e.name_len] }) catch "";
}

fn joinCwdName(app: *const App, name: []const u8, out: []u8) []const u8 {
    const cwd = app.file_cwd[0..app.file_cwd_len];
    if (std.mem.eql(u8, cwd, "/")) return std.fmt.bufPrint(out, "/{s}", .{name}) catch "";
    return std.fmt.bufPrint(out, "{s}/{s}", .{ cwd, name }) catch "";
}

fn fileActivate(app: *App) void {
    if (app.file_count == 0 or app.file_sel >= app.file_count) return;
    const e = &app.file_entries[app.file_sel];
    if (e.is_dir) {
        var buf: [256]u8 = undefined;
        const full = fileEntryFullPath(app, app.file_sel, &buf);
        if (full.len > 0) {
            copyFixed(&app.file_cwd, &app.file_cwd_len, full);
            app.file_sel = 0;
            app.file_scroll = 0;
            reloadFileDir(app);
        }
        return;
    }
    if (app.modal == .filepick) {
        var buf: [256]u8 = undefined;
        const full = fileEntryFullPath(app, app.file_sel, &buf);
        if (full.len > 0 and app.file_field < MAX_MODAL_FIELDS) {
            const ret = app.file_return;
            app.modal = ret;
            app.file_return = .none;
            const rcnt: usize = if (app.file_return_count > 0 and app.file_return_count <= MAX_MODAL_FIELDS) app.file_return_count else if (ret == .create) @as(usize, 11) else if (ret == .config) @as(usize, 10) else 0;
            app.modal_field_count = rcnt;
            app.modal_focus = if (app.file_return_focus < app.modal_field_count) app.file_return_focus else 0;
            if (full.len < app.modal_fields[app.file_field].value.len) {
                setModalField(app, app.file_field, app.modal_fields[app.file_field].label, full);
                app.modal_error_len = 0;
                setStatus(app, "已选择镜像文件");
            } else {
                setModalError(app, "ISO 路径过长，无法写入字段");
            }
        }
        return;
    }
    if (app.modal == .files) fileStartEdit(app);
}

fn openIsoPicker(app: *App) void {
    const field_idx: usize = if (app.modal == .create) 4 else 3;
    var start: []const u8 = "/mnt/appdata";
    const cur = std.mem.trim(u8, app.modal_fields[field_idx].value[0..app.modal_fields[field_idx].len], " \t");
    if (cur.len > 0) {
        if (std.mem.lastIndexOfScalar(u8, cur, '/')) |idx| {
            if (idx > 0 and idx < cur.len and std.mem.startsWith(u8, cur[0..idx], "/mnt/appdata")) start = cur[0..idx];
        }
    }
    var startbuf: [256]u8 = undefined;
    const n = @min(startbuf.len, start.len);
    @memcpy(startbuf[0..n], start[0..n]);
    std.debug.print("ui: open ISO picker from={s}\n", .{startbuf[0..n]});
    openFileModal(app, startbuf[0..n], .filepick, app.modal, field_idx);
}

fn cancelFilePicker(app: *App) void {
    if (app.modal == .filepick and app.file_return != .none) {
        const ret = app.file_return;
        app.modal = ret;
        app.file_return = .none;
        const rcnt: usize = if (app.file_return_count > 0 and app.file_return_count <= MAX_MODAL_FIELDS) app.file_return_count else if (ret == .create) @as(usize, 11) else if (ret == .config) @as(usize, 10) else 0;
        app.modal_field_count = rcnt;
        app.modal_focus = if (app.file_return_focus < app.modal_field_count) app.file_return_focus else 0;
        app.modal_error_len = 0;
    } else {
        closeModal(app);
    }
}

fn fileSelectedPath(app: *App, buf: *[256]u8) []const u8 {
    if (app.file_count == 0 or app.file_sel >= app.file_count) return "";
    return fileEntryFullPath(app, app.file_sel, buf);
}

fn openPrompt(app: *App, action: PromptAction, title: []const u8, prefill: []const u8, target: []const u8) void {
    app.prompt_action = action;
    const tn = @min(app.prompt_title.len, title.len);
    @memcpy(app.prompt_title[0..tn], title[0..tn]);
    app.prompt_title_len = tn;
    const tgn = @min(app.prompt_target.len, target.len);
    @memcpy(app.prompt_target[0..tgn], target[0..tgn]);
    app.prompt_target_len = tgn;
    app.modal = .prompt;
    app.modal_field_count = 1;
    app.modal_focus = 0;
    app.modal_error_len = 0;
    setModalField(app, 0, "名称", prefill);
}

fn confirmPrompt(app: *App) void {
    if (app.prompt_action == .none) { closeModal(app); return; }
    const name = std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t");
    if (name.len == 0 or name.len > 120) { setModalError(app, "名称不能为空且长度不超过 120"); return; }
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) { setModalError(app, "名称无效"); return; }
    if (std.mem.indexOfScalar(u8, name, '/') != null) { setModalError(app, "名称不能包含 /"); return; }
    var buf: [256]u8 = undefined;
    const full = joinCwdName(app, name, &buf);
    if (full.len == 0) { setModalError(app, "路径过长"); return; }
    const fz = allocPathSentinel(app, full) orelse { setModalError(app, "内存不足"); return; };
    var rc: c_int = -1;
    switch (app.prompt_action) {
        .mkdir => rc = c.zvmm_fs_mkdir(fz.ptr),
        .newfile => rc = c.zvmm_fs_create_file(fz.ptr),
        .rename => {
            const src = app.prompt_target[0..app.prompt_target_len];
            const sz = allocPathSentinel(app, src) orelse { setModalError(app, "内存不足"); return; };
            rc = c.zvmm_fs_rename(sz.ptr, fz.ptr);
        },
        .none => {},
    }
    if (rc != 0) {
        setModalError(app, if (rc == -2) "同名文件或目录已存在" else "操作失败（请检查权限或名称）");
        return;
    }
    app.modal = .files;
    app.modal_field_count = 0;
    app.modal_error_len = 0;
    reloadFileDir(app);
    setStatus(app, switch (app.prompt_action) {
        .mkdir => "已新建文件夹",
        .newfile => "已新建文件",
        .rename => "已重命名",
        .none => "",
    });
}

fn openRenamePrompt(app: *App) void {
    var buf: [256]u8 = undefined;
    const full = fileSelectedPath(app, &buf);
    if (full.len == 0) { setStatus(app, "请先选择一个文件或文件夹"); return; }
    const base = if (std.mem.lastIndexOfScalar(u8, full, '/')) |i| full[i + 1 ..] else full;
    var tbuf: [256]u8 = undefined;
    const tn = @min(tbuf.len, full.len);
    @memcpy(tbuf[0..tn], full[0..tn]);
    openPrompt(app, .rename, "重命名", base, tbuf[0..tn]);
}

fn fileDeleteSelected(app: *App) void {
    if (app.modal != .files) return;
    var buf: [256]u8 = undefined;
    const full = fileSelectedPath(app, &buf);
    if (full.len == 0) { setStatus(app, "请先选择要删除的项目"); return; }
    const fz = allocPathSentinel(app, full) orelse { setStatus(app, "内存不足"); return; };
    if (c.zvmm_fs_delete(fz.ptr) != 0) { setStatus(app, "删除失败"); return; }
    reloadFileDir(app);
    setStatus(app, "已删除");
}

fn fileCopySelected(app: *App, cut: bool) void {
    if (app.modal != .files) return;
    var buf: [256]u8 = undefined;
    const full = fileSelectedPath(app, &buf);
    if (full.len == 0) { setStatus(app, "请先选择项目"); return; }
    copyFixed(&app.clip_path, &app.clip_path_len, full);
    app.clip_is_cut = cut;
    setStatus(app, if (cut) "已剪切到剪贴板" else "已复制到剪贴板");
}

fn filePaste(app: *App) void {
    if (app.modal != .files) return;
    if (app.clip_path_len == 0) { setStatus(app, "剪贴板为空"); return; }
    const src = app.clip_path[0..app.clip_path_len];
    const base = if (std.mem.lastIndexOfScalar(u8, src, '/')) |i| src[i + 1 ..] else src;
    if (base.len == 0) return;
    var dbuf: [256]u8 = undefined;
    const dst = joinCwdName(app, base, &dbuf);
    if (dst.len == 0) { setStatus(app, "路径过长"); return; }
    if (std.mem.eql(u8, src, dst)) { setStatus(app, "源与目标相同"); return; }
    const sz = allocPathSentinel(app, src) orelse { setStatus(app, "内存不足"); return; };
    const dz = allocPathSentinel(app, dst) orelse { setStatus(app, "内存不足"); return; };
    const rc = if (app.clip_is_cut) c.zvmm_fs_move(sz.ptr, dz.ptr) else c.zvmm_fs_copy(sz.ptr, dz.ptr);
    if (rc != 0) { setStatus(app, "粘贴失败（可能目标已存在或无权限）"); return; }
    if (app.clip_is_cut) { app.clip_path_len = 0; app.clip_is_cut = false; }
    reloadFileDir(app);
    setStatus(app, if (app.clip_is_cut) "已移动" else "已复制粘贴");
}

fn fileToggleUsb(app: *App) void {
    var mnt: [256]u8 = undefined;
    const rc = c.zvmm_usb_toggle(@ptrCast(&mnt), mnt.len);
    const len = strlenC(&mnt);
    if (rc == 1 and len > 0) {
        copyFixed(&app.file_cwd, &app.file_cwd_len, mnt[0..len]);
        app.file_sel = 0;
        app.file_scroll = 0;
        reloadFileDir(app);
        setStatus(app, "已挂载 U 盘");
        logEvent(app, 3, "U盘已挂载 {s}", .{mnt[0..len]});
    } else if (rc == 0) {
        if (std.mem.startsWith(u8, app.file_cwd[0..app.file_cwd_len], "/mnt/usb") or
            std.mem.startsWith(u8, app.file_cwd[0..app.file_cwd_len], "/run/usb")) {
            copyFixed(&app.file_cwd, &app.file_cwd_len, "/mnt/appdata");
        }
        reloadFileDir(app);
        setStatus(app, "已卸载 U 盘");
        logEvent(app, 0, "U盘已卸载", .{});
    } else {
        setStatus(app, "未找到外部 U 盘（已排除系统盘），请插入后重试");
        logEvent(app, 1, "未找到可挂载的 U 盘", .{});
    }
    app.need_redraw = true;
}

fn fileToggleUp2k(app: *App) void {
    const was = c.zvmm_up2k_running() == 1;
    if (was) {
        _ = c.zvmm_up2k_stop();
        app.up2k_running = c.zvmm_up2k_running() == 1;
        if (app.up2k_running) {
            setStatus(app, "关闭 up2k-server 失败");
            logEvent(app, 2, "关闭 up2k 失败", .{});
        } else {
            setStatus(app, "up2k-server 已关闭");
            logEvent(app, 0, "up2k-server 已关闭", .{});
        }
    } else {
        _ = c.zvmm_up2k_start();
        app.up2k_running = c.zvmm_up2k_running() == 1;
        if (app.up2k_running) {
            setStatus(app, "up2k-server 已启动（端口 3931）");
            logEvent(app, 3, "up2k-server 已启动", .{});
        } else {
            setStatus(app, "启动 up2k-server 失败");
            logEvent(app, 2, "启动 up2k 失败", .{});
        }
    }
    app.need_redraw = true;
}

fn debugButtonRect(app: *const App) Rect {
    const w: u32 = 86;
    const h: u32 = 28;
    return .{ .x = if (app.cw > w + 12) app.cw - w - 12 else 0, .y = 12, .w = w, .h = h };
}

fn toggleDebugd(app: *App) void {
    const was = c.zvmm_debugd_running() == 1;
    if (was) {
        _ = c.zvmm_debugd_stop();
        app.debugd_running = c.zvmm_debugd_running() == 1;
        if (app.debugd_running) {
            setStatus(app, "关闭 Debug 端口 1234 失败");
            logEvent(app, 2, "关闭 debugd 失败", .{});
        } else {
            setStatus(app, "Debug 测试端口 1234 已关闭");
            logEvent(app, 1, "debugd 端口 1234 已关闭", .{});
        }
    } else {
        _ = c.zvmm_debugd_start();
        app.debugd_running = c.zvmm_debugd_running() == 1;
        if (app.debugd_running) {
            setStatus(app, "Debug 测试端口 1234 已启动");
            logEvent(app, 3, "debugd 端口 1234 已启动", .{});
        } else {
            setStatus(app, "启动 Debug 端口 1234 失败");
            logEvent(app, 2, "启动 debugd 失败", .{});
        }
    }
    app.need_redraw = true;
}

fn fileStartEdit(app: *App) void {
    if (app.file_count == 0 or app.file_sel >= app.file_count) return;
    if (app.file_entries[app.file_sel].is_dir) return;
    var buf: [256]u8 = undefined;
    const full = fileSelectedPath(app, &buf);
    if (full.len == 0) return;
    const fz = allocPathSentinel(app, full) orelse { setStatus(app, "内存不足"); return; };
    var len: usize = 0;
    const raw = c.zvmm_read_file(fz.ptr, &len);
    if (raw == null) { setStatus(app, "无法读取文件"); return; }
    defer c.free(@ptrCast(raw));
    if (len > 256 * 1024) { setStatus(app, "文件过大（最大 256KB）"); return; }
    const copy = app.arena.alloc(u8, @max(1, len + 1024)) catch { setStatus(app, "内存不足"); return; };
    if (len > 0) @memcpy(copy[0..len], raw[0..len]);
    app.edit_buf = copy;
    app.edit_len = len;
    app.edit_cursor = len;
    app.edit_scroll = 0;
    app.edit_dirty = false;
    const pn = @min(app.edit_path.len, full.len);
    @memcpy(app.edit_path[0..pn], full[0..pn]);
    app.edit_path_len = pn;
    app.modal = .edit;
    app.modal_field_count = 0;
    app.modal_error_len = 0;
}

fn editorSave(app: *App) void {
    if (app.modal != .edit) return;
    const pz = allocPathSentinel(app, app.edit_path[0..app.edit_path_len]) orelse { setModalError(app, "内存不足"); return; };
    if (c.zvmm_write_file(pz.ptr, @ptrCast(app.edit_buf.ptr), app.edit_len) != 0) {
        setModalError(app, "保存失败（权限或路径错误）");
        return;
    }
    app.edit_dirty = false;
    app.modal_error_len = 0;
    setStatus(app, "已保存文件");
}

fn closeEditor(app: *App) void {
    app.modal = .files;
    app.modal_field_count = 0;
    app.modal_error_len = 0;
    reloadFileDir(app);
}

fn editInsert(app: *App, text: []const u8) void {
    if (app.edit_len + text.len > app.edit_buf.len) { setModalError(app, "已达 256KB 上限"); return; }
    const tail = app.edit_len - app.edit_cursor;
    if (tail > 0) std.mem.copyBackwards(u8, app.edit_buf[app.edit_cursor + text.len .. app.edit_len + text.len], app.edit_buf[app.edit_cursor..app.edit_len]);
    @memcpy(app.edit_buf[app.edit_cursor .. app.edit_cursor + text.len], text);
    app.edit_len += text.len;
    app.edit_cursor += text.len;
    app.edit_dirty = true;
}

fn editBackspace(app: *App) void {
    if (app.edit_cursor == 0) return;
    const tail = app.edit_len - app.edit_cursor;
    if (tail > 0) std.mem.copyForwards(u8, app.edit_buf[app.edit_cursor - 1 .. app.edit_len - 1], app.edit_buf[app.edit_cursor..app.edit_len]);
    app.edit_len -= 1;
    app.edit_cursor -= 1;
    app.edit_dirty = true;
}

fn editDelete(app: *App) void {
    if (app.edit_cursor >= app.edit_len) return;
    const tail = app.edit_len - app.edit_cursor - 1;
    if (tail > 0) std.mem.copyForwards(u8, app.edit_buf[app.edit_cursor..app.edit_len - 1], app.edit_buf[app.edit_cursor + 1 .. app.edit_len]);
    app.edit_len -= 1;
    app.edit_dirty = true;
}

fn editLineStart(app: *const App, pos: usize) usize {
    var p = @min(pos, app.edit_len);
    while (p > 0 and app.edit_buf[p - 1] != '\n') p -= 1;
    return p;
}

fn editLineEnd(app: *const App, pos: usize) usize {
    var p = @min(pos, app.edit_len);
    while (p < app.edit_len and app.edit_buf[p] != '\n') p += 1;
    return p;
}

fn editMoveVertical(app: *App, dir: i32) void {
    const start = editLineStart(app, app.edit_cursor);
    const col = app.edit_cursor - start;
    if (dir < 0) {
        if (start == 0) { app.edit_cursor = 0; return; }
        const prev_end = start - 1;
        const prev_start = editLineStart(app, prev_end);
        app.edit_cursor = @min(prev_start + col, prev_end);
    } else {
        const end = editLineEnd(app, app.edit_cursor);
        if (end >= app.edit_len) { app.edit_cursor = app.edit_len; return; }
        const next_start = end + 1;
        const next_end = editLineEnd(app, next_start);
        app.edit_cursor = @min(next_start + col, next_end);
    }
}

fn fileActionLabel(a: FileAction) []const u8 {
    return switch (a) {
        .mkdir => "新建目录",
        .newfile => "新建文件",
        .rename => "重命名",
        .edit => "编辑",
        .delete => "删除",
        .copy => "复制",
        .cut => "剪切",
        .paste => "粘贴",
        .usb => "挂载U盘",
        .up2k => "启动up2k-server",
    };
}

fn fileActionLabelFor(app: *const App, a: FileAction) []const u8 {
    if (a == .up2k) return if (app.up2k_running) "关闭up2k-server" else "启动up2k-server";
    return fileActionLabel(a);
}

fn fileActions() [10]FileAction {
    return .{ .mkdir, .newfile, .rename, .edit, .delete, .copy, .cut, .paste, .usb, .up2k };
}

fn fileToolbarRect(app: *const App) Rect {
    const r = modalRect(app);
    return .{ .x = r.x + 24, .y = r.y + 112, .w = r.w - 48, .h = 64 };
}

fn fileActionRect(app: *const App, idx: usize) Rect {
    const tb = fileToolbarRect(app);
    const cols: u32 = 5;
    const gap: u32 = 6;
    const bw = (tb.w - (cols - 1) * gap) / cols;
    const bh: u32 = 28;
    const row: u32 = @intCast(idx / 5);
    const col: u32 = @intCast(idx % 5);
    return .{ .x = tb.x + col * (bw + gap), .y = tb.y + row * (bh + 8), .w = bw, .h = bh };
}

fn fileActionAt(app: *const App, x: i32, y: i32) ?FileAction {
    if (app.modal != .files) return null;
    const acts = fileActions();
    for (acts, 0..) |a, i| {
        if (pointerInRect(fileActionRect(app, i), x, y)) return a;
    }
    return null;
}

fn fileActionClick(app: *App, a: FileAction) void {
    switch (a) {
        .mkdir => openPrompt(app, .mkdir, "新建文件夹", "", ""),
        .newfile => openPrompt(app, .newfile, "新建文件", "", ""),
        .rename => openRenamePrompt(app),
        .edit => fileStartEdit(app),
        .delete => fileDeleteSelected(app),
        .copy => fileCopySelected(app, false),
        .cut => fileCopySelected(app, true),
        .paste => filePaste(app),
        .usb => fileToggleUsb(app),
        .up2k => fileToggleUp2k(app),
    }
}

// ---------- dynamic plugin host client + plugin manager modal ----------

fn fixedSet(dst: []u8, len: *usize, src: []const u8) void {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    len.* = n;
}

fn fixedSlice(buf: []const u8, len: usize) []const u8 {
    return buf[0..@min(buf.len, len)];
}

fn pluginClose(app: *App) void {
    if (app.plugin_fd >= 0) {
        _ = c.close(app.plugin_fd);
        app.plugin_fd = -1;
    }
    app.plugin_len = 0;
    app.plugin_waiting = false;
    app.plugin_have_head = false;
    app.plugin_req = .none;
}

fn onPluginReady(ud: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ud.?));
    if (app.plugin_fd < 0) return;
    var eof = false;
    while (true) {
        if (app.plugin_len >= app.plugin_buf.len) {
            app.plugin_len = 0;
        }
        const n = c.read(app.plugin_fd, app.plugin_buf[app.plugin_len..].ptr, app.plugin_buf.len - app.plugin_len);
        if (n < 0) break;
        if (n == 0) {
            eof = true;
            break;
        }
        app.plugin_len += @intCast(n);
        if (app.plugin_len >= app.plugin_buf.len) break;
    }
    pluginConsumeLines(app);
    if (eof) {
        const was_waiting = app.plugin_waiting;
        pluginClose(app);
        app.plugin_busy = false;
        if (was_waiting) pluginSetOutput(app, false, "插件服务", "与 zvmm-plugind 的连接已断开");
        app.plugin_last_try_ms = nowMs();
    }
    app.need_redraw = true;
}

fn pluginConsumeLines(app: *App) void {
    while (true) {
        const nl = std.mem.indexOfScalar(u8, app.plugin_buf[0..app.plugin_len], '\n') orelse break;
        var line = app.plugin_buf[0..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        // Copy the line out before shifting the buffer.
        var line_copy: [2048]u8 = undefined;
        const ln = @min(line.len, line_copy.len);
        @memcpy(line_copy[0..ln], line[0..ln]);
        const rest = app.plugin_len - (nl + 1);
        if (rest > 0) std.mem.copyForwards(u8, app.plugin_buf[0..rest], app.plugin_buf[nl + 1 .. app.plugin_len]);
        app.plugin_len = rest;
        pluginHandleLine(app, line_copy[0..ln]);
    }
}

fn pluginSetOutput(app: *App, ok: bool, title: []const u8, text: []const u8) void {
    app.plugin_out_ok = ok;
    fixedSet(&app.plugin_out_title, &app.plugin_out_title_len, title);
    const n = @min(app.plugin_out.len, text.len);
    @memcpy(app.plugin_out[0..n], text[0..n]);
    app.plugin_out_len = n;
    app.plugin_busy = false;
    app.need_redraw = true;
}

fn pluginParseListLine(app: *App, line: []const u8) void {
    if (!std.mem.startsWith(u8, line, "PLUGIN|")) return;
    if (app.plugin_count >= app.plugins.len) return;
    var it = std.mem.splitScalar(u8, line[7..], '|');
    const id = it.next() orelse "";
    const name = it.next() orelse "";
    const ver = it.next() orelse "";
    const status = it.next() orelse "";
    const cat = it.next() orelse "";
    const icon = it.next() orelse "";
    const btns = it.next() orelse "";
    const desc = it.next() orelse "";
    const errm = it.next() orelse "";
    const ui_en = it.next() orelse "0";
    const ui_title = it.next() orelse "";
    const ui_w = it.next() orelse "760";
    const ui_h = it.next() orelse "540";
    const entry = it.next() orelse "bin/run.sh";
    const info = &app.plugins[app.plugin_count];
    info.* = .{};
    fixedSet(&info.id, &info.id_len, id);
    fixedSet(&info.name, &info.name_len, name);
    fixedSet(&info.version, &info.version_len, ver);
    fixedSet(&info.status, &info.status_len, status);
    fixedSet(&info.category, &info.category_len, cat);
    fixedSet(&info.icon, &info.icon_len, icon);
    fixedSet(&info.desc, &info.desc_len, desc);
    fixedSet(&info.err, &info.err_len, errm);
    info.ui_enabled = std.mem.eql(u8, ui_en, "1");
    fixedSet(&info.ui_title, &info.ui_title_len, ui_title);
    info.ui_width = std.fmt.parseInt(u32, ui_w, 10) catch 760;
    info.ui_height = std.fmt.parseInt(u32, ui_h, 10) catch 540;
    fixedSet(&info.entry, &info.entry_len, entry);
    var bit = std.mem.splitScalar(u8, btns, ',');
    while (bit.next()) |bs| {
        if (bs.len == 0 or info.button_count >= info.buttons.len) continue;
        var b_it = std.mem.splitScalar(u8, bs, ':');
        const bid = b_it.next() orelse "";
        const blabel = b_it.next() orelse "";
        const bstyle = b_it.next() orelse "";
        const b = &info.buttons[info.button_count];
        fixedSet(&b.id, &b.id_len, bid);
        fixedSet(&b.label, &b.label_len, blabel);
        fixedSet(&b.style, &b.style_len, bstyle);
        info.button_count += 1;
    }
    app.plugin_count += 1;
}

fn pluginHandleLine(app: *App, line: []const u8) void {
    if (!app.plugin_have_head) {
        if (std.mem.eql(u8, line, "ok")) {
            app.plugin_have_head = true;
            app.plugin_head_ok = true;
            if (app.plugin_req == .list) app.plugin_count = 0;
        } else if (std.mem.eql(u8, line, "err")) {
            app.plugin_have_head = true;
            app.plugin_head_ok = false;
        }
        return;
    }
    if (app.plugin_req == .list) {
        if (std.mem.eql(u8, line, "END")) {
            app.plugin_waiting = false;
            app.plugin_have_head = false;
            app.plugin_req = .none;
            app.plugin_last_list_ms = nowMs();
            app.need_redraw = true;
            return;
        }
        pluginParseListLine(app, line);
        return;
    }
    // Single-result requests: strip "KIND|" prefix.
    var text = line;
    if (std.mem.indexOfScalar(u8, line, '|')) |bar| {
        if (bar <= 8) text = line[bar + 1 ..];
    }
    const req = app.plugin_req;
    app.plugin_busy = false;
    app.plugin_waiting = false;
    app.plugin_have_head = false;
    app.plugin_req = .none;
    if (req == .run) {
        pluginSetOutput(app, app.plugin_head_ok, fixedSlice(&app.plugin_out_title, app.plugin_out_title_len), text);
    } else if (req == .reload) {
        app.plugin_busy = false;
        pluginSetOutput(app, app.plugin_head_ok, "重新加载插件", text);
        app.plugin_last_list_ms = 0;
        if (app.modal == .plugins) pluginRequestList(app);
    } else if (req == .manage) {
        pluginSetOutput(app, app.plugin_head_ok, "插件管理", text);
        app.plugin_last_list_ms = 0;
        if (app.modal == .plugins) pluginRequestList(app);
    }
}

fn pluginConnectSocket(app: *App) bool {
    if (app.plugin_fd >= 0) return true;
    app.plugin_last_try_ms = nowMs();
    var pbuf: [320]u8 = undefined;
    const ps = std.fmt.bufPrint(&pbuf, "{s}/plugin.sock", .{app.opts.run_dir}) catch return false;
    pbuf[ps.len] = 0;
    const fd = c.zvmm_connect_unix(@ptrCast(pbuf[0 .. ps.len + 1].ptr), 0);
    if (fd < 0) return false;
    _ = c.zvmm_set_nonblock(fd);
    app.plugin_fd = fd;
    app.plugin_len = 0;
    c.zmain_add_fd(fd, onPluginReady, app);
    std.debug.print("plugins: connected to zvmm-plugind ({s})\n", .{ps});
    return true;
}

fn pluginSend(a: *App, line: []const u8, kind: PluginReq) bool {
    if (a.plugin_fd < 0) {
        _ = pluginConnectSocket(a);
    }
    if (a.plugin_fd < 0) {
        pluginSetOutput(a, false, "插件服务", "未连接到 zvmm-plugind（/run/zvmm/plugin.sock）");
        return false;
    }
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}\n", .{line}) catch return false;
    var off: usize = 0;
    while (off < msg.len) {
        const n = c.write(a.plugin_fd, msg.ptr + off, msg.len - off);
        if (n <= 0) {
            pluginClose(a);
            pluginSetOutput(a, false, "插件服务", "写入插件服务失败，请重试");
            return false;
        }
        off += @intCast(n);
    }
    a.plugin_waiting = true;
    a.plugin_req = kind;
    a.plugin_req_ms = nowMs();
    a.plugin_have_head = false;
    a.plugin_len = 0;
    return true;
}

fn pluginRequestList(app: *App) void {
    if (app.plugin_waiting) return;
    if (!pluginSend(app, "list", .list)) return;
    // A list response does not use the output/status panel.
    app.plugin_busy = false;
    app.need_redraw = true;
}

fn pluginReload(app: *App) void {
    if (app.plugin_waiting) return;
    app.plugin_busy = true;
    fixedSet(&app.plugin_busy_text, &app.plugin_busy_text_len, "正在重新扫描插件目录...");
    fixedSet(&app.plugin_out_title, &app.plugin_out_title_len, "重新加载插件");
    app.plugin_out_len = 0;
    if (!pluginSend(app, "reload", .reload)) return;
    app.need_redraw = true;
}

fn pluginRunAction(app: *App, plugin_idx: usize, action: []const u8) void {
    if (app.plugin_waiting or app.plugin_busy) return;
    if (plugin_idx >= app.plugin_count) return;
    const p = &app.plugins[plugin_idx];
    var title: [128]u8 = undefined;
    const ts = std.fmt.bufPrint(&title, "{s} · {s}", .{ fixedSlice(&p.name, p.name_len), action }) catch "插件动作";
    fixedSet(&app.plugin_out_title, &app.plugin_out_title_len, ts);
    fixedSet(&app.plugin_busy_text, &app.plugin_busy_text_len, "正在执行插件动作...");
    app.plugin_out_len = 0;
    app.plugin_out_ok = true;
    app.plugin_busy = true;
    var req: [256]u8 = undefined;
    const rs = std.fmt.bufPrint(&req, "run|{s}|{s}", .{ fixedSlice(&p.id, p.id_len), action }) catch {
        app.plugin_busy = false;
        return;
    };
    if (!pluginSend(app, rs, .run)) return;
    app.need_redraw = true;
}

fn pluginToggle(app: *App, plugin_idx: usize) void {
    if (app.plugin_waiting or app.plugin_busy) return;
    if (plugin_idx >= app.plugin_count) return;
    const p = &app.plugins[plugin_idx];
    const enabled = !std.mem.eql(u8, fixedSlice(&p.status, p.status_len), "disabled");
    var req: [128]u8 = undefined;
    const rs = std.fmt.bufPrint(&req, "{s}|{s}", .{ if (enabled) "disable" else "enable", fixedSlice(&p.id, p.id_len) }) catch return;
    fixedSet(&app.plugin_out_title, &app.plugin_out_title_len, "插件管理");
    fixedSet(&app.plugin_busy_text, &app.plugin_busy_text_len, if (enabled) "正在禁用插件..." else "正在启用插件...");
    app.plugin_out_len = 0;
    app.plugin_busy = true;
    if (!pluginSend(app, rs, .manage)) return;
    app.need_redraw = true;
}

fn pluginPoll(app: *App) void {
    if (app.plugin_fd < 0 and nowMs() - app.plugin_last_try_ms >= 1000) {
        _ = pluginConnectSocket(app);
    }
    if (app.plugin_waiting and nowMs() - app.plugin_req_ms > 35000) {
        pluginClose(app);
        app.plugin_busy = false;
        pluginSetOutput(app, false, "插件服务", "插件响应超时，连接已重置");
    }
    if ((app.modal == .plugins or app.plugin_count == 0) and app.plugin_fd >= 0 and !app.plugin_waiting and nowMs() - app.plugin_last_list_ms >= 1500) {
        pluginRequestList(app);
    }
}

fn openPluginsModal(app: *App) void {
    app.modal = .plugins;
    app.modal_error_len = 0;
    app.plugin_last_list_ms = 0;
    app.need_redraw = true;
    pluginRequestList(app);
}

fn pluginCardHeight() u32 {
    return 108;
}

fn pluginModalLayout(app: *const App, r: Rect) struct { top: u32, bottom: u32, reserve: bool } {
    const reserve = app.plugin_busy or app.plugin_out_len > 0;
    const top = r.y + 66;
    var bottom = r.y + r.h - 84;
    if (reserve and bottom > top + 180) bottom -= 146;
    return .{ .top = top, .bottom = bottom, .reserve = reserve };
}

fn pluginVisibleRows(app: *const App) usize {
    const r = modalRect(app);
    const lay = pluginModalLayout(app, r);
    const h = pluginCardHeight() + 10;
    if (lay.bottom <= lay.top) return 1;
    const n = (lay.bottom - lay.top) / h;
    return @max(1, @min(@as(u32, 6), n));
}

fn pluginCardRect(app: *const App, idx: usize) Rect {
    const r = modalRect(app);
    const lay = pluginModalLayout(app, r);
    const pad: u32 = 28;
    const h = pluginCardHeight();
    return .{ .x = r.x + pad, .y = lay.top + @as(u32, @intCast(idx)) * (h + 10), .w = r.w - 2 * pad, .h = h };
}

fn pluginActionRect(app: *const App, card: Rect, bi: usize, count: usize) Rect {
    _ = app;
    const bw: u32 = 118;
    const bh: u32 = 30;
    const gap: u32 = 8;
    const toggle_w: u32 = 74;
    const total = @as(u32, @intCast(count)) * bw + @as(u32, @intCast(if (count > 1) count - 1 else 0)) * gap;
    const toggle_x = card.x + card.w - 16 - toggle_w;
    const x0 = if (toggle_x > total + 28 + 104) toggle_x - 12 - total - 104 else card.x + 16;
    return .{ .x = x0 + @as(u32, @intCast(bi)) * (bw + gap), .y = card.y + card.h - 42, .w = bw, .h = bh };
}

fn pluginUiOpenRect(card: Rect) Rect {
    const toggle_x = card.x + card.w - 16 - 74;
    return .{ .x = if (toggle_x > card.x + 116) toggle_x - 8 - 96 else card.x + 16, .y = card.y + card.h - 42, .w = 96, .h = 30 };
}

fn pluginToggleRect(card: Rect) Rect {
    return .{ .x = card.x + card.w - 16 - 74, .y = card.y + card.h - 42, .w = 74, .h = 30 };
}

fn pluginModalClick(app: *App, x: i32, y: i32) bool {
    const vis = pluginVisibleRows(app);
    var idx: usize = 0;
    while (idx < app.plugin_count and idx < vis) : (idx += 1) {
        const card = pluginCardRect(app, idx);
        if (!pointerInRect(card, x, y)) continue;
        const p = &app.plugins[idx];
        if (p.ui_enabled and pointerInRect(pluginUiOpenRect(card), x, y)) {
            openPluginUi(app, idx);
            return true;
        }
        if (pointerInRect(pluginToggleRect(card), x, y)) {
            pluginToggle(app, idx);
            return true;
        }
        const nb = @min(p.button_count, 3);
        for (0..nb) |bi| {
            if (pointerInRect(pluginActionRect(app, card, bi, nb), x, y)) {
                pluginRunAction(app, idx, fixedSlice(&p.buttons[bi].id, p.buttons[bi].id_len));
                return true;
            }
        }
        return true;
    }
    return false;
}

fn drawWrappedLines(app: *App, x: u32, y: u32, max_w: u32, text: []const u8, color: u32, scale: u32, max_lines: u32) void {
    var off: usize = 0;
    var line: u32 = 0;
    const line_h: u32 = if (scale >= 2) 22 else 17;
    while (off < text.len and line < max_lines) {
        var end = off;
        var w: u32 = 0;
        while (end < text.len) {
            const clen = std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
            const next = @min(text.len, end + clen);
            const cw = textWidth(text[end..next], scale);
            if (w + cw > max_w and end > off) break;
            w += cw;
            end = next;
        }
        if (end == off) break;
        uiText(app, x, y + line * line_h, text[off..end], color, scale);
        off = end;
        line += 1;
    }
}

fn drawPluginsModal(app: *App, r: Rect, pad: u32) void {
    const lay = pluginModalLayout(app, r);
    const vis = pluginVisibleRows(app);
    var info: [160]u8 = undefined;
    const info_s = if (app.plugin_fd < 0)
        "插件服务未连接"
    else
        std.fmt.bufPrint(&info, "插件目录 /mnt/appdata/plugins · 共 {d} 个插件 · 放入插件包后自动热加载", .{app.plugin_count}) catch "插件";
    uiText(app, r.x + pad, r.y + 64, fitTextPrefix(info_s, r.w - 2 * pad, 1), 0xFF94A3B8, 1);

    if (app.plugin_count == 0) {
        const box = Rect{ .x = r.x + pad, .y = lay.top + 10, .w = r.w - 2 * pad, .h = 130 };
        uiRect(app, box.x, box.y, box.w, box.h, 0xFF0F1622);
        uiStroke(app, box, 1, 0xFF334155);
        uiText(app, box.x + 20, box.y + 24, "未发现插件", 0xFFE2E8F0, 2);
        const hint1 = "将插件目录放入 /mnt/appdata/plugins/<id>/（包含 plugin.toml 与可执行入口）";
        const hint2 = "示例插件位于 /usr/share/zvmm/plugin-examples，可直接复制到数据盘；无需刷写固件。";
        drawWrappedLines(app, box.x + 20, box.y + 64, box.w - 40, hint1, 0xFF94A3B8, 1, 2);
        drawWrappedLines(app, box.x + 20, box.y + 86, box.w - 40, hint2, 0xFF64748B, 1, 2);
    }

    var idx: usize = 0;
    while (idx < app.plugin_count and idx < vis) : (idx += 1) {
        const p = &app.plugins[idx];
        const card = pluginCardRect(app, idx);
        const status_s = fixedSlice(&p.status, p.status_len);
        const ready = std.mem.eql(u8, status_s, "ready");
        const disabled = std.mem.eql(u8, status_s, "disabled");
        const accent: u32 = if (ready) 0xFF22C55E else if (disabled) 0xFF64748B else 0xFFEF4444;
        uiRect(app, card.x, card.y, card.w, card.h, 0xFF101827);
        uiStroke(app, card, 1, 0xFF2A3648);
        uiRect(app, card.x, card.y, 4, card.h, accent);

        const title = fixedSlice(&p.name, p.name_len);
        uiText(app, card.x + 18, card.y + 12, fitTextPrefix(title, card.w / 2, 2), 0xFFF1F5F9, 2);
        const id_s = fixedSlice(&p.id, p.id_len);
        var sub: [160]u8 = undefined;
        const sub_s = std.fmt.bufPrint(&sub, "ID: {s}  ·  v{s}  ·  {s}", .{ id_s, fixedSlice(&p.version, p.version_len), fixedSlice(&p.category, p.category_len) }) catch id_s;
        uiText(app, card.x + 18, card.y + 40, fitTextPrefix(sub_s, card.w - 190, 1), 0xFF94A3B8, 1);

        const badge_txt: []const u8 = if (ready) "运行就绪" else if (disabled) "已禁用" else "错误";
        const bw: u32 = 86;
        const bx = card.x + card.w - 16 - bw;
        uiRect(app, bx, card.y + 12, bw, 24, if (ready) 0xFF14532D else if (disabled) 0xFF334155 else 0xFF7F1D1D);
        uiText(app, bx + (bw - textWidth(badge_txt, 1)) / 2, card.y + 17, badge_txt, if (ready) 0xFF86EFAC else if (disabled) 0xFFCBD5E1 else 0xFFFCA5A5, 1);

        if (p.desc_len > 0) {
            uiText(app, card.x + 18, card.y + 58, fitTextPrefix(fixedSlice(&p.desc, p.desc_len), card.w - 190, 1), 0xFFCBD5E1, 1);
        } else if (!ready and p.err_len > 0) {
            uiText(app, card.x + 18, card.y + 58, fitTextPrefix(fixedSlice(&p.err, p.err_len), card.w - 190, 1), 0xFFFCA5A5, 1);
        } else {
            uiText(app, card.x + 18, card.y + 58, "无描述", 0xFF64748B, 1);
        }
        if (!ready and p.err_len > 0 and p.desc_len > 0) {
            uiText(app, card.x + 18, card.y + 74, fitTextPrefix(fixedSlice(&p.err, p.err_len), card.w - 190, 1), 0xFFFCA5A5, 1);
        }

        // Open plugin UI button
        if (p.ui_enabled) {
            const ur = pluginUiOpenRect(card);
            uiRoundRect(app, ur.x, ur.y, ur.w, ur.h, @as(u32, 6), if (ready) 0xFF2563EB else 0xFF334155);
            uiText(app, ur.x + (ur.w - textWidth("打开界面", 1)) / 2, ur.y + 8, "打开界面", if (ready) 0xFFFFFFFF else 0xFF64748B, 1);
        }

        // Toggle button
        const tr = pluginToggleRect(card);
        const tlabel: []const u8 = if (disabled) "启用" else "禁用";
        uiRoundRect(app, tr.x, tr.y, tr.w, tr.h, @as(u32, 6), if (disabled) 0xFF22C55E else 0xFF64748B);
        uiText(app, tr.x + (tr.w - textWidth(tlabel, 1)) / 2, tr.y + 8, tlabel, if (disabled) 0xFF86EFAC else 0xFFE2E8F0, 1);

        // Action buttons
        const nb = @min(p.button_count, 3);
        for (0..nb) |bi| {
            const b = &p.buttons[bi];
            const br = pluginActionRect(app, card, bi, nb);
            const hover = pointerInRect(br, app.ptr_x, app.ptr_y);
            const primary = std.mem.eql(u8, fixedSlice(&b.style, b.style_len), "primary");
            _ = hover;
            uiRoundRect(app, br.x, br.y, br.w, br.h, @as(u32, 6), if (primary and ready) 0xFF60A5FA else 0xFF334155);
            uiText(app, br.x + (br.w - textWidth(fixedSlice(&b.label, b.label_len), 1)) / 2, br.y + 8, fitTextPrefix(fixedSlice(&b.label, b.label_len), br.w - 8, 1), if (ready) 0xFFF1F5F9 else 0xFF64748B, 1);
        }
    }
    if (app.plugin_count > vis) {
        var more: [80]u8 = undefined;
        const ms = std.fmt.bufPrint(&more, "还有 {d} 个插件未显示", .{app.plugin_count - vis}) catch "";
        uiText(app, r.x + pad, lay.bottom + 6, ms, 0xFF94A3B8, 1);
    }

    if (lay.reserve) {
        const out_h: u32 = 132;
        const ob = Rect{ .x = r.x + pad, .y = r.y + r.h - 84 - out_h, .w = r.w - 2 * pad, .h = out_h };
        uiRect(app, ob.x, ob.y, ob.w, ob.h, 0xFF0B1220);
        uiStroke(app, ob, 1, if (app.plugin_busy) 0xFF3B82F6 else if (app.plugin_out_ok) 0xFF2A6A4A else 0xFF6B2C2C);
        uiRect(app, ob.x, ob.y, 4, ob.h, if (app.plugin_busy) 0xFF3B82F6 else if (app.plugin_out_ok) 0xFF22C55E else 0xFFEF4444);
        const ot = fixedSlice(&app.plugin_out_title, app.plugin_out_title_len);
        uiText(app, ob.x + 16, ob.y + 10, if (ot.len > 0) ot else "插件输出", 0xFFE2E8F0, 1);
        if (app.plugin_busy) {
            uiText(app, ob.x + 16, ob.y + 42, fitTextPrefix(fixedSlice(&app.plugin_busy_text, app.plugin_busy_text_len), ob.w - 32, 2), 0xFF93C5FD, 2);
        } else if (app.plugin_out_len == 0) {
            uiText(app, ob.x + 16, ob.y + 42, "暂无输出", 0xFF64748B, 1);
        } else {
            const col: u32 = if (app.plugin_out_ok) 0xFFD1FAE5 else 0xFFFCA5A5;
            drawWrappedLines(app, ob.x + 16, ob.y + 34, ob.w - 32, app.plugin_out[0..app.plugin_out_len], col, 1, 5);
        }
    }
}

fn modalButtonCount(kind: ModalKind) usize {
    return switch (kind) {
        .create, .config, .terminal, .filepick => 3,
        .network => 4,
        .delete, .files, .prompt, .edit, .plugins => 2,
        else => 0,
    };
}

fn modalButtonLabel(kind: ModalKind, idx: usize) []const u8 {
    return switch (kind) {
        .create => switch (idx) { 0 => "创建", 1 => "选择镜像", else => "取消" },
        .config => switch (idx) { 0 => "保存", 1 => "选择镜像", else => "取消" },
        .delete => if (idx == 0) "删除" else "取消",
        .network => switch (idx) { 0 => "应用主机", 1 => "应用QEMU", else => "关闭" },
        .terminal => switch (idx) { 0 => "清屏", 1 => "重启终端", else => "关闭" },
        .files => if (idx == 0) "上级" else "关闭",
        .filepick => switch (idx) { 0 => "上级", 1 => "选择", else => "取消" },
        .prompt => if (idx == 0) "确定" else "取消",
        .edit => if (idx == 0) "保存" else "返回",
        .plugins => if (idx == 0) "重新加载" else "关闭",
        else => "",
    };
}

fn modalButtonClick(app: *App, bi: usize) void {
    switch (app.modal) {
        .create, .config => {
            if (bi == 0) modalConfirm(app) else if (bi == 1) openIsoPicker(app) else closeModal(app);
        },
        .delete => if (bi == 0) modalConfirm(app) else closeModal(app),
        .network => networkButtonClick(app, bi),
        .terminal => {
            if (bi == 0) {
                termReset(app);
                terminalSend(app, "\x0c");
            } else if (bi == 1) {
                startTerminal(app);
            } else {
                closeModal(app);
            }
        },
        .files => {
            if (bi == 0) fileParent(app) else closeModal(app);
        },
        .filepick => {
            if (bi == 0) {
                fileParent(app);
            } else if (bi == 1) {
                if (app.file_count > 0 and app.file_sel < app.file_count and !app.file_entries[app.file_sel].is_dir) fileActivate(app);
            } else {
                cancelFilePicker(app);
            }
        },
        .prompt => {
            if (bi == 0) modalConfirm(app) else {
                app.modal = .files;
                app.modal_field_count = 0;
                app.modal_error_len = 0;
                reloadFileDir(app);
            }
        },
        .edit => {
            if (bi == 0) editorSave(app) else closeEditor(app);
        },
        .plugins => {
            if (bi == 0) pluginReload(app) else closeModal(app);
        },
        else => {},
    }
}

fn modalButtonAt(app: *const App, x: i32, y: i32) ?usize {
    const n = modalButtonCount(app.modal);
    for (0..n) |i| {
        if (pointerInRect(modalButtonRect(app, i), x, y)) return i;
    }
    return null;
}

fn modalW(app: *const App) u32 {
    const maxw = app.cw - 80;
    const want: u32 = switch (app.modal) {
        .terminal => 1120,
        .files, .filepick, .edit => 1040,
        .network => 1040,
        .plugins => 1060,
        .create, .config => 900,
        .prompt => 640,
        .plugin_ui => app.plugin_ui_w,
        else => 860,
    };
    return if (maxw < want) maxw else want;
}

fn modalH(app: *const App) u32 {
    const maxh = app.ch - 40;
    const want: u32 = switch (app.modal) {
        .terminal => 720,
        .files => 760,
        .filepick => 740,
        .network => 760,
        .plugins => 760,
        .edit => 800,
        .create, .config => 620,
        .prompt => 300,
        .plugin_ui => app.plugin_ui_h,
        else => blk: {
            const n: u32 = @intCast(if (app.modal_field_count == 0) 1 else app.modal_field_count);
            break :blk 150 + n * 46 + 70;
        },
    };
    return if (want > maxh) maxh else want;
}

fn modalRect(app: *const App) Rect {
    const w = modalW(app);
    const h = modalH(app);
    return .{ .x = (app.cw - w) / 2, .y = (app.ch - h) / 2, .w = w, .h = h };
}

fn modalFieldRect(app: *const App, idx: usize) Rect {
    const r = modalRect(app);
    const pad: u32 = 28;
    if (app.modal == .network) {
        const yoff: u32 = switch (app.net_tab) {
            0 => 354,
            1 => 262,
            2 => 494,
            else => 120,
        };
        const step: u32 = if (app.net_tab == 1) 39 else 44;
        const y = r.y + yoff + @as(u32, @intCast(idx)) * step;
        const label_w: u32 = r.w * 32 / 100;
        return .{ .x = r.x + pad + label_w, .y = y, .w = r.w - 2 * pad - label_w, .h = 34 };
    }
    if (app.modal == .prompt) {
        const y = r.y + 96;
        const label_w: u32 = r.w * 28 / 100;
        return .{ .x = r.x + pad + label_w, .y = y, .w = r.w - 2 * pad - label_w, .h = 36 };
    }
    if (app.modal == .create or app.modal == .config) {
        var fields: [6]usize = undefined;
        const n = modalPageFields(app.modal, app.modal_page, &fields);
        var pos: usize = 0;
        for (0..n) |i| {
            if (fields[i] == idx) { pos = i; break; }
        }
        const y = r.y + 108 + @as(u32, @intCast(pos)) * 48;
        const label_w: u32 = r.w * 34 / 100;
        return .{ .x = r.x + pad + label_w, .y = y, .w = r.w - 2 * pad - label_w, .h = 36 };
    }
    const y = r.y + 78 + @as(u32, @intCast(idx)) * 46;
    const label_w: u32 = r.w * 36 / 100;
    return .{ .x = r.x + pad + label_w, .y = y, .w = r.w - 2 * pad - label_w, .h = 34 };
}

fn modalButtonRect(app: *const App, idx: usize) Rect {
    const r = modalRect(app);
    const count = modalButtonCount(app.modal);
    const cnt = if (count == 0) 1 else count;
    const bw: u32 = if (cnt >= 3) 128 else 140;
    const bh: u32 = 40;
    const gap: u32 = 16;
    const total = bw * @as(u32, @intCast(cnt)) + gap * @as(u32, @intCast(cnt - 1));
    const x0 = r.x + (r.w - total) / 2;
    const y = r.y + r.h - bh - 20;
    return .{ .x = x0 + @as(u32, @intCast(idx)) * (bw + gap), .y = y, .w = bw, .h = bh };
}

fn fileListRect(app: *const App) Rect {
    const r = modalRect(app);
    const top: u32 = if (app.modal == .files) r.y + 188 else if (app.modal == .filepick) r.y + 142 else r.y + 92;
    const bottom: u32 = if (app.modal == .files) (r.y + r.h - 132) else if (app.modal == .filepick) (r.y + r.h - 128) else (r.y + r.h - 100);
    return .{ .x = r.x + 24, .y = top, .w = r.w - 48, .h = if (bottom > top) bottom - top else 0 };
}

fn termScreenRect(app: *const App) Rect {
    const r = modalRect(app);
    const w: u32 = TERM_COLS * TERM_CELL_W;
    const h: u32 = TERM_ROWS * TERM_CELL_H;
    return .{ .x = r.x + (r.w - w) / 2, .y = r.y + 108, .w = w, .h = h };
}

fn editAreaRect(app: *const App) Rect {
    const r = modalRect(app);
    const h = if (r.h > 196) r.h - 196 else 0;
    return .{ .x = r.x + 24, .y = r.y + 72, .w = r.w - 48, .h = h };
}

fn fileVisibleRows(app: *const App) usize {
    const lr = fileListRect(app);
    return @max(1, lr.h / 28);
}

fn fileRowAt(app: *const App, x: i32, y: i32) ?usize {
    const lr = fileListRect(app);
    if (lr.h == 0 or !pointerInRect(lr, x, y)) return null;
    const ry: i32 = y - @as(i32, @intCast(lr.y));
    if (ry < 0) return null;
    const idx = app.file_scroll + @as(usize, @intCast(@divTrunc(ry, 28)));
    if (idx < app.file_count) return idx;
    return null;
}

fn uiRect(app: *App, x: u32, y: u32, w: u32, h: u32, color: u32) void {
    var rx = x; var ry = y; var rw = w; var rh = h;
    if (app.pui_clip) |cl| {
        const x1 = @min(@as(u64, x) + w, @as(u64, cl.x) + cl.w);
        const y1 = @min(@as(u64, y) + h, @as(u64, cl.y) + cl.h);
        const x0 = @max(x, cl.x);
        const y0 = @max(y, cl.y);
        if (x1 <= x0 or y1 <= y0) return;
        rx = x0; ry = y0; rw = @intCast(x1 - x0); rh = @intCast(y1 - y0);
    }
    if (app.gpu) gpuRect(app, rx, ry, rw, rh, color) else fillRect(app.canvas, app.cw, rx, ry, rw, rh, color);
}

fn uiRoundRect(app: *App, x: u32, y: u32, w: u32, h: u32, r_in: u32, color: u32) void {
    if (w == 0 or h == 0) return;
    const rad = @min(r_in, @min(w / 2, h / 2));
    if (rad == 0) {
        uiRect(app, x, y, w, h, color);
        return;
    }
    uiRect(app, x, y + rad, w, h - 2 * rad, color);
    uiRect(app, x + rad, y, w - 2 * rad, rad, color);
    uiRect(app, x + rad, y + h - rad, w - 2 * rad, rad, color);
    const rf: f32 = @floatFromInt(rad);
    var row: u32 = 0;
    while (row < rad) : (row += 1) {
        const dy: f32 = rf - 0.5 - @as(f32, @floatFromInt(row));
        const dx: f32 = @sqrt(@max(0.0, rf * rf - dy * dy));
        const inset: u32 = @intFromFloat(@ceil(rf - dx));
        if (inset < rad) {
            uiRect(app, x + inset, y + row, w - 2 * inset, 1, color);
            uiRect(app, x + inset, y + h - 1 - row, w - 2 * inset, 1, color);
        }
    }
}

fn uiText(app: *App, x: u32, y: u32, text: []const u8, color: u32, scale: u32) void {
    if (app.pui_clip) |cl| {
        const lh: u32 = if (scale >= 2) 22 else 14;
        if (y < cl.y or y + lh > cl.y + cl.h) return;
        if (x >= cl.x + cl.w) return;
    }
    if (app.gpu) gpuText(app, x, y, text, color, scale) else drawText(app, x, y, text, color, scale);
}

fn uiStroke(app: *App, r: Rect, thick: u32, color: u32) void {
    const t = if (thick == 0) 1 else thick;
    uiRect(app, r.x, r.y, r.w, t, color);
    uiRect(app, r.x, r.y + r.h - t, r.w, t, color);
    uiRect(app, r.x, r.y, t, r.h, color);
    uiRect(app, r.x + r.w - t, r.y, t, r.h, color);
}

fn modalConfirmLabel(kind: ModalKind) []const u8 {
    return switch (kind) {
        .create => "创建",
        .config => "保存",
        .delete => "删除",
        else => "确定",
    };
}

fn fitTextPrefix(text: []const u8, maxw: u32, scale: u32) []const u8 {
    if (maxw == 0 or text.len == 0) return "";
    if (textWidth(text, scale) <= maxw) return text;
    var n = text.len;
    while (n > 0) : (n -= 1) {
        if (textWidth(text[0..n], scale) <= maxw) return text[0..n];
    }
    return "";
}

fn formatSize(buf: []u8, sz: u64) []const u8 {
    if (sz >= 1024 * 1024 * 1024) return std.fmt.bufPrint(buf, "{d}.{d}G", .{ sz / (1024 * 1024 * 1024), (sz / (1024 * 1024 * 1024 / 10)) % 10 }) catch "";
    if (sz >= 1024 * 1024) return std.fmt.bufPrint(buf, "{d}.{d}M", .{ sz / (1024 * 1024), (sz / (1024 * 1024 / 10)) % 10 }) catch "";
    if (sz >= 1024) return std.fmt.bufPrint(buf, "{d}.{d}K", .{ sz / 1024, (sz / 102) % 10 }) catch "";
    return std.fmt.bufPrint(buf, "{d}B", .{sz}) catch "";
}

fn modalTitle(app: *const App) []const u8 {
    return switch (app.modal) {
        .create => "新建虚拟机",
        .config => "配置虚拟机",
        .delete => "删除虚拟机",
        .network => "网络管理",
        .terminal => "终端 (xterm)",
        .files => "文件管理",
        .filepick => "选择 ISO 安装镜像",
        .prompt => app.prompt_title[0..app.prompt_title_len],
        .edit => "文本编辑器",
        .plugins => "插件管理",
        .plugin_ui => if (app.plugin_ui_title_len > 0) app.plugin_ui_title[0..app.plugin_ui_title_len] else "插件",
        else => "",
    };
}

fn drawOneField(app: *App, r: Rect, pad: u32, i: usize) void {
    const f = &app.modal_fields[i];
    const fr = modalFieldRect(app, i);
    const label_x = r.x + pad;
    const label_y = fr.y + 7;
    const label_max = if (fr.x > label_x + 8) fr.x - label_x - 8 else 0;
    uiText(app, label_x, label_y, fitTextPrefix(f.label, label_max, 2), 0xFFD7E0EE, 2);
    const focused = i == app.modal_focus;
    uiRect(app, fr.x, fr.y, fr.w, fr.h, if (focused) 0xFF111C2E else 0xFF0F1622);
    uiStroke(app, fr, 2, if (focused) 0xFF60A5FA else 0xFF334155);
    const val = fieldSlice(f);
    var show: [128]u8 = undefined;
    var shown: []const u8 = val;
    if (focused) {
        const n = @min(show.len, val.len);
        @memcpy(show[0..n], val[0..n]);
        shown = fitTextSuffix(show[0..n], fr.w - 36, 2);
    } else {
        shown = fitTextPrefix(val, fr.w - 24, 2);
    }
    uiText(app, fr.x + 10, fr.y + 9, shown, 0xFFFFFFFF, 2);
    if (focused) {
        const tw = textWidth(shown, 2);
        const cx = @min(fr.x + fr.w - 12, fr.x + 10 + tw + 2);
        uiRect(app, cx, fr.y + 9, 2, 18, 0xFF93C5FD);
    }
}

fn drawFieldLoop(app: *App, r: Rect, pad: u32) void {
    var fields: [6]usize = undefined;
    const n = modalVisibleFields(app, &fields);
    for (0..n) |k| drawOneField(app, r, pad, fields[k]);
}

fn fitTextSuffix(text: []const u8, maxw: u32, scale: u32) []const u8 {
    if (maxw == 0 or text.len == 0 or textWidth(text, scale) <= maxw) return text;
    var start: usize = 0;
    while (start < text.len) : (start += 1) {
        if (textWidth(text[start..], scale) <= maxw) return text[start..];
    }
    return text[text.len..];
}

fn netPrettify(line: []const u8, out: []u8) []const u8 {
    var pref: []const u8 = "";
    var rest: []const u8 = line;
    const maps = [_][2][]const u8{
        .{ "IF ", "网卡 " },
        .{ "GW ", "网关 " },
        .{ "BRIDGE ", "网桥 " },
        .{ "FORWARD ", "IP转发 " },
        .{ "LEASE ", "租约 " },
        .{ "NEIGH ", "邻居 " },
        .{ "ROUTE ", "路由 " },
        .{ "BT ", "蓝牙 " },
    };
    for (maps) |m| {
        if (std.mem.startsWith(u8, line, m[0])) {
            pref = m[1];
            rest = line[m[0].len..];
            break;
        }
    }
    var used: usize = 0;
    const pn = @min(out.len, pref.len);
    @memcpy(out[0..pn], pref[0..pn]);
    used = pn;
    for (rest) |ch| {
        if (ch == '\t') {
            if (used + 2 <= out.len) { out[used] = ' '; out[used + 1] = ' '; used += 2; }
        } else if (ch >= 32 or ch >= 0x80) {
            if (used < out.len) { out[used] = ch; used += 1; }
        }
    }
    return out[0..used];
}

fn netShowLine(line: []const u8, tab: u8) bool {
    return switch (tab) {
        0 => std.mem.startsWith(u8, line, "IF ") or std.mem.startsWith(u8, line, "GW ") or
            std.mem.startsWith(u8, line, "DNS ") or std.mem.startsWith(u8, line, "ROUTE ") or
            std.mem.startsWith(u8, line, "BT "),
        1 => std.mem.startsWith(u8, line, "BRIDGE ") or std.mem.startsWith(u8, line, "FORWARD ") or
            std.mem.startsWith(u8, line, "LEASE ") or std.mem.startsWith(u8, line, "NEIGH "),
        else => true,
    };
}

fn drawNetPanel(app: *App, panel: Rect, title: []const u8, tab: u8) void {
    uiRect(app, panel.x, panel.y, panel.w, panel.h, 0xFF0F1622);
    uiStroke(app, panel, 1, 0xFF334155);
    uiText(app, panel.x + 12, panel.y + 10, title, 0xFF93C5FD, 2);
    const step: u32 = 19;
    const max_lines: u32 = if (panel.h > 42) (panel.h - 40) / step else 0;
    var drawn: u32 = 0;
    var pb: [512]u8 = undefined;
    if (tab == 2 or tab == 3) {
        if (app.net_tab_len > 0) {
            var it = std.mem.splitScalar(u8, app.net_tab_buf[0..app.net_tab_len], '\n');
            while (it.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0) continue;
                if (drawn >= max_lines) break;
                const shown = netPrettify(line, &pb);
                uiText(app, panel.x + 14, panel.y + 38 + drawn * step, fitTextPrefix(shown, panel.w - 28, 1), 0xFFE5E7EB, 1);
                drawn += 1;
            }
        }
        if (drawn == 0) {
            if (tab == 2) {
                var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
                while (it.next()) |line| {
                    if (!std.mem.startsWith(u8, line, "IF ")) continue;
                    var tv: [32]u8 = undefined;
                    if (!std.mem.eql(u8, netLineVal(line, "type", &tv), "wifi")) continue;
                    if (drawn >= max_lines) break;
                    const shown = netPrettify(line, &pb);
                    uiText(app, panel.x + 14, panel.y + 38 + drawn * step, fitTextPrefix(shown, panel.w - 28, 1), 0xFFE5E7EB, 1);
                    drawn += 1;
                }
                if (drawn == 0) {
                    uiText(app, panel.x + 14, panel.y + 42, "未检测到无线接口（wlan0/wlan1）", 0xFF94A3B8, 1);
                } else {
                    uiText(app, panel.x + 14, panel.y + 38 + drawn * step, "点击「扫描」显示附近 SSID / 信号 / 加密方式", 0xFF94A3B8, 1);
                }
            } else {
                uiText(app, panel.x + 14, panel.y + 42, "点击「运行诊断」检测网关、外网、DNS、接口计数与监听端口", 0xFF94A3B8, 1);
            }
        }
        return;
    }
    var it = std.mem.splitScalar(u8, app.net_info[0..app.net_info_len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (!netShowLine(line, tab)) continue;
        if (drawn >= max_lines) break;
        const shown = netPrettify(line, &pb);
        uiText(app, panel.x + 14, panel.y + 38 + drawn * step, fitTextPrefix(shown, panel.w - 28, 1), 0xFFE5E7EB, 1);
        drawn += 1;
    }
    if (drawn == 0) {
        const msg = if (tab == 0) "未检测到主机网络信息" else "暂无虚拟网络信息（可使用下方字段配置并应用）";
        uiText(app, panel.x + 14, panel.y + 42, msg, 0xFF94A3B8, 1);
    }
}

fn drawNetworkLayer(app: *App, r: Rect, pad: u32) void {
    const tab_labels = [4][]const u8{ "主机网络", "虚拟网络", "Wi-Fi", "网络诊断" };
    for (0..4) |i| {
        const tr = netTabRect(app, i);
        const active = i == app.net_tab;
        uiRect(app, tr.x, tr.y, tr.w, tr.h, if (active) 0xFF1D4ED8 else 0xFF1E293B);
        uiStroke(app, tr, if (active) 2 else 1, if (active) 0xFF60A5FA else 0xFF334155);
        const lbl = tab_labels[i];
        const tw = textWidth(lbl, 2);
        uiText(app, tr.x + (if (tr.w > tw) (tr.w - tw) / 2 else 4), tr.y + (tr.h - 18) / 2, lbl, if (active) 0xFFFFFFFF else 0xFFCBD5E1, 2);
    }
    const ph: u32 = switch (app.net_tab) {
        0 => 240,
        1 => 150,
        2 => 380,
        else => if (r.h > 242) r.h - 242 else 200,
    };
    const panel = Rect{ .x = r.x + pad, .y = r.y + 102, .w = r.w - 2 * pad, .h = ph };
    const ptitle: []const u8 = switch (app.net_tab) {
        0 => "主机网络概览",
        1 => "虚拟网络 / 网桥 / DHCP / NAT",
        2 => "Wi-Fi 扫描与连接",
        else => "网络诊断结果",
    };
    drawNetPanel(app, panel, ptitle, app.net_tab);
    drawFieldLoop(app, r, pad);
    if (app.modal_error_len > 0) {
        uiText(app, r.x + pad, r.y + r.h - 92, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 1), 0xFFF87171, 1);
    } else {
        const hint: []const u8 = switch (app.net_tab) {
            0 => "IP 留空=DHCP；接口/网关/DNS 校验后立即生效并持久化，旧配置自动备份为 network.conf.bak",
            1 => "应用后重建网桥、重启 udhcpd、更新 NAT 并 reload VMM；NAT 出口: auto=默认路由，none=关闭",
            2 => "扫描约 2-5 秒；连接会写入 config/wpa_supplicant-<iface>.conf 并启动 wpa_supplicant + DHCP",
            else => "诊断包含网关/外网 ping、DNS 解析、接口收发计数与监听端口",
        };
        uiText(app, r.x + pad, r.y + r.h - 88, fitTextPrefix(hint, r.w - 2 * pad, 1), 0xFF94A3B8, 1);
    }
}

fn drawModalPageTabs(app: *App) void {
    const pages = modalPagesFor(app.modal);
    for (0..pages) |i| {
        const tr = modalTabRect(app, i);
        const active = i == app.modal_page;
        const hover = pointerInRect(tr, app.ptr_x, app.ptr_y);
        uiRect(app, tr.x, tr.y, tr.w, tr.h, if (active) 0xFF1D4ED8 else if (hover) 0xFF24324A else 0xFF1A2332);
        uiStroke(app, tr, if (active) 2 else 1, if (active) 0xFF60A5FA else 0xFF334155);
        const lbl = modalPageTitle(app.modal, @intCast(i));
        const tw = textWidth(lbl, 1);
        uiText(app, tr.x + (if (tr.w > tw) (tr.w - tw) / 2 else 4), tr.y + 9, lbl, if (active) 0xFFFFFFFF else 0xFF94A3B8, 1);
    }
}

fn drawModalHintPanel(app: *App, r: Rect, pad: u32) void {
    const panel = Rect{ .x = r.x + pad, .y = r.y + 316, .w = r.w - 2 * pad, .h = 126 };
    uiRect(app, panel.x, panel.y, panel.w, panel.h, 0xFF0F1622);
    uiStroke(app, panel, 1, 0xFF334155);
    uiRect(app, panel.x, panel.y, 4, panel.h, 0xFF3B82F6);
    uiText(app, panel.x + 14, panel.y + 8, "字段说明", 0xFF93C5FD, 1);
    const hint = modalFieldHint(app);
    var it = std.mem.splitScalar(u8, hint, '\n');
    var li: u32 = 0;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (li >= 5) break;
        uiText(app, panel.x + 14, panel.y + 28 + li * 18, fitTextPrefix(line, panel.w - 28, 1), 0xFFCBD5E1, 1);
        li += 1;
    }
    if (li == 0) uiText(app, panel.x + 14, panel.y + 32, "使用 Tab/↑↓ 切换字段，←/→ 切换分页", 0xFF64748B, 1);
}

fn drawModal(app: *App) void {
    if (app.modal == .none) return;
    const r = modalRect(app);
    const pad: u32 = 28;
    uiRect(app, r.x + 10, r.y + 10, r.w, r.h, 0xFF03050A);
    uiRect(app, r.x + 5, r.y + 5, r.w, r.h, 0xFF090D16);
    uiRect(app, r.x, r.y, r.w, r.h, 0xFF161D2A);
    uiStroke(app, r, 2, 0xFF4B6A9A);
    uiRect(app, r.x, r.y, r.w, 52, 0xFF1E2A40);
    uiRect(app, r.x, r.y, 6, 52, 0xFF3B82F6);
    uiRect(app, r.x, r.y + 52, r.w, 1, 0xFF334155);
    uiText(app, r.x + pad + 6, r.y + 16, modalTitle(app), 0xFFFFFFFF, 2);
    if (app.modal == .filepick) {
        uiText(app, r.x + r.w - 150, r.y + 20, "Esc 取消", 0xFF94A3B8, 1);
    } else if (app.modal == .plugin_ui) {
        uiText(app, r.x + r.w - 150, r.y + 20, "点击 X 关闭", 0xFF94A3B8, 1);
    } else if (app.modal != .terminal) {
        uiText(app, r.x + r.w - 150, r.y + 20, "Esc 关闭", 0xFF94A3B8, 1);
    } else {
        uiText(app, r.x + r.w - 170, r.y + 20, "PTY xterm-256color", 0xFF94A3B8, 1);
    }

    if (app.modal == .plugin_ui) {
        drawPluginUiModal(app, r, pad);
    } else if (app.modal == .network) {
        drawNetworkLayer(app, r, pad);
    } else if (app.modal == .terminal) {
        const sr = termScreenRect(app);
        const connected = app.term_fd >= 0;
        // status bar above the terminal screen
        const sb = Rect{ .x = r.x + pad, .y = r.y + 64, .w = r.w - 2 * pad, .h = 32 };
        uiRect(app, sb.x, sb.y, sb.w, sb.h, 0xFF0F172A);
        uiStroke(app, sb, 1, 0xFF2A3648);
        uiRect(app, sb.x, sb.y, 4, sb.h, if (connected) 0xFF22C55E else 0xFFEF4444);
        uiRect(app, sb.x + 14, sb.y + 12, 8, 8, if (connected) 0xFF22C55E else 0xFFEF4444);
        uiText(app, sb.x + 28, sb.y + 9, if (connected) "PTY 已连接" else "PTY 已退出", if (connected) 0xFF86EFAC else 0xFFFCA5A5, 2);
        const mid = "xterm-256color  ·  UTF-8 中文宽字符  ·  100×26";
        const mw = textWidth(mid, 1);
        if (sb.w > 200 + mw + 140) uiText(app, sb.x + (sb.w - mw) / 2, sb.y + 11, mid, 0xFF94A3B8, 1);
        const host_s = if (app.sys_hostname_len > 0) app.sys_hostname[0..@min(app.sys_hostname_len, 18)] else "zvmm";
        var rb: [64]u8 = undefined;
        const right = std.fmt.bufPrint(&rb, "本地 Shell @ {s}", .{host_s}) catch "本地 Shell";
        const rw = textWidth(right, 1);
        if (rw + 20 < sb.w) uiText(app, sb.x + sb.w - rw - 12, sb.y + 11, right, 0xFF94A3B8, 1);

        // terminal screen frame / shadow
        uiRect(app, sr.x - 8, sr.y - 8, sr.w + 16, sr.h + 16, 0xFF04060A);
        uiRect(app, sr.x - 4, sr.y - 4, sr.w + 8, sr.h + 8, 0xFF1A2332);
        uiStroke(app, .{ .x = sr.x - 4, .y = sr.y - 4, .w = sr.w + 8, .h = sr.h + 8 }, 1, 0xFF334155);
        uiRect(app, sr.x, sr.y, sr.w, sr.h, 0xFF0B1020);
        uiStroke(app, sr, 2, 0xFF3B5878);
        uiRect(app, sr.x, sr.y, sr.w, 2, 0xFF3B82F6);
        if (app.term_dirty or app.term_canvas.len == 0) {
            termRender(app);
            app.term_upload_dirty = true;
        }
        if (app.term_canvas.len > 0) {
            if (app.gpu) {
                if (app.term_gpu_tex <= 0) {
                    app.term_gpu_tex = c.zgpu_texture_create(@intCast(app.term_canvas_w), @intCast(app.term_canvas_h));
                }
                if (app.term_gpu_tex > 0) {
                    if (app.term_upload_dirty) {
                        c.zgpu_texture_upload_bgra(app.term_gpu_tex, @ptrCast(app.term_canvas.ptr), @intCast(app.term_canvas_w * 4), @intCast(app.term_canvas_w), @intCast(app.term_canvas_h));
                        app.term_upload_dirty = false;
                    }
                    c.zgpu_draw_texture_bgra(app.term_gpu_tex, @floatFromInt(sr.x), @floatFromInt(sr.y), @floatFromInt(sr.w), @floatFromInt(sr.h));
                }
            } else {
                var row: u32 = 0;
                const src: [*]const u8 = @ptrCast(app.term_canvas.ptr);
                while (row < app.term_canvas_h) : (row += 1) {
                    if (sr.y + row >= app.ch) break;
                    const dst_off = (@as(usize, sr.y + row) * @as(usize, app.cw) + @as(usize, sr.x)) * 4;
                    const src_off = @as(usize, row) * @as(usize, app.term_canvas_w) * 4;
                    const w = @min(app.term_canvas_w, if (sr.x < app.cw) app.cw - sr.x else 0);
                    if (w > 0) @memcpy(app.canvas[dst_off .. dst_off + @as(usize, w) * 4], src[src_off .. src_off + @as(usize, w) * 4]);
                }
            }
        }
        if (app.term_fd < 0) {
            uiText(app, sr.x + 20, sr.y + 20, "终端进程已结束，点击「重启终端」重新启动 shell", 0xFFFCA5A5, 2);
        }
        // bottom hint bar
        const hb = Rect{ .x = r.x + pad, .y = r.y + r.h - 92, .w = r.w - 2 * pad, .h = 26 };
        uiRect(app, hb.x, hb.y, hb.w, hb.h, 0xFF0F172A);
        uiStroke(app, hb, 1, 0xFF263244);
        uiRect(app, hb.x, hb.y, 3, hb.h, 0xFF22D3EE);
        const hint = "交互式 PTY Shell  ·  支持中文 UTF-8 宽字符  ·  方向键/Home/End/PgUp/PgDn  ·  Esc 关闭";
        uiText(app, hb.x + 12, hb.y + 7, fitTextPrefix(hint, hb.w - 24, 1), 0xFF94A3B8, 1);
    } else if (app.modal == .files or app.modal == .filepick) {
        const is_pick = app.modal == .filepick;
        const path_box = Rect{ .x = r.x + pad, .y = r.y + 64, .w = r.w - 2 * pad, .h = if (is_pick) @as(u32, 44) else 34 };
        uiRect(app, path_box.x, path_box.y, path_box.w, path_box.h, 0xFF0F1622);
        uiStroke(app, path_box, 1, 0xFF334155);
        if (is_pick) {
            uiRect(app, path_box.x, path_box.y, 5, path_box.h, 0xFF3B82F6);
            const badge = Rect{ .x = path_box.x + 14, .y = path_box.y + 10, .w = 88, .h = 24 };
            uiRect(app, badge.x, badge.y, badge.w, badge.h, 0xFF1E3A8A);
            const bl = "ISO 目录";
            const bwid = textWidth(bl, 1);
            uiText(app, badge.x + (if (badge.w > bwid) (badge.w - bwid) / 2 else 2), badge.y + 6, bl, 0xFFBFDBFE, 1);
            const cx0 = badge.x + badge.w + 14;
            const cw: u32 = if (path_box.x + path_box.w > cx0 + 12) path_box.x + path_box.w - cx0 - 12 else 0;
            uiText(app, cx0, path_box.y + 12, fitTextSuffix(app.file_cwd[0..app.file_cwd_len], cw, 2), 0xFFF1F5F9, 2);
            const hy = r.y + 116;
            uiText(app, r.x + pad + 2, hy, "仅显示目录与 .iso 镜像（范围 /mnt/appdata）", 0xFF94A3B8, 1);
            const hint = "Enter 进入/选择 · Backspace 上级 · Esc 取消";
            const hw = textWidth(hint, 1);
            if (r.x + r.w - pad > hw) uiText(app, r.x + r.w - pad - hw, hy, hint, 0xFF64748B, 1);
        } else {
            uiRect(app, path_box.x, path_box.y, 4, path_box.h, 0xFF3B82F6);
            var pbuf: [300]u8 = undefined;
            const fullp = std.fmt.bufPrint(&pbuf, "当前目录  {s}", .{app.file_cwd[0..app.file_cwd_len]}) catch "";
            const clip_w: u32 = if (app.clip_path_len > 0) 150 else 0;
            uiText(app, path_box.x + 12, path_box.y + 8, fitTextSuffix(fullp, path_box.w - 24 - clip_w, 2), 0xFFE5E7EB, 2);
            if (app.clip_path_len > 0) {
                const info = if (app.clip_is_cut) "已剪切" else "已复制";
                var cbuf: [64]u8 = undefined;
                const cs = std.fmt.bufPrint(&cbuf, "剪贴板: {s}", .{info}) catch info;
                const ctw = textWidth(cs, 1);
                if (path_box.w > ctw + 24) uiText(app, path_box.x + path_box.w - ctw - 12, path_box.y + 11, cs, 0xFF7DD3FC, 1);
            }
            const acts = fileActions();
            for (acts, 0..) |a, i| {
                const br = fileActionRect(app, i);
                const hover = pointerInRect(br, app.ptr_x, app.ptr_y);
                const base: u32 = switch (a) {
                    .delete => if (hover) 0xFFDC2626 else 0xFF7F1D1D,
                    .edit => if (hover) 0xFF2563EB else 0xFF1E3A8A,
                    .mkdir, .newfile => if (hover) 0xFF0F766E else 0xFF134E4A,
                    .copy, .cut, .paste => if (hover) 0xFF334155 else 0xFF1E293B,
                    .rename => if (hover) 0xFFB45309 else 0xFF78350F,
                    .usb => if (hover) 0xFF9333EA else 0xFF581C87,
                    .up2k => if (app.up2k_running) (if (hover) 0xFFB91C1C else 0xFF7F1D1D) else (if (hover) 0xFF16A34A else 0xFF166534),
                };
                uiRect(app, br.x, br.y, br.w, br.h, base);
                uiStroke(app, br, 1, if (hover) 0xFFE2E8F0 else 0xFF64748B);
                const flabel = fileActionLabelFor(app, a);
                const tw = textWidth(flabel, 1);
                uiText(app, br.x + (if (br.w > tw) (br.w - tw) / 2 else 4), br.y + 8, fitTextPrefix(flabel, br.w - 8, 1), 0xFFFFFFFF, 1);
            }
        }
        const lr = fileListRect(app);
        uiRect(app, lr.x, lr.y, lr.w, lr.h, 0xFF0C111B);
        uiStroke(app, lr, 1, 0xFF334155);
        const visible = fileVisibleRows(app);
        const row_h: u32 = 28;
        if (app.file_count == 0) {
            const bx = lr.x + lr.w / 2;
            const by = lr.y + lr.h / 2;
            uiStroke(app, .{ .x = bx -| 34, .y = by -| 58, .w = 68, .h = 46 }, 2, 0xFF475569);
            uiRect(app, bx -| 20, by -| 42, 40, 3, 0xFF64748B);
            const empty_title = if (is_pick) "此目录没有 .iso 文件" else "目录为空";
            const tw = textWidth(empty_title, 2);
            uiText(app, bx -| tw / 2, by + 8, empty_title, 0xFFCBD5E1, 2);
            const sub = if (is_pick) "请将 ISO 镜像放到 /mnt/appdata，或点击「上级」返回" else "可用上方工具栏新建文件/文件夹";
            const swid = textWidth(sub, 1);
            if (swid < lr.w) uiText(app, bx - swid / 2, by + 34, sub, 0xFF64748B, 1);
        }
        var vi: usize = 0;
        while (vi < visible and app.file_scroll + vi < app.file_count) : (vi += 1) {
            const idx = app.file_scroll + vi;
            const e = &app.file_entries[idx];
            const ry = lr.y + @as(u32, @intCast(vi)) * row_h;
            const rr = Rect{ .x = lr.x + 2, .y = ry + 1, .w = lr.w - 4, .h = row_h - 2 };
            const selected = idx == app.file_sel;
            const hovered = pointerInRect(rr, app.ptr_x, app.ptr_y);
            if (selected) {
                uiRect(app, rr.x, rr.y, rr.w, rr.h, 0xFF1B3554);
                uiRect(app, rr.x, rr.y, 4, rr.h, 0xFF60A5FA);
            } else if (hovered) {
                uiRect(app, rr.x, rr.y, rr.w, rr.h, 0xFF141F31);
                uiRect(app, rr.x, rr.y, 3, rr.h, 0xFF334155);
            }
            const badge = Rect{ .x = lr.x + 14, .y = ry + 5, .w = 38, .h = 18 };
            const bcol: u32 = if (e.is_dir) 0xFF1D4ED8 else 0xFF7C2D12;
            const btxt: []const u8 = if (e.is_dir) "DIR" else if (is_pick) "ISO" else "FILE";
            uiRect(app, badge.x, badge.y, badge.w, badge.h, bcol);
            const btw = textWidth(btxt, 1);
            uiText(app, badge.x + (if (badge.w > btw) (badge.w - btw) / 2 else 2), badge.y + 3, btxt, 0xFFFFFFFF, 1);
            var name_buf: [200]u8 = undefined;
            const ns = std.fmt.bufPrint(&name_buf, "{s}{s}", .{ e.name[0..e.name_len], if (e.is_dir) "/" else "" }) catch "";
            const maxw = lr.w - 72 - 120;
            uiText(app, lr.x + 64, ry + 4, fitTextPrefix(ns, maxw, 2), if (e.is_dir) 0xFFDBEAFE else 0xFFE5E7EB, 2);
            if (e.is_dir) {
                const dtxt = "目录";
                const dtw = textWidth(dtxt, 1);
                if (dtw < lr.w - 80) uiText(app, lr.x + lr.w - dtw - 16, ry + 9, dtxt, 0xFF64748B, 1);
            } else {
                var szbuf: [32]u8 = undefined;
                const ssz = formatSize(&szbuf, e.size);
                const tw = textWidth(ssz, 1);
                if (tw < lr.w - 80) uiText(app, lr.x + lr.w - tw - 16, ry + 9, ssz, 0xFF94A3B8, 1);
            }
        }
        if (app.file_count > visible and lr.h > 20) {
            const track_x = lr.x + lr.w - 8;
            const track_y = lr.y + 4;
            const track_h = lr.h - 8;
            uiRect(app, track_x, track_y, 4, track_h, 0xFF1E293B);
            const thumb_h = @max(@as(u32, 18), (track_h * @as(u32, @intCast(visible))) / @as(u32, @intCast(app.file_count)));
            const max_scroll: u32 = @intCast(app.file_count - visible);
            const off: u32 = if (max_scroll > 0) (@as(u32, @intCast(app.file_scroll)) * (track_h - thumb_h)) / max_scroll else 0;
            uiRect(app, track_x, track_y + off, 4, thumb_h, 0xFF60A5FA);
        }
        var fbuf: [256]u8 = undefined;
        var fpath: []const u8 = "";
        if (app.file_count > 0 and app.file_sel < app.file_count) fpath = fileEntryFullPath(app, app.file_sel, &fbuf);
        if (is_pick) {
            const fbar = Rect{ .x = r.x + pad, .y = r.y + r.h - 118, .w = r.w - 2 * pad, .h = 28 };
            uiRect(app, fbar.x, fbar.y, fbar.w, fbar.h, 0xFF0F1622);
            uiStroke(app, fbar, 1, 0xFF334155);
            uiRect(app, fbar.x, fbar.y, 3, fbar.h, if (fpath.len > 0 and !app.file_entries[app.file_sel].is_dir) 0xFF22C55E else 0xFF64748B);
            const label = if (fpath.len == 0) "未选择" else if (app.file_entries[app.file_sel].is_dir) "已选目录" else "已选 ISO";
            uiRect(app, fbar.x + 10, fbar.y + 5, 66, 18, 0xFF1E293B);
            const ltw = textWidth(label, 1);
            uiText(app, fbar.x + 10 + (if (66 > ltw) (66 - ltw) / 2 else 2), fbar.y + 8, label, 0xFFCBD5E1, 1);
            const showp = if (fpath.len > 0) fpath else app.file_cwd[0..app.file_cwd_len];
            uiText(app, fbar.x + 88, fbar.y + 8, fitTextSuffix(showp, fbar.w - 102, 1), 0xFFE5E7EB, 1);
            if (app.modal_error_len > 0) {
                uiText(app, r.x + pad, r.y + r.h - 82, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 1), 0xFFF87171, 1);
            }
        } else {
            uiText(app, r.x + pad, r.y + r.h - 122, fitTextSuffix(fpath, r.w - 2 * pad, 1), 0xFF94A3B8, 1);
            if (app.modal_error_len > 0) {
                uiText(app, r.x + pad, r.y + r.h - 102, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 1), 0xFFF87171, 1);
            } else if (app.file_count > 0 and app.file_sel < app.file_count and !app.file_entries[app.file_sel].is_dir) {
                var pbuf2: [512]u8 = undefined;
                if (fpath.len > 0 and fpath.len < 299) {
                    var pathz: [300]u8 = undefined;
                    @memcpy(pathz[0..fpath.len], fpath);
                    pathz[fpath.len] = 0;
                    _ = c.zvmm_file_preview(@ptrCast(&pathz), @ptrCast(&pbuf2), pbuf2.len);
                    const plen = strlenC(&pbuf2);
                    var pit = std.mem.splitScalar(u8, pbuf2[0..plen], '\n');
                    var pi: usize = 0;
                    while (pit.next()) |pl| : (pi += 1) {
                        if (pi >= 1) break;
                        if (pl.len > 0) uiText(app, r.x + pad, r.y + r.h - 102, fitTextPrefix(pl, r.w - 2 * pad, 1), 0xFFA7F3D0, 1);
                    }
                }
            }
        }
    } else if (app.modal == .plugins) {
        drawPluginsModal(app, r, pad);
    } else if (app.modal == .edit) {
        const ar = editAreaRect(app);
        uiRect(app, ar.x, ar.y, ar.w, ar.h, 0xFF0B1020);
        uiStroke(app, ar, 2, 0xFF334155);
        uiText(app, r.x + pad, r.y + r.h - 116, app.edit_path[0..app.edit_path_len], 0xFF94A3B8, 1);
        const line_h: u32 = 22;
        const max_lines: usize = @max(1, ar.h / line_h);
        // current cursor line
        var cur_line: usize = 0;
        var p: usize = 0;
        while (p < app.edit_cursor) : (p += 1) {
            if (app.edit_buf[p] == '\n') cur_line += 1;
        }
        if (cur_line < app.edit_scroll) app.edit_scroll = cur_line;
        if (cur_line >= app.edit_scroll + max_lines) app.edit_scroll = cur_line - max_lines + 1;
        var line_no: usize = 0;
        var pos: usize = 0;
        while (pos <= app.edit_len) {
            const end = blk: {
                var q = pos;
                while (q < app.edit_len and app.edit_buf[q] != '\n') q += 1;
                break :blk q;
            };
            if (line_no >= app.edit_scroll and line_no < app.edit_scroll + max_lines) {
                const vy = ar.y + 8 + @as(u32, @intCast(line_no - app.edit_scroll)) * line_h;
                if (line_no == cur_line) {
                    uiRect(app, ar.x + 4, vy - 2, ar.w - 8, line_h, 0xFF172033);
                    uiRect(app, ar.x + 4, vy - 2, 3, line_h, 0xFF60A5FA);
                }
                var lnbuf: [24]u8 = undefined;
                const lns = std.fmt.bufPrint(&lnbuf, "{d: >3}", .{line_no + 1}) catch "";
                uiText(app, ar.x + 10, vy + 2, lns, 0xFF64748B, 1);
                const line = app.edit_buf[pos..end];
                const text_x = ar.x + 48;
                const maxw = ar.w - 64;
                uiText(app, text_x, vy, fitTextPrefix(line, maxw, 2), 0xFFE5E7EB, 2);
                if (line_no == cur_line) {
                    const col = app.edit_cursor - pos;
                    const prefix = fitTextPrefix(line[0..@min(col, line.len)], maxw, 2);
                    const tw = textWidth(prefix, 2);
                    const cx = @min(ar.x + ar.w - 10, text_x + tw + 1);
                    uiRect(app, cx, vy, 2, 18, 0xFF93C5FD);
                }
            }
            line_no += 1;
            if (end >= app.edit_len) break;
            pos = end + 1;
        }
        if (app.modal_error_len > 0) {
            uiText(app, r.x + pad, r.y + r.h - 92, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 1), 0xFFF87171, 1);
        } else {
            const dirty = if (app.edit_dirty) " *未保存" else "";
            var sbuf: [128]u8 = undefined;
            const ss = std.fmt.bufPrint(&sbuf, "行 {d} · 字节 {d}{s} · Ctrl+S 保存 · 方向键/Home/End/PgUp/PgDn · Esc 返回", .{ cur_line + 1, app.edit_len, dirty }) catch "";
            uiText(app, r.x + pad, r.y + r.h - 92, fitTextPrefix(ss, r.w - 2 * pad, 1), if (app.edit_dirty) 0xFFFDE047 else 0xFF94A3B8, 1);
        }
    } else if (app.modal == .prompt) {
        drawFieldLoop(app, r, pad);
        if (app.modal_error_len > 0) {
            uiText(app, r.x + pad, r.y + r.h - 100, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 2), 0xFFF87171, 2);
        } else {
            uiText(app, r.x + pad, r.y + r.h - 96, "Enter 确认，Esc 取消；名称不能包含 /", 0xFF94A3B8, 1);
        }
    } else {
        if (app.modal == .delete) {
            uiText(app, r.x + pad, r.y + 66, "此操作将删除虚拟机配置、磁盘与 seed，且不可恢复。", 0xFFFCA5A5, 2);
            uiText(app, r.x + pad, r.y + 96, "请输入大写 DELETE 以确认：", 0xFFCBD5E1, 2);
        }
        if (app.modal == .create or app.modal == .config) {
            drawModalPageTabs(app);
        }
        drawFieldLoop(app, r, pad);
        if ((app.modal == .create or app.modal == .config) and app.modal_error_len == 0) {
            drawModalHintPanel(app, r, pad);
        }
        if (app.modal_error_len > 0) {
            uiText(app, r.x + pad, r.y + r.h - 104, fitTextPrefix(app.modal_error[0..app.modal_error_len], r.w - 2 * pad, 1), 0xFFF87171, 1);
        } else if (app.modal == .delete) {
            uiText(app, r.x + pad, r.y + r.h - 104, "按 Tab 切换，Enter 确认，Esc 取消", 0xFF94A3B8, 1);
        } else if (app.modal == .create or app.modal == .config) {
            uiText(app, r.x + pad, r.y + r.h - 100, "←/→ 切换分页 · Tab/↑↓ 切换字段 · 点击 ISO 字段或「选择镜像」选 ISO · Enter 确认 · Esc 取消", 0xFF94A3B8, 1);
        }
    }

    const btn_count = modalButtonCount(app.modal);
    const delete_ready = app.modal != .delete or std.mem.eql(u8, std.mem.trim(u8, fieldSlice(&app.modal_fields[0]), " \t"), "DELETE");
    const picker_ready = app.modal == .filepick and app.file_count > 0 and app.file_sel < app.file_count and !app.file_entries[app.file_sel].is_dir;
    for (0..btn_count) |bi| {
        const br = modalButtonRect(app, bi);
        const lbl = if (app.modal == .network) networkButtonLabel(app, bi) else modalButtonLabel(app.modal, bi);
        const pick_disabled = app.modal == .filepick and bi == 1 and !picker_ready;
        const is_primary = if (app.modal == .filepick) bi == 1 else if (app.modal == .network) bi == networkPrimaryButton(app) else bi == 0;
        const is_danger = app.modal == .delete and bi == 0;
        const hover = pointerInRect(br, app.ptr_x, app.ptr_y);
        const term_btn = app.modal == .terminal;
        const fill: u32 = if (is_danger) blk: {
            if (!delete_ready) break :blk 0xFF3F1D1D;
            break :blk if (hover) 0xFFDC2626 else 0xFF991B1B;
        } else if (term_btn) switch (bi) {
            0 => if (hover) 0xFF0891B2 else 0xFF0E7490,
            1 => if (hover) 0xFF16A34A else 0xFF15803D,
            else => if (hover) 0xFFB91C1C else 0xFF7F1D1D,
        } else if (pick_disabled) 0xFF1A2332 else if (is_primary) (if (hover) 0xFF2563EB else 0xFF1D4ED8) else (if (hover) 0xFF334155 else 0xFF1E293B);
        const border: u32 = if (is_danger) 0xFFF87171 else if (term_btn) switch (bi) {
            0 => 0xFF22D3EE,
            1 => 0xFF4ADE80,
            else => 0xFFF87171,
        } else if (pick_disabled) 0xFF475569 else if (is_primary) 0xFF60A5FA else 0xFF94A3B8;
        uiRect(app, br.x + 3, br.y + 4, br.w, br.h, 0xFF05070B);
        uiRect(app, br.x, br.y, br.w, br.h, fill);
        uiStroke(app, br, 2, border);
        const tw = textWidth(lbl, 2);
        uiText(app, br.x + (if (br.w > tw) (br.w - tw) / 2 else 4), br.y + (br.h - 18) / 2, lbl, if (pick_disabled) 0xFF64748B else 0xFFFFFFFF, 2);
    }
}

fn modalFieldAt(app: *const App, x: i32, y: i32) ?usize {
    var fields: [6]usize = undefined;
    const n = modalVisibleFields(app, &fields);
    for (0..n) |k| {
        const i = fields[k];
        if (pointerInRect(modalFieldRect(app, i), x, y)) return i;
    }
    return null;
}

fn keyToChar(code: u16, shift: bool) ?u8 {
    const base: u8 = switch (code) {
        c.KEY_A => 'a', c.KEY_B => 'b', c.KEY_C => 'c', c.KEY_D => 'd', c.KEY_E => 'e',
        c.KEY_F => 'f', c.KEY_G => 'g', c.KEY_H => 'h', c.KEY_I => 'i', c.KEY_J => 'j',
        c.KEY_K => 'k', c.KEY_L => 'l', c.KEY_M => 'm', c.KEY_N => 'n', c.KEY_O => 'o',
        c.KEY_P => 'p', c.KEY_Q => 'q', c.KEY_R => 'r', c.KEY_S => 's', c.KEY_T => 't',
        c.KEY_U => 'u', c.KEY_V => 'v', c.KEY_W => 'w', c.KEY_X => 'x', c.KEY_Y => 'y',
        c.KEY_Z => 'z',
        c.KEY_1 => if (shift) '!' else '1', c.KEY_2 => if (shift) '@' else '2',
        c.KEY_3 => if (shift) '#' else '3', c.KEY_4 => if (shift) '$' else '4',
        c.KEY_5 => if (shift) '%' else '5', c.KEY_6 => if (shift) '^' else '6',
        c.KEY_7 => if (shift) '&' else '7', c.KEY_8 => if (shift) '*' else '8',
        c.KEY_9 => if (shift) '(' else '9', c.KEY_0 => if (shift) ')' else '0',
        c.KEY_KP1 => '1', c.KEY_KP2 => '2', c.KEY_KP3 => '3', c.KEY_KP4 => '4',
        c.KEY_KP5 => '5', c.KEY_KP6 => '6', c.KEY_KP7 => '7', c.KEY_KP8 => '8',
        c.KEY_KP9 => '9', c.KEY_KP0 => '0', c.KEY_KPDOT => '.', c.KEY_KPCOMMA => ',',
        c.KEY_KPSLASH => '/', c.KEY_KPASTERISK => '*', c.KEY_KPMINUS => '-',
        c.KEY_KPPLUS => '+', c.KEY_KPEQUAL => '=',
        c.KEY_SPACE => ' ', c.KEY_DOT => if (shift) '>' else '.', c.KEY_SLASH => if (shift) '?' else '/',
        c.KEY_MINUS => if (shift) '_' else '-', c.KEY_EQUAL => if (shift) '+' else '=',
        c.KEY_SEMICOLON => if (shift) ':' else ';', c.KEY_APOSTROPHE => if (shift) '"' else '\'',
        c.KEY_COMMA => if (shift) '<' else ',', c.KEY_GRAVE => if (shift) '~' else '`',
        c.KEY_LEFTBRACE => if (shift) '{' else '[', c.KEY_RIGHTBRACE => if (shift) '}' else ']',
        c.KEY_BACKSLASH => if (shift) '|' else '\\',
        else => 0,
    };
    if (base == 0) return null;
    if (shift and base >= 'a' and base <= 'z') return base - 32;
    return base;
}

fn fileMoveSelection(app: *App, delta: i32) void {
    if (app.file_count == 0) return;
    var idx: i32 = @intCast(app.file_sel);
    idx += delta;
    if (idx < 0) idx = 0;
    if (idx >= @as(i32, @intCast(app.file_count))) idx = @intCast(app.file_count - 1);
    app.file_sel = @intCast(idx);
    const visible = fileVisibleRows(app);
    if (app.file_sel < app.file_scroll) app.file_scroll = app.file_sel;
    if (app.file_sel >= app.file_scroll + visible) app.file_scroll = app.file_sel - visible + 1;
}

fn modalKeyEvent(app: *App, key: u32, value: i32) bool {
    if (app.modal == .none) return false;
    if (key == c.KEY_LEFTSHIFT or key == c.KEY_RIGHTSHIFT) {
        app.shift_down = value == 1;
        return true;
    }
    if (key == c.KEY_LEFTCTRL or key == c.KEY_RIGHTCTRL) {
        app.ctrl_down = value == 1;
        return true;
    }
    if (value != 1) return true;

    if (app.modal == .plugin_ui) {
        return pluginUiKeyEvent(app, key);
    }

    if (app.modal == .plugins) {
        if (key == c.KEY_ESC) {
            closeModal(app);
        } else if (key == c.KEY_F5 or key == c.KEY_R) {
            pluginReload(app);
        }
        return true;
    }

    if (app.modal == .terminal) {
        var seq: [16]u8 = undefined;
        const out: ?[]const u8 = blk: {
            if (app.ctrl_down and key >= c.KEY_A and key <= c.KEY_Z) {
                seq[0] = @intCast(key - c.KEY_A + 1);
                break :blk seq[0..1];
            }
            if (key == c.KEY_ESC) break :blk "\x1b";
            if (key == c.KEY_ENTER or key == c.KEY_KPENTER) break :blk "\r";
            if (key == c.KEY_BACKSPACE) break :blk "\x7f";
            if (key == c.KEY_TAB) break :blk if (app.shift_down) "\x1b[Z" else "\t";
            if (key == c.KEY_UP) break :blk "\x1b[A";
            if (key == c.KEY_DOWN) break :blk "\x1b[B";
            if (key == c.KEY_RIGHT) break :blk "\x1b[C";
            if (key == c.KEY_LEFT) break :blk "\x1b[D";
            if (key == c.KEY_HOME) break :blk "\x1b[H";
            if (key == c.KEY_END) break :blk "\x1b[F";
            if (key == c.KEY_PAGEUP) break :blk "\x1b[5~";
            if (key == c.KEY_PAGEDOWN) break :blk "\x1b[6~";
            if (key == c.KEY_DELETE) break :blk "\x1b[3~";
            if (key == c.KEY_INSERT) break :blk "\x1b[2~";
            if (key >= c.KEY_F1 and key <= c.KEY_F10) {
                if (key <= c.KEY_F4) {
                    seq[0] = 0x1b;
                    seq[1] = 'O';
                    seq[2] = @intCast('P' + (key - c.KEY_F1));
                    break :blk seq[0..3];
                }
                const fn_num = key - c.KEY_F1 + 1;
                const s = std.fmt.bufPrint(&seq, "\x1b[{d}~", .{if (fn_num <= 5) 15 + (fn_num - 5) else 17 + (fn_num - 6)}) catch "";
                break :blk s;
            }
            if (key == c.KEY_F11) break :blk "\x1b[23~";
            if (key == c.KEY_F12) break :blk "\x1b[24~";
            if (keyToChar(@intCast(key), app.shift_down)) |ch| {
                seq[0] = ch;
                break :blk seq[0..1];
            }
            break :blk null;
        };
        if (out) |data| terminalSend(app, data);
        return true;
    }
    if (app.modal == .files or app.modal == .filepick) {
        if (key == c.KEY_ESC) {
            if (app.modal == .filepick) cancelFilePicker(app) else closeModal(app);
        } else if (key == c.KEY_UP) {
            fileMoveSelection(app, -1);
        } else if (key == c.KEY_DOWN) {
            fileMoveSelection(app, 1);
        } else if (key == c.KEY_PAGEUP) {
            fileMoveSelection(app, -@as(i32, @intCast(fileVisibleRows(app))));
        } else if (key == c.KEY_PAGEDOWN) {
            fileMoveSelection(app, @intCast(fileVisibleRows(app)));
        } else if (key == c.KEY_HOME) {
            if (app.file_count > 0) fileMoveSelection(app, -@as(i32, @intCast(app.file_count)));
        } else if (key == c.KEY_END) {
            if (app.file_count > 0) fileMoveSelection(app, @intCast(app.file_count));
        } else if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
            fileActivate(app);
        } else if (key == c.KEY_BACKSPACE or key == c.KEY_LEFT) {
            fileParent(app);
        } else if (app.modal == .files) {
            if (key == c.KEY_DELETE) {
                fileDeleteSelected(app);
            } else if (key == c.KEY_F2) {
                openRenamePrompt(app);
            } else if (app.ctrl_down and key == c.KEY_C) {
                fileCopySelected(app, false);
            } else if (app.ctrl_down and key == c.KEY_X) {
                fileCopySelected(app, true);
            } else if (app.ctrl_down and key == c.KEY_V) {
                filePaste(app);
            } else if (app.ctrl_down and key == c.KEY_N) {
                if (app.shift_down) openPrompt(app, .mkdir, "新建文件夹", "", "") else openPrompt(app, .newfile, "新建文件", "", "");
            }
        }
        return true;
    }
    if (app.modal == .prompt) {
        if (key == c.KEY_ESC) {
            app.modal = .files;
            app.modal_field_count = 0;
            app.modal_error_len = 0;
            reloadFileDir(app);
        } else if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
            confirmPrompt(app);
        } else if (key == c.KEY_BACKSPACE) {
            if (app.modal_field_count > 0) {
                const f = &app.modal_fields[0];
                if (f.len > 0) f.len -= 1;
            }
        } else if (keyToChar(@intCast(key), app.shift_down)) |ch| {
            if (app.modal_field_count > 0) {
                const f = &app.modal_fields[0];
                if (f.len < f.value.len) { f.value[f.len] = ch; f.len += 1; }
            }
        }
        return true;
    }
    if (app.modal == .edit) {
        if (key == c.KEY_ESC) {
            closeEditor(app);
        } else if (app.ctrl_down and key == c.KEY_S) {
            editorSave(app);
        } else if (key == c.KEY_BACKSPACE) {
            editBackspace(app);
        } else if (key == c.KEY_DELETE) {
            editDelete(app);
        } else if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
            editInsert(app, "\n");
        } else if (key == c.KEY_TAB) {
            editInsert(app, "    ");
        } else if (key == c.KEY_LEFT) {
            if (app.edit_cursor > 0) app.edit_cursor -= 1;
        } else if (key == c.KEY_RIGHT) {
            if (app.edit_cursor < app.edit_len) app.edit_cursor += 1;
        } else if (key == c.KEY_UP) {
            editMoveVertical(app, -1);
        } else if (key == c.KEY_DOWN) {
            editMoveVertical(app, 1);
        } else if (key == c.KEY_HOME) {
            app.edit_cursor = editLineStart(app, app.edit_cursor);
        } else if (key == c.KEY_END) {
            app.edit_cursor = editLineEnd(app, app.edit_cursor);
        } else if (key == c.KEY_PAGEUP) {
            var k: usize = 0;
            while (k < 20) : (k += 1) editMoveVertical(app, -1);
        } else if (key == c.KEY_PAGEDOWN) {
            var k: usize = 0;
            while (k < 20) : (k += 1) editMoveVertical(app, 1);
        } else if (keyToChar(@intCast(key), app.shift_down)) |ch| {
            var b = [1]u8{ch};
            editInsert(app, b[0..1]);
        }
        return true;
    }
    if (app.modal == .network) {
        if (key == c.KEY_ESC) {
            closeModal(app);
        } else if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
            switch (app.net_tab) {
                0 => applyHostNetwork(app),
                1 => applyVirtualNetwork(app),
                2 => wifiConnect(app),
                else => runNetworkDiag(app),
            }
        } else if (key == c.KEY_TAB or key == c.KEY_DOWN) {
            if (app.modal_field_count > 0) app.modal_focus = (app.modal_focus + 1) % app.modal_field_count;
        } else if (key == c.KEY_UP) {
            if (app.modal_field_count > 0) app.modal_focus = (app.modal_focus + app.modal_field_count - 1) % app.modal_field_count;
        } else if (key == c.KEY_BACKSPACE) {
            if (app.modal_field_count > 0) {
                const f = &app.modal_fields[app.modal_focus];
                if (f.len > 0) f.len -= 1;
            }
        } else if (keyToChar(@intCast(key), app.shift_down)) |ch| {
            if (app.modal_field_count > 0) {
                const f = &app.modal_fields[app.modal_focus];
                if (f.len < f.value.len) { f.value[f.len] = ch; f.len += 1; }
            }
        }
        return true;
    }

    if (app.modal == .create or app.modal == .config) {
        if (key == c.KEY_LEFT or key == c.KEY_PAGEUP) {
            modalSwitchPage(app, -1);
            return true;
        }
        if (key == c.KEY_RIGHT or key == c.KEY_PAGEDOWN) {
            modalSwitchPage(app, 1);
            return true;
        }
    }
    if (key == c.KEY_ESC) {
        closeModal(app);
        return true;
    }
    if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
        modalConfirm(app);
        return true;
    }
    if (key == c.KEY_TAB or key == c.KEY_DOWN) {
        if (app.modal == .create or app.modal == .config) modalCycleFocus(app, 1)
        else if (app.modal_field_count > 0) app.modal_focus = (app.modal_focus + 1) % app.modal_field_count;
        return true;
    }
    if (key == c.KEY_UP) {
        if (app.modal == .create or app.modal == .config) modalCycleFocus(app, -1)
        else if (app.modal_field_count > 0) app.modal_focus = (app.modal_focus + app.modal_field_count - 1) % app.modal_field_count;
        return true;
    }
    if (key == c.KEY_BACKSPACE) {
        if (app.modal_field_count > 0) {
            const f = &app.modal_fields[app.modal_focus];
            if (f.len > 0) f.len -= 1;
        }
        return true;
    }
    if (keyToChar(@intCast(key), app.shift_down)) |ch| {
        if (app.modal_field_count > 0) {
            const f = &app.modal_fields[app.modal_focus];
            if (f.len < f.value.len) {
                f.value[f.len] = ch;
                f.len += 1;
            }
        }
    }
    return true;
}

fn slotAt(app: *const App, x: i32, y: i32) ?usize {
    for (0..GRID_SLOTS) |i| {
        if (pointerInRect(gridTileRect(app, i), x, y)) return i;
    }
    return null;
}

// ---------- plugin UI runtime (declarative widget tree over NDJSON) ----------

fn puiGetStr(o: std.json.ObjectMap, key: []const u8) []const u8 {
    if (o.get(key)) |v| {
        return switch (v) {
            .string => |s| s,
            else => "",
        };
    }
    return "";
}

fn puiGetU32(o: std.json.ObjectMap, key: []const u8, def: u32) u32 {
    if (o.get(key)) |v| {
        return switch (v) {
            .integer => |i| if (i < 0) 0 else @intCast(i),
            .float => |f| if (f < 0) 0 else @intFromFloat(f),
            else => def,
        };
    }
    return def;
}

fn puiGetBool(o: std.json.ObjectMap, key: []const u8, def: bool) bool {
    if (o.get(key)) |v| {
        return switch (v) {
            .bool => |b| b,
            .integer => |i| i != 0,
            else => def,
        };
    }
    return def;
}

fn puiGetF32(o: std.json.ObjectMap, key: []const u8, def: f32) f32 {
    if (o.get(key)) |v| {
        return switch (v) {
            .float => |f| @floatCast(f),
            .integer => |i| @floatFromInt(i),
            else => def,
        };
    }
    return def;
}

fn puiNodeObj(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn puiWriteEsc(buf: []u8, n: *usize, s: []const u8) void {
    for (s) |ch| {
        var part: []const u8 = &[_]u8{ch};
        var tmp: [8]u8 = undefined;
        switch (ch) {
            '"' => part = "\\\"",
            '\\' => part = "\\\\",
            '\n' => part = "\\n",
            '\r' => part = "\\r",
            '\t' => part = "\\t",
            else => {
                if (ch < 0x20) {
                    tmp[0] = '\\';
                    tmp[1] = 'u';
                    tmp[2] = '0';
                    tmp[3] = '0';
                    const hex = "0123456789abcdef";
                    tmp[4] = hex[(ch >> 4) & 0xf];
                    tmp[5] = hex[ch & 0xf];
                    part = tmp[0..6];
                }
            },
        }
        if (n.* + part.len < buf.len) {
            @memcpy(buf[n.* .. n.* + part.len], part);
            n.* += part.len;
        }
    }
}

fn puiWriteRaw(app: *App, data: []const u8) bool {
    if (app.plugin_ui_in_fd < 0) return false;
    var off: usize = 0;
    while (off < data.len) {
        const w = c.write(app.plugin_ui_in_fd, data.ptr + off, data.len - off);
        if (w <= 0) return false;
        off += @intCast(w);
    }
    return true;
}

fn puiSendEvent(app: *App, target: []const u8, event: []const u8, value_str: ?[]const u8, value_bool: ?bool) void {
    var line: [1024]u8 = undefined;
    var n: usize = 0;
    const prefix = "{\"type\":\"event\",\"target\":\"";
    if (prefix.len < line.len) { @memcpy(line[0..prefix.len], prefix); n = prefix.len; }
    puiWriteEsc(&line, &n, target);
    const mid = "\",\"event\":\"";
    if (n + mid.len < line.len) { @memcpy(line[n .. n + mid.len], mid); n += mid.len; }
    puiWriteEsc(&line, &n, event);
    const vp = "\",\"value\":";
    if (n + vp.len < line.len) { @memcpy(line[n .. n + vp.len], vp); n += vp.len; }
    if (value_bool) |b| {
        const bs = if (b) "true" else "false";
        if (n + bs.len < line.len) { @memcpy(line[n .. n + bs.len], bs); n += bs.len; }
    } else if (value_str) |vs| {
        if (n + 1 < line.len) { line[n] = '"'; n += 1; }
        puiWriteEsc(&line, &n, vs);
        if (n + 1 < line.len) { line[n] = '"'; n += 1; }
    } else {
        if (n + 4 < line.len) { @memcpy(line[n .. n + 4], "null"); n += 4; }
    }
    if (n + 3 <= line.len) { line[n] = '}'; line[n + 1] = '\n'; n += 2; }
    _ = puiWriteRaw(app, line[0..n]);
}

fn pluginUiClose(app: *App) void {
    if (app.plugin_ui_in_fd >= 0) { _ = c.close(app.plugin_ui_in_fd); app.plugin_ui_in_fd = -1; }
    if (app.plugin_ui_out_fd >= 0) { _ = c.close(app.plugin_ui_out_fd); app.plugin_ui_out_fd = -1; }
    if (app.plugin_ui_pid > 0) {
        _ = c.zvmm_plugin_stop_wait(app.plugin_ui_pid);
        app.plugin_ui_pid = -1;
    }
    app.plugin_ui_root = null;
    _ = app.plugin_ui_arena.reset(.retain_capacity);
    app.plugin_ui_editing = false;
    app.plugin_ui_edit_id_len = 0;
    app.plugin_ui_edit_len = 0;
    app.plugin_ui_len = 0;
    app.plugin_ui_hit_count = 0;
    app.plugin_ui_scroll = 0;
    app.plugin_ui_term_id_len = 0;
}

fn openPluginUiById(app: *App, id: []const u8) void {
    for (0..app.plugin_count) |i| {
        if (std.mem.eql(u8, fixedSlice(&app.plugins[i].id, app.plugins[i].id_len), id)) {
            openPluginUi(app, i);
            return;
        }
    }
    var b: [96]u8 = undefined;
    setStatus(app, std.fmt.bufPrint(&b, "插件未安装: {s}", .{id}) catch "插件未安装");
}

fn openPluginUi(app: *App, plugin_idx: usize) void {
    if (plugin_idx >= app.plugin_count) return;
    const p = &app.plugins[plugin_idx];
    if (!p.ui_enabled) {
        setStatus(app, "该插件未提供界面");
        return;
    }
    if (!std.mem.eql(u8, fixedSlice(&p.status, p.status_len), "ready")) {
        setStatus(app, "插件当前不可用（请先启用或检查清单）");
        return;
    }
    if (app.modal == .plugin_ui) pluginUiClose(app);
    const id = fixedSlice(&p.id, p.id_len);
    var dir_buf: [256]u8 = undefined;
    const dir = fmtZ(&dir_buf, "/mnt/appdata/plugins/{s}", .{id}) orelse return;
    var entry_buf: [128]u8 = undefined;
    const entry_rel = if (p.entry_len > 0) fixedSlice(&p.entry, p.entry_len) else "bin/run.sh";
    const full_buf = fmtZ(&entry_buf, "/mnt/appdata/plugins/{s}/{s}", .{ id, entry_rel }) orelse return;
    var log_buf: [256]u8 = undefined;
    const logp = fmtZ(&log_buf, "/mnt/appdata/logs/plugins/{s}.log", .{id}) orelse null;
    var infd: c_int = -1;
    var outfd: c_int = -1;
    var pid: c_int = -1;
    var id_buf: [64]u8 = undefined;
    const idz = fmtZ(&id_buf, "{s}", .{id}) orelse return;
    if (c.zvmm_plugin_spawn(dir.ptr, full_buf.ptr, idz.ptr, if (logp) |l| l.ptr else null, &infd, &outfd, &pid) != 0) {
        setStatus(app, "无法启动插件界面");
        return;
    }
    app.plugin_ui_in_fd = infd;
    app.plugin_ui_out_fd = outfd;
    app.plugin_ui_pid = pid;
    fixedSet(&app.plugin_ui_id, &app.plugin_ui_id_len, id);
    const title = if (p.ui_title_len > 0) fixedSlice(&p.ui_title, p.ui_title_len) else fixedSlice(&p.name, p.name_len);
    fixedSet(&app.plugin_ui_title, &app.plugin_ui_title_len, title);
    app.plugin_ui_w = @max(520, @min(p.ui_width, 1200));
    app.plugin_ui_h = @max(360, @min(p.ui_height, 860));
    app.plugin_ui_root = null;
    _ = app.plugin_ui_arena.reset(.retain_capacity);
    app.plugin_ui_msg_len = 0;
    app.plugin_ui_msg_err = false;
    app.plugin_ui_editing = false;
    app.plugin_ui_edit_id_len = 0;
    app.plugin_ui_edit_len = 0;
    app.plugin_ui_len = 0;
    app.plugin_ui_hit_count = 0;
    app.plugin_ui_scroll = 0;
    app.plugin_ui_term_id_len = 0;
    app.modal = .plugin_ui;
    app.modal_error_len = 0;
    app.need_redraw = true;
    const init = "{\"type\":\"init\",\"host\":{\"version\":\"v60\"}}\n";
    _ = puiWriteRaw(app, init);
    std.debug.print("ui: plugin UI open {s} pid={d}\n", .{ id, pid });
}

fn pluginUiHandleLine(app: *App, line_in: []const u8) void {
    const line = std.mem.trim(u8, line_in, " \t\r\n");
    if (line.len == 0) return;
    if (line.len > 60000) return;
    const is_render = std.mem.startsWith(u8, line, "{\"type\":\"render\"");
    if (is_render) {
        // Render messages replace the retained tree and reset the per-view arena.
        app.plugin_ui_root = null;
        _ = app.plugin_ui_arena.reset(.retain_capacity);
    }
    var temp_arena: std.heap.ArenaAllocator = undefined;
    var use_temp = false;
    if (!is_render) {
        temp_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        use_temp = true;
    }
    defer if (use_temp) temp_arena.deinit();
    const alloc = if (use_temp) temp_arena.allocator() else app.plugin_ui_arena.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, line, .{}) catch {
        fixedSet(&app.plugin_ui_msg, &app.plugin_ui_msg_len, "插件返回了无法解析的 JSON");
        app.plugin_ui_msg_err = true;
        app.need_redraw = true;
        return;
    };
    const obj = puiNodeObj(parsed) orelse return;
    const typ = puiGetStr(obj, "type");
    if (std.mem.eql(u8, typ, "render")) {
        if (obj.get("root")) |root| {
            if (puiNodeObj(root) != null) {
                app.plugin_ui_root = root;
                app.plugin_ui_msg_len = 0;
                app.plugin_ui_msg_err = false;
                app.plugin_ui_hit_count = 0;
                const t = puiGetStr(obj, "title");
                if (t.len > 0) fixedSet(&app.plugin_ui_title, &app.plugin_ui_title_len, t);
                app.need_redraw = true;
            }
        }
    } else if (std.mem.eql(u8, typ, "toast") or std.mem.eql(u8, typ, "error")) {
        const text = if (obj.get("text")) |v| switch (v) { .string => |s| s, else => "" } else if (obj.get("message")) |v| switch (v) { .string => |s| s, else => "" } else "";
        if (text.len > 0) {
            fixedSet(&app.plugin_ui_msg, &app.plugin_ui_msg_len, text);
            app.plugin_ui_msg_err = std.mem.eql(u8, typ, "error");
            app.need_redraw = true;
        }
    } else if (std.mem.eql(u8, typ, "close")) {
        if (app.modal == .plugin_ui) closeModal(app);
    }
}

fn pluginUiPoll(app: *App) void {
    if (app.plugin_ui_out_fd < 0) return;
    // Never spend more than a few reads per tick on a chatty plugin.
    var rounds: usize = 0;
    while (rounds < 8) : (rounds += 1) {
        if (app.plugin_ui_len >= app.plugin_ui_buf.len - 1) app.plugin_ui_len = 0;
        const n = c.read(app.plugin_ui_out_fd, app.plugin_ui_buf[app.plugin_ui_len..].ptr, app.plugin_ui_buf.len - app.plugin_ui_len);
        if (n <= 0) {
            if (n == 0 and app.plugin_ui_out_fd >= 0) {
                if (app.modal == .plugin_ui) {
                    closeModal(app);
                    setStatus(app, "插件界面已关闭");
                } else {
                    pluginUiClose(app);
                }
            }
            break;
        }
        app.plugin_ui_len += @intCast(n);
        while (std.mem.indexOfScalar(u8, app.plugin_ui_buf[0..app.plugin_ui_len], '\n')) |nl| {
            var line_copy: [60000]u8 = undefined;
            const ll = @min(nl, line_copy.len);
            @memcpy(line_copy[0..ll], app.plugin_ui_buf[0..ll]);
            const rest = app.plugin_ui_len - (nl + 1);
            if (rest > 0) std.mem.copyForwards(u8, app.plugin_ui_buf[0..rest], app.plugin_ui_buf[nl + 1 .. app.plugin_ui_len]);
            app.plugin_ui_len = rest;
            pluginUiHandleLine(app, line_copy[0..ll]);
            if (app.plugin_ui_out_fd < 0) return;
        }
    }
}

fn puiWrapCount(text: []const u8, max_w: u32, scale: u32, max_lines: u32) u32 {
    var off: usize = 0;
    var lines: u32 = 1;
    var cur_w: u32 = 0;
    while (off < text.len) {
        if (text[off] == '\n') {
            off += 1;
            lines += 1;
            cur_w = 0;
            if (lines >= max_lines) return max_lines;
            continue;
        }
        const clen = std.unicode.utf8ByteSequenceLength(text[off]) catch 1;
        const next = @min(text.len, off + clen);
        const cw = textWidth(text[off..next], scale);
        if (cw > 0 and cur_w + cw > max_w) {
            lines += 1;
            cur_w = 0;
            if (lines >= max_lines) return max_lines;
        }
        cur_w += cw;
        off = next;
    }
    return @max(1, lines);
}

fn puiTextStyle(style: []const u8, out_scale: *u32, out_color: *u32) void {
    if (std.mem.eql(u8, style, "title")) { out_scale.* = 2; out_color.* = 0xFFFFFFFF; }
    else if (std.mem.eql(u8, style, "heading")) { out_scale.* = 2; out_color.* = 0xFFE2E8F0; }
    else if (std.mem.eql(u8, style, "caption")) { out_scale.* = 1; out_color.* = 0xFF94A3B8; }
    else if (std.mem.eql(u8, style, "mono")) { out_scale.* = 1; out_color.* = 0xFFD1FAE5; }
    else if (std.mem.eql(u8, style, "error")) { out_scale.* = 1; out_color.* = 0xFFFCA5A5; }
    else if (std.mem.eql(u8, style, "success")) { out_scale.* = 1; out_color.* = 0xFF86EFAC; }
    else if (std.mem.eql(u8, style, "warning")) { out_scale.* = 1; out_color.* = 0xFFFCD34D; }
    else if (std.mem.eql(u8, style, "accent")) { out_scale.* = 1; out_color.* = 0xFF93C5FD; }
    else if (std.mem.eql(u8, style, "muted")) { out_scale.* = 1; out_color.* = 0xFF64748B; }
    else { out_scale.* = 1; out_color.* = 0xFFCBD5E1; }
}

fn puiMeasure(v: std.json.Value, w: u32) u32 {
    const obj = puiNodeObj(v) orelse return 0;
    const typ = puiGetStr(obj, "type");
    const gap = puiGetU32(obj, "gap", 8);
    if (std.mem.eql(u8, typ, "text")) {
        var sc: u32 = 1; var col: u32 = 0;
        puiTextStyle(puiGetStr(obj, "style"), &sc, &col);
        const lh: u32 = if (sc >= 2) 24 else 18;
        return puiWrapCount(puiGetStr(obj, "text"), w, sc, 40) * lh + 4;
    }
    if (std.mem.eql(u8, typ, "button")) return 38;
    if (std.mem.eql(u8, typ, "badge")) return 32;
    if (std.mem.eql(u8, typ, "input")) return if (puiGetStr(obj, "label").len > 0) 54 else 38;
    if (std.mem.eql(u8, typ, "checkbox") or std.mem.eql(u8, typ, "switch")) return 32;
    if (std.mem.eql(u8, typ, "progress")) return 42;
    if (std.mem.eql(u8, typ, "separator")) return 14;
    if (std.mem.eql(u8, typ, "spacer")) return puiGetU32(obj, "h", 8);
    if (std.mem.eql(u8, typ, "alert")) {
        const lh: u32 = 18;
        return puiWrapCount(puiGetStr(obj, "text"), if (w > 16) w - 16 else w, 1, 4) * lh + 18;
    }
    if (std.mem.eql(u8, typ, "textarea")) return puiGetU32(obj, "h", 180);
    if (std.mem.eql(u8, typ, "kv")) {
        var n: u32 = 0;
        if (obj.get("items")) |it| switch (it) { .array => |a| n = @intCast(a.items.len), else => {} };
        return n * 24 + 8;
    }
    if (std.mem.eql(u8, typ, "list")) {
        var n: u32 = 0;
        if (obj.get("items")) |it| switch (it) { .array => |a| n = @intCast(a.items.len), else => {} };
        return n * 30 + 8;
    }
    if (std.mem.eql(u8, typ, "scroll")) return puiGetU32(obj, "h", 180);
    if (std.mem.eql(u8, typ, "terminal")) {
        const rows: u32 = @max(1, @min(puiGetU32(obj, "rows", 24), 80));
        return rows * 18 + 18;
    }
    if (std.mem.eql(u8, typ, "card")) {
        const pad = puiGetU32(obj, "padding", 12);
        var h: u32 = pad * 2;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                const iw = if (w > pad * 2) w - pad * 2 else w;
                for (arr.items, 0..) |child, ci| {
                    h += puiMeasure(child, iw);
                    if (ci + 1 < arr.items.len) h += gap;
                }
            },
            else => {},
        };
        return h;
    }
    if (std.mem.eql(u8, typ, "row")) {
        var maxh: u32 = 0;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                const n: u32 = @intCast(arr.items.len);
                const total_gap: u32 = if (n > 1) gap * (n - 1) else 0;
                const cw: u32 = if (n > 0 and w > total_gap) (w - total_gap) / n else w;
                for (arr.items) |child| maxh = @max(maxh, puiMeasure(child, cw));
            },
            else => {},
        };
        return maxh;
    }
    // column or unknown: sum children
    var h: u32 = 0;
    const pad = puiGetU32(obj, "padding", 0);
    if (pad > 0) h += pad * 2;
    if (obj.get("children")) |ch| switch (ch) {
        .array => |arr| {
            for (arr.items, 0..) |child, ci| {
                h += puiMeasure(child, w);
                if (ci + 1 < arr.items.len) h += gap;
            }
        },
        else => {},
    };
    return h;
}

fn puiAddHit(app: *App, rect: Rect, kind: u8, id: []const u8, val: []const u8, bval: bool) void {
    if (app.plugin_ui_hit_count >= app.plugin_ui_hits.len) return;
    const h = &app.plugin_ui_hits[app.plugin_ui_hit_count];
    h.* = .{ .rect = rect, .kind = kind, .bool_val = bval };
    fixedSet(&h.id, &h.id_len, id);
    fixedSet(&h.val, &h.val_len, val);
    app.plugin_ui_hit_count += 1;
}

fn puiDrawWrapped(app: *App, text: []const u8, x: u32, y0: u32, w: u32, color: u32, scale: u32, max_lines: u32) u32 {
    const lh: u32 = if (scale >= 2) 24 else 18;
    var line: u32 = 0;
    var src = text;
    while (line < max_lines) {
        var seg_end: usize = 0;
        while (seg_end < src.len and src[seg_end] != '\n') seg_end += 1;
        const seg = src[0..seg_end];
        var off: usize = 0;
        while (off < seg.len and line < max_lines) {
            var end = off;
            var cw: u32 = 0;
            while (end < seg.len) {
                const clen = std.unicode.utf8ByteSequenceLength(seg[end]) catch 1;
                const next = @min(seg.len, end + clen);
                const cwid = textWidth(seg[end..next], scale);
                if (cw + cwid > w and end > off) break;
                cw += cwid;
                end = next;
            }
            if (end == off) break;
            uiText(app, x, y0 + line * lh, seg[off..end], color, scale);
            line += 1;
            off = end;
        }
        if (seg.len == 0 and line < max_lines) {
            line += 1;
        }
        if (seg_end >= src.len) break;
        src = src[seg_end + 1 ..];
    }
    if (line == 0) line = 1;
    return line * lh;
}

fn puiDrawText(app: *App, text: []const u8, x: u32, y: u32, w: u32, style: []const u8) u32 {
    var sc: u32 = 1; var col: u32 = 0;
    puiTextStyle(style, &sc, &col);
    const lh: u32 = if (sc >= 2) 24 else 18;
    const lines = puiWrapCount(text, w, sc, 40);
    _ = puiDrawWrapped(app, text, x, y, w, col, sc, 40);
    return lines * lh + 4;
}

fn puiTermCellX(line: []const u8, cells: u32) u32 {
    var bi: usize = 0;
    var cell: u32 = 0;
    while (bi < line.len and cell < cells) {
        const clen = std.unicode.utf8ByteSequenceLength(line[bi]) catch 1;
        const next = @min(line.len, bi + clen);
        const cp = std.unicode.utf8Decode(line[bi..next]) catch 0;
        const cw: u32 = if (cp >= 0x2E80) 2 else 1;
        cell += cw;
        bi = next;
    }
    return textWidth(line[0..bi], 1);
}

fn puiDrawNode(app: *App, v: std.json.Value, x: u32, y: u32, w: u32) u32 {
    const obj = puiNodeObj(v) orelse return 0;
    const typ = puiGetStr(obj, "type");
    const gap = puiGetU32(obj, "gap", 8);
    if (std.mem.eql(u8, typ, "text")) {
        return puiDrawText(app, puiGetStr(obj, "text"), x, y, w, puiGetStr(obj, "style"));
    }
    if (std.mem.eql(u8, typ, "separator")) {
        uiRect(app, x, y + 6, w, 1, 0xFF334155);
        return 14;
    }
    if (std.mem.eql(u8, typ, "spacer")) {
        return puiGetU32(obj, "h", 8);
    }
    if (std.mem.eql(u8, typ, "alert")) {
        const level = puiGetStr(obj, "level");
        const bg: u32 = if (std.mem.eql(u8, level, "error")) 0xFF3B1D22 else if (std.mem.eql(u8, level, "warning")) 0xFF3A2E18 else if (std.mem.eql(u8, level, "success")) 0xFF143824 else 0xFF16263B;
        const accent: u32 = if (std.mem.eql(u8, level, "error")) 0xFFEF4444 else if (std.mem.eql(u8, level, "warning")) 0xFFF59E0B else if (std.mem.eql(u8, level, "success")) 0xFF22C55E else 0xFF60A5FA;
        const text = puiGetStr(obj, "text");
        const lh: u32 = 18;
        const lines = puiWrapCount(text, if (w > 16) w - 16 else w, 1, 4);
        const h = lines * lh + 18;
        uiRect(app, x, y, w, h, bg);
        uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, accent);
        uiRect(app, x, y, 4, h, accent);
        _ = puiDrawWrapped(app, text, x + 12, y + 8, if (w > 24) w - 24 else w, 0xFFE2E8F0, 1, 4);
        return h;
    }
    if (std.mem.eql(u8, typ, "badge")) {
        const label = puiGetStr(obj, "label");
        const style = puiGetStr(obj, "style");
        const tw = textWidth(label, 1);
        const bw = @min(w, if (tw + 24 > 24) tw + 24 else 32);
        const bh: u32 = 26;
        var bg: u32 = 0xFF1E3A5F;
        var fg: u32 = 0xFFBFDBFE;
        if (std.mem.eql(u8, style, "success")) { bg = 0xFF14532D; fg = 0xFF86EFAC; }
        else if (std.mem.eql(u8, style, "warning")) { bg = 0xFF5A3E12; fg = 0xFFFCD34D; }
        else if (std.mem.eql(u8, style, "danger") or std.mem.eql(u8, style, "error")) { bg = 0xFF5B1A1A; fg = 0xFFFCA5A5; }
        else if (std.mem.eql(u8, style, "muted")) { bg = 0xFF1E293B; fg = 0xFF94A3B8; }
        uiRoundRect(app, x, y, bw, bh, 13, bg);
        uiText(app, x + (if (bw > tw) (bw - tw) / 2 else 2), y + 6, fitTextPrefix(label, if (bw > 8) bw - 8 else bw, 1), fg, 1);
        return 32;
    }
    if (std.mem.eql(u8, typ, "button")) {
        const id = puiGetStr(obj, "id");
        const label = puiGetStr(obj, "label");
        const style = puiGetStr(obj, "style");
        const h: u32 = 36;
        const primary = std.mem.eql(u8, style, "primary");
        const danger = std.mem.eql(u8, style, "danger");
        const hov = pointerInRect(.{ .x = x, .y = y, .w = w, .h = h }, app.ptr_x, app.ptr_y);
        const bg: u32 = if (danger) (if (hov) 0xFFDC2626 else 0xFFB91C1C) else if (primary) (if (hov) 0xFF3B82F6 else 0xFF2563EB) else (if (hov) 0xFF334155 else 0xFF273244);
        uiRoundRect(app, x, y, w, h, 6, bg);
        uiText(app, x + (if (w > textWidth(label, 1)) (w - @min(textWidth(label, 1), w)) / 2 else 2), y + 10, fitTextPrefix(label, if (w > 8) w - 8 else w, 1), 0xFFF8FAFC, 1);
        if (id.len > 0) puiAddHit(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, id, "", false);
        return 38;
    }
    if (std.mem.eql(u8, typ, "input")) {
        const id = puiGetStr(obj, "id");
        const label = puiGetStr(obj, "label");
        var val = puiGetStr(obj, "value");
        const has_label = label.len > 0;
        if (has_label) {
            uiText(app, x, y, fitTextPrefix(label, w, 1), 0xFF94A3B8, 1);
        }
        const by = if (has_label) y + 20 else y;
        const h: u32 = 32;
        const focused = app.plugin_ui_editing and std.mem.eql(u8, fixedSlice(&app.plugin_ui_edit_id, app.plugin_ui_edit_id_len), id);
        if (focused) val = app.plugin_ui_edit_buf[0..app.plugin_ui_edit_len];
        uiRect(app, x, by, w, h, if (focused) 0xFF111C2E else 0xFF0F1622);
        uiStroke(app, .{ .x = x, .y = by, .w = w, .h = h }, if (focused) 2 else 1, if (focused) 0xFF60A5FA else 0xFF334155);
        const shown = if (val.len == 0) puiGetStr(obj, "placeholder") else val;
        const col: u32 = if (val.len == 0) 0xFF64748B else 0xFFE2E8F0;
        uiText(app, x + 10, by + 9, fitTextPrefix(shown, if (w > 20) w - 20 else w, 1), col, 1);
        if (id.len > 0) puiAddHit(app, .{ .x = x, .y = by, .w = w, .h = h }, 2, id, val, false);
        return if (has_label) 54 else 38;
    }
    if (std.mem.eql(u8, typ, "checkbox") or std.mem.eql(u8, typ, "switch")) {
        const id = puiGetStr(obj, "id");
        const label = puiGetStr(obj, "label");
        const checked = puiGetBool(obj, "checked", false);
        const box: u32 = 20;
        uiRect(app, x, y + 4, box, box, if (checked) 0xFF2563EB else 0xFF0F1622);
        uiStroke(app, .{ .x = x, .y = y + 4, .w = box, .h = box }, 1, if (checked) 0xFF60A5FA else 0xFF475569);
        if (checked) uiText(app, x + 4, y + 6, "✓", 0xFFFFFFFF, 1);
        if (label.len > 0) uiText(app, x + box + 10, y + 6, fitTextPrefix(label, if (w > box + 14) w - box - 14 else w, 1), 0xFFE2E8F0, 1);
        if (id.len > 0) puiAddHit(app, .{ .x = x, .y = y, .w = w, .h = 30 }, 3, id, "", checked);
        return 32;
    }
    if (std.mem.eql(u8, typ, "progress")) {
        const label = puiGetStr(obj, "label");
        var val = puiGetF32(obj, "value", 0);
        if (val < 0) val = 0;
        if (val > 1) val = 1;
        uiText(app, x, y, fitTextPrefix(label, if (w > 80) w - 80 else w, 1), 0xFFCBD5E1, 1);
        const pct: u32 = @intFromFloat(val * 100.0);
        var pb: [16]u8 = undefined;
        const px: u32 = if (w > 54) x + w - 54 else x;
        uiText(app, px, y, std.fmt.bufPrint(&pb, "{d}%", .{pct}) catch "", 0xFF94A3B8, 1);
        const by = y +| 20;
        uiRect(app, x, by, w, 12, 0xFF0B1220);
        uiStroke(app, .{ .x = x, .y = by, .w = w, .h = 12 }, 1, 0xFF2A3648);
        const fw: u32 = if (w > 4) ((w - 4) * pct) / 100 else 0;
        if (fw > 0) uiRect(app, x +| 2, by +| 2, fw, 8, 0xFF3B82F6);
        return 42;
    }
    if (std.mem.eql(u8, typ, "kv")) {
        var yy = y + 4;
        if (obj.get("items")) |it| switch (it) {
            .array => |arr| {
                for (arr.items) |item| {
                    const io = puiNodeObj(item) orelse continue;
                    const k = puiGetStr(io, "key");
                    const val = puiGetStr(io, "value");
                    uiText(app, x, yy, fitTextPrefix(k, w / 3, 1), 0xFF94A3B8, 1);
                    uiText(app, x + w / 3 + 8, yy, fitTextPrefix(val, if (w > w / 3 + 8) w - w / 3 - 8 else w, 1), 0xFFE2E8F0, 1);
                    yy += 24;
                }
            },
            else => {},
        };
        return (yy - y) + 4;
    }
    if (std.mem.eql(u8, typ, "list")) {
        var yy = y + 2;
        const selected = puiGetStr(obj, "selected");
        if (obj.get("items")) |it| switch (it) {
            .array => |arr| {
                for (arr.items, 0..) |item, ii| {
                    const io = puiNodeObj(item) orelse continue;
                    const title = puiGetStr(io, "title");
                    const sub = puiGetStr(io, "subtitle");
                    const iid = puiGetStr(io, "id");
                    const sel = selected.len > 0 and iid.len > 0 and std.mem.eql(u8, iid, selected);
                    uiRect(app, x, yy, w, 28, if (sel) 0xFF1E3A5F else if (ii % 2 == 0) 0xFF101827 else 0xFF0D1420);
                    if (sel) uiRect(app, x, yy, 3, 28, 0xFF60A5FA);
                    uiText(app, x + 8, yy + 6, fitTextPrefix(title, if (w > 16) w / 2 else w, 1), if (sel) 0xFFFFFFFF else 0xFFE2E8F0, 1);
                    if (sub.len > 0) uiText(app, x + w / 2 + 8, yy + 6, fitTextPrefix(sub, if (w > w / 2 + 16) w - w / 2 - 16 else w, 1), 0xFF94A3B8, 1);
                    if (iid.len > 0) puiAddHit(app, .{ .x = x, .y = yy, .w = w, .h = 28 }, 4, iid, iid, false);
                    yy += 28;
                }
            },
            else => {},
        };
        return (yy - y) + 4;
    }
    if (std.mem.eql(u8, typ, "textarea")) {
        const text = puiGetStr(obj, "value");
        const h = puiGetU32(obj, "h", 180);
        uiRect(app, x, y, w, h, 0xFF0B1020);
        uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, 0xFF334155);
        const max_lines: u32 = if (h > 16) (h - 16) / 18 else 0;
        _ = puiDrawWrapped(app, text, x + 8, y + 8, if (w > 16) w - 16 else w, 0xFFD1FAE5, 1, max_lines);
        return h;
    }
    if (std.mem.eql(u8, typ, "terminal")) {
        const id = puiGetStr(obj, "id");
        const cols: u32 = @max(1, @min(puiGetU32(obj, "cols", 80), 200));
        const rows: u32 = @max(1, @min(puiGetU32(obj, "rows", 24), 80));
        const bw = @min(w, cols *| 9 +| 16);
        const bh = rows *| 18 +| 16;
        uiRect(app, x, y, bw, bh, 0xFF05080F);
        uiStroke(app, .{ .x = x, .y = y, .w = bw, .h = bh }, 1, 0xFF334155);
        const ix = x + 8;
        const iy = y + 8;
        // background/style runs first
        if (obj.get("runs")) |rv| switch (rv) {
            .array => |runs| {
                var ri: usize = 0;
                while (ri < runs.items.len and ri < 8000) : (ri += 1) {
                    const ro = puiNodeObj(runs.items[ri]) orelse continue;
                    const ry = puiGetU32(ro, "y", 9999);
                    const rx = puiGetU32(ro, "x", 0);
                    const rn = puiGetU32(ro, "n", 0);
                    if (ry >= rows or rn == 0 or rx >= cols) continue;
                    const flags = puiGetU32(ro, "flags", 0);
                    var bg = puiGetU32(ro, "bg", 0);
                    var fg = puiGetU32(ro, "fg", 0);
                    if ((flags & 4) != 0) { const t = fg; fg = bg; bg = t; }
                    if (bg != 0) uiRect(app, ix +| rx *| 9, iy +| ry *| 18, @min(rn, cols - rx) *| 9, 18, 0xFF000000 | (bg & 0xFFFFFF));
                    if (fg != 0) if (obj.get("lines")) |lv| switch (lv) {
                        .array => |lines| {
                            if (ry < lines.items.len) {
                                var line: []const u8 = switch (lines.items[ry]) { .string => |ls| ls, else => "" };
                                // slice approximate cell range
                                var cell: u32 = 0;
                                var start_byte: usize = 0;
                                var end_byte: usize = line.len;
                                var bi: usize = 0;
                                var found_start = false;
                                while (bi < line.len) {
                                    if (cell >= rx and !found_start) { start_byte = bi; found_start = true; }
                                    if (cell >= rx + rn) { end_byte = bi; break; }
                                    const clen = std.unicode.utf8ByteSequenceLength(line[bi]) catch 1;
                                    const cp = std.unicode.utf8Decode(line[bi..@min(line.len, bi + clen)]) catch 0;
                                    const cw: u32 = if (cp >= 0x2E80) 2 else 1;
                                    cell += cw;
                                    bi += clen;
                                }
                                if (found_start and start_byte < end_byte) {
                                    const line_all: []const u8 = switch (lines.items[ry]) { .string => |ls| ls, else => "" };
                                    uiText(app, ix +| puiTermCellX(line_all, rx), iy +| ry *| 18, line[start_byte..end_byte], 0xFF000000 | (fg & 0xFFFFFF), 1);
                                }
                                if ((flags & 2) != 0) uiRect(app, ix +| rx *| 9, iy +| ry *| 18 +| 16, @min(rn, cols - rx) *| 9, 1, 0xFF000000 | (fg & 0xFFFFFF));
                            }
                        },
                        else => {},
                    };
                }
            },
            else => {},
        };
        // text lines (default colour)
        if (obj.get("lines")) |lv| switch (lv) {
            .array => |lines| {
                var row: u32 = 0;
                while (row < rows and row < lines.items.len) : (row += 1) {
                    const line: []const u8 = switch (lines.items[row]) { .string => |ls| ls, else => "" };
                    if (line.len > 0) {
                        const ty64: u64 = @as(u64, iy) + @as(u64, row) * 18;
                        if (ty64 > @as(u64, app.ch)) {
                            std.debug.print("pui terminal: invalid row y={d} (iy={d} row={d} ix={d} cols={d} rows={d} content_y={d})\n", .{ ty64, iy, row, ix, cols, rows, pluginUiModalContentRect(app).y });
                            return bh;
                        }
                        uiText(app, ix, @intCast(ty64), fitTextPrefix(line, cols * 9, 1), 0xFFD1D5DB, 1);
                    }
                }
            },
            else => {},
        };
        const cx = puiGetU32(obj, "cursor_x", 0);
        const cy = puiGetU32(obj, "cursor_y", 0);
        const cvis = puiGetBool(obj, "cursor_visible", true);
        if (cvis and cx < cols and cy < rows) {
            const cy64: u64 = @as(u64, iy) + @as(u64, cy) * 18;
            if (cy64 + 18 <= @as(u64, app.ch)) {
                var cline: []const u8 = "";
                if (obj.get("lines")) |lv| switch (lv) {
                    .array => |lines| if (cy < lines.items.len) { cline = switch (lines.items[cy]) { .string => |ls| ls, else => "" }; },
                    else => {},
                };
                const cxpx = ix +| puiTermCellX(cline, cx);
                const cr = Rect{ .x = cxpx, .y = @intCast(cy64), .w = 9, .h = 18 };
                uiStroke(app, cr, 2, 0xFF93C5FD);
            }
        }
        if (id.len > 0) {
            puiAddHit(app, .{ .x = x, .y = y, .w = bw, .h = bh }, 5, id, "", false);
            fixedSet(&app.plugin_ui_term_id, &app.plugin_ui_term_id_len, id);
        }
        return bh;
    }
    if (std.mem.eql(u8, typ, "card")) {
        const pad = puiGetU32(obj, "padding", 12);
        const h = puiMeasure(v, w);
        uiRect(app, x, y, w, h, 0xFF0F1622);
        uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, 0xFF2A3648);
        uiRect(app, x, y, 4, h, 0xFF3B82F6);
        var yy = y + pad;
        const iw = if (w > pad * 2) w - pad * 2 else w;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                for (arr.items, 0..) |child, ci| {
                    const chh = puiDrawNode(app, child, x + pad, yy, iw);
                    yy += chh;
                    if (ci + 1 < arr.items.len) yy += gap;
                }
            },
            else => {},
        };
        return h;
    }
    if (std.mem.eql(u8, typ, "row")) {
        var maxh: u32 = 0;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                const n: u32 = @intCast(arr.items.len);
                const total_gap: u32 = if (n > 1) gap *| (n - 1) else 0;
                var fixed_w: u32 = 0;
                var grow_count: u32 = 0;
                for (arr.items) |child| {
                    const co = puiNodeObj(child) orelse continue;
                    const cw = if (co.get("w")) |wv| switch (wv) { .integer => |i| @as(u32, if (i > 0) @intCast(i) else 0), else => 0 } else 0;
                    if (cw > 0) fixed_w = fixed_w +| cw else grow_count +|= 1;
                }
                const remain: u32 = if (w > total_gap +| fixed_w) w - total_gap - fixed_w else 0;
                const grow_w: u32 = if (grow_count > 0) remain / grow_count else 0;
                var xx = x;
                for (arr.items) |child| {
                    const co = puiNodeObj(child) orelse continue;
                    const cw0 = if (co.get("w")) |wv| switch (wv) { .integer => |i| @as(u32, if (i > 0) @intCast(i) else 0), else => 0 } else 0;
                    const cw = if (cw0 > 0) cw0 else grow_w;
                    const chh = puiDrawNode(app, child, xx, y, cw);
                    maxh = @max(maxh, chh);
                    xx = xx +| cw +| gap;
                }
            },
            else => {},
        };
        return maxh;
    }
    if (std.mem.eql(u8, typ, "scroll")) {
        const h = puiGetU32(obj, "h", 180);
        uiRect(app, x, y, w, h, 0xFF0B1220);
        uiStroke(app, .{ .x = x, .y = y, .w = w, .h = h }, 1, 0xFF2A3648);
        const iw = if (w > 16) w - 16 else w;
        var total_h: u32 = 12;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                for (arr.items, 0..) |child, ci| {
                    total_h +|= puiMeasure(child, iw);
                    if (ci + 1 < arr.items.len) total_h +|= gap;
                }
            },
            else => {},
        };
        const max_scroll: i32 = if (total_h > h) @intCast(total_h - h) else 0;
        if (app.plugin_ui_scroll < 0) app.plugin_ui_scroll = 0;
        if (app.plugin_ui_scroll > max_scroll) app.plugin_ui_scroll = max_scroll;
        const old_clip = app.pui_clip;
        app.pui_clip = .{ .x = x + 1, .y = y + 1, .w = if (w > 2) w - 2 else w, .h = if (h > 2) h - 2 else h };
        var yy_i: i32 = @as(i32, @intCast(y + 6)) - app.plugin_ui_scroll;
        if (obj.get("children")) |ch| switch (ch) {
            .array => |arr| {
                for (arr.items, 0..) |child, ci| {
                    const chh: i32 = @intCast(puiMeasure(child, iw));
                    if (yy_i + chh > @as(i32, @intCast(y + 2)) and yy_i < @as(i32, @intCast(y + h - 2))) {
                        _ = puiDrawNode(app, child, x + 8, @intCast(yy_i), iw);
                    }
                    yy_i += chh;
                    if (ci + 1 < arr.items.len) yy_i += @intCast(gap);
                }
            },
            else => {},
        };
        app.pui_clip = old_clip;
        if (max_scroll > 0) {
            const track_x = x + w - 7;
            const track_h = if (h > 16) h - 12 else h;
            uiRect(app, track_x, y + 6, 4, track_h, 0xFF1A2332);
            var thumb_h: u32 = if (total_h > 0) (track_h * h) / total_h else track_h;
            if (thumb_h < 18) thumb_h = 18;
            if (thumb_h > track_h) thumb_h = track_h;
            const avail = if (track_h > thumb_h) track_h - thumb_h else 0;
            const thumb_y = y + 6 + @as(u32, @intCast(@divTrunc(@as(i64, avail) * app.plugin_ui_scroll, @as(i64, max_scroll))));
            uiRect(app, track_x, thumb_y, 4, thumb_h, 0xFF60A5FA);
        }
        return h;
    }
    // column or unknown
    const pad = puiGetU32(obj, "padding", 0);
    const iw = if (w > pad * 2) w - pad * 2 else w;
    var yy = y + pad;
    if (obj.get("children")) |ch| switch (ch) {
        .array => |arr| {
            for (arr.items, 0..) |child, ci| {
                const chh = puiDrawNode(app, child, x +| pad, yy, iw);
                yy = yy +| chh;
                if (ci + 1 < arr.items.len) yy = yy +| gap;
            }
        },
        else => {},
    };
    return (yy - y) + pad;
}

fn pluginUiModalContentRect(app: *const App) Rect {
    const r = modalRect(app);
    const pad: u32 = 28;
    return .{ .x = r.x + pad, .y = r.y + 64, .w = r.w - 2 * pad, .h = r.h - 80 };
}

fn pluginUiCloseRect(app: *const App) Rect {
    const r = modalRect(app);
    return .{ .x = r.x + r.w - 44, .y = r.y + 12, .w = 30, .h = 28 };
}

fn drawPluginUiModal(app: *App, r: Rect, pad: u32) void {
    _ = pad;
    const content = pluginUiModalContentRect(app);
    app.plugin_ui_hit_count = 0;
    app.plugin_ui_term_id_len = 0;
    app.pui_clip = null;
    // clickable close button in title bar
    const cr = pluginUiCloseRect(app);
    uiRoundRect(app, cr.x, cr.y, cr.w, cr.h, 6, if (pointerInRect(cr, app.ptr_x, app.ptr_y)) 0xFF7F1D1D else 0xFF334155);
    uiText(app, cr.x + 11, cr.y + 6, "X", 0xFFF8FAFC, 1);

    if (app.plugin_ui_root) |root| {
        _ = puiDrawNode(app, root, content.x, content.y + 2, content.w);
    } else {
        uiText(app, content.x + 8, content.y + 24, "正在等待插件界面…", 0xFF94A3B8, 2);
        uiText(app, content.x + 8, content.y + 58, fitTextPrefix("插件通过 NDJSON 输出声明式 UI 视图树", content.w, 1), 0xFF64748B, 1);
    }
    if (app.plugin_ui_msg_len > 0) {
        const col: u32 = if (app.plugin_ui_msg_err) 0xFFFCA5A5 else 0xFFBFDBFE;
        const bg: u32 = if (app.plugin_ui_msg_err) 0xFF3B1D22 else 0xFF16263B;
        const bh: u32 = 34;
        const by = r.y + r.h - bh - 28;
        uiRect(app, content.x, by, content.w, bh, bg);
        uiStroke(app, .{ .x = content.x, .y = by, .w = content.w, .h = bh }, 1, if (app.plugin_ui_msg_err) 0xFFEF4444 else 0xFF3B82F6);
        uiText(app, content.x + 12, by + 9, fitTextPrefix(app.plugin_ui_msg[0..app.plugin_ui_msg_len], content.w - 24, 1), col, 1);
    }
}

fn pluginUiCommitEdit(app: *App) void {
    if (!app.plugin_ui_editing) return;
    const id = app.plugin_ui_edit_id[0..app.plugin_ui_edit_id_len];
    const val = app.plugin_ui_edit_buf[0..app.plugin_ui_edit_len];
    app.plugin_ui_editing = false;
    puiSendEvent(app, id, "change", val, null);
    app.need_redraw = true;
}

fn pluginUiClick(app: *App, x: i32, y: i32) void {
    if (pointerInRect(pluginUiCloseRect(app), x, y)) {
        closeModal(app);
        return;
    }
    const content = pluginUiModalContentRect(app);
    if (!pointerInRect(content, x, y)) return;
    var hit_len = app.plugin_ui_hit_count;
    // clicking outside the currently edited input commits it first
    if (app.plugin_ui_editing) {
        var same = false;
        var k: usize = 0;
        while (k < hit_len) : (k += 1) {
            const h = &app.plugin_ui_hits[k];
            if (h.kind == 2 and pointerInRect(h.rect, x, y) and std.mem.eql(u8, fixedSlice(&h.id, h.id_len), fixedSlice(&app.plugin_ui_edit_id, app.plugin_ui_edit_id_len))) {
                same = true;
                break;
            }
        }
        if (!same) pluginUiCommitEdit(app);
    }
    hit_len = app.plugin_ui_hit_count;
    var i: usize = hit_len;
    while (i > 0) {
        i -= 1;
        const h = &app.plugin_ui_hits[i];
        if (!pointerInRect(h.rect, x, y)) continue;
        const id = h.id[0..h.id_len];
        if (h.kind == 1) {
            puiSendEvent(app, id, "click", null, null);
        } else if (h.kind == 2) {
            app.plugin_ui_editing = true;
            fixedSet(&app.plugin_ui_edit_id, &app.plugin_ui_edit_id_len, id);
            const n = @min(h.val_len, app.plugin_ui_edit_buf.len);
            @memcpy(app.plugin_ui_edit_buf[0..n], h.val[0..n]);
            app.plugin_ui_edit_len = n;
        } else if (h.kind == 3) {
            puiSendEvent(app, id, "change", null, !h.bool_val);
        } else if (h.kind == 4) {
            puiSendEvent(app, id, "click", h.val[0..h.val_len], null);
        } else if (h.kind == 5) {
            app.plugin_ui_editing = false;
            const bx: i32 = @intCast(h.rect.x + 8);
            const by: i32 = @intCast(h.rect.y + 8);
            const col: i32 = @max(0, @divTrunc(x - bx, 9));
            const row: i32 = @max(0, @divTrunc(y - by, 18));
            var vb: [32]u8 = undefined;
            const vs = std.fmt.bufPrint(&vb, "{d},{d}", .{ col, row }) catch "";
            puiSendEvent(app, id, "click", vs, null);
        }
        app.need_redraw = true;
        return;
    }
}

fn puiSendTermKey(app: *App, name: []const u8) void {
    if (app.plugin_ui_term_id_len == 0) return;
    puiSendEvent(app, app.plugin_ui_term_id[0..app.plugin_ui_term_id_len], "key", name, null);
    app.need_redraw = true;
}

fn pluginUiKeyEvent(app: *App, key: u32) bool {
    if (app.plugin_ui_editing) {
        if (key == c.KEY_ESC) {
            app.plugin_ui_editing = false;
            return true;
        }
        if (key == c.KEY_BACKSPACE) {
            if (app.plugin_ui_edit_len > 0) app.plugin_ui_edit_len -= 1;
            app.need_redraw = true;
            return true;
        }
        if (key == c.KEY_ENTER or key == c.KEY_KPENTER) {
            pluginUiCommitEdit(app);
            return true;
        }
        if (keyToChar(@intCast(key), app.shift_down)) |ch| {
            if (app.plugin_ui_edit_len + 1 < app.plugin_ui_edit_buf.len) {
                app.plugin_ui_edit_buf[app.plugin_ui_edit_len] = ch;
                app.plugin_ui_edit_len += 1;
                app.need_redraw = true;
            }
        }
        return true;
    }
    if (app.plugin_ui_term_id_len > 0) {
        if (app.ctrl_down and key >= c.KEY_A and key <= c.KEY_Z) {
            var cb: [8]u8 = undefined;
            const cs = std.fmt.bufPrint(&cb, "Ctrl-{c}", .{@as(u8, @intCast(key - c.KEY_A + 'A'))}) catch return true;
            puiSendTermKey(app, cs);
            return true;
        }
        switch (key) {
            c.KEY_UP => { puiSendTermKey(app, "Up"); return true; },
            c.KEY_DOWN => { puiSendTermKey(app, "Down"); return true; },
            c.KEY_LEFT => { puiSendTermKey(app, "Left"); return true; },
            c.KEY_RIGHT => { puiSendTermKey(app, "Right"); return true; },
            c.KEY_HOME => { puiSendTermKey(app, "Home"); return true; },
            c.KEY_END => { puiSendTermKey(app, "End"); return true; },
            c.KEY_PAGEUP => { puiSendTermKey(app, "PgUp"); return true; },
            c.KEY_PAGEDOWN => { puiSendTermKey(app, "PgDn"); return true; },
            c.KEY_INSERT => { puiSendTermKey(app, "Insert"); return true; },
            c.KEY_DELETE => { puiSendTermKey(app, "Delete"); return true; },
            c.KEY_BACKSPACE => { puiSendTermKey(app, "Backspace"); return true; },
            c.KEY_TAB => { puiSendTermKey(app, if (app.shift_down) "Shift-Tab" else "Tab"); return true; },
            c.KEY_ENTER, c.KEY_KPENTER => { puiSendTermKey(app, "Enter"); return true; },
            c.KEY_ESC => { puiSendTermKey(app, "Esc"); return true; },
            c.KEY_F1 => { puiSendTermKey(app, "F1"); return true; },
            c.KEY_F2 => { puiSendTermKey(app, "F2"); return true; },
            c.KEY_F3 => { puiSendTermKey(app, "F3"); return true; },
            c.KEY_F4 => { puiSendTermKey(app, "F4"); return true; },
            c.KEY_F5 => { puiSendTermKey(app, "F5"); return true; },
            c.KEY_F6 => { puiSendTermKey(app, "F6"); return true; },
            c.KEY_F7 => { puiSendTermKey(app, "F7"); return true; },
            c.KEY_F8 => { puiSendTermKey(app, "F8"); return true; },
            c.KEY_F9 => { puiSendTermKey(app, "F9"); return true; },
            c.KEY_F10 => { puiSendTermKey(app, "F10"); return true; },
            c.KEY_F11 => { puiSendTermKey(app, "F11"); return true; },
            c.KEY_F12 => { puiSendTermKey(app, "F12"); return true; },
            else => {},
        }
        if (keyToChar(@intCast(key), app.shift_down)) |ch| {
            var sb = [_]u8{ch};
            puiSendTermKey(app, sb[0..1]);
        }
        return true;
    }
    if (key == c.KEY_ESC) {
        closeModal(app);
        return true;
    }
    return true;
}

// ---------- main tick ----------

fn procCpuTicks() u64 {
    var buf: [1024]u8 = undefined;
    const st = readSmallFile("/proc/self/stat", &buf);
    const cp = std.mem.lastIndexOfScalar(u8, st, ')') orelse return 0;
    var it = std.mem.tokenizeAny(u8, st[cp + 1 ..], " \t");
    var idx: usize = 0;
    var ut: u64 = 0;
    var sm: u64 = 0;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 11) ut = std.fmt.parseInt(u64, tok, 10) catch 0; // utime
        if (idx == 12) sm = std.fmt.parseInt(u64, tok, 10) catch 0; // stime
    }
    return ut + sm;
}

fn tick(ud: ?*anyopaque) callconv(.c) c_int {
    const app: *App = @ptrCast(@alignCast(ud.?));
    if (app.gpu) c.zgpu_poll();
    pluginPoll(app);
    pluginUiPoll(app);
    terminalTick(app);
    vmmPoll(app);
    refreshSysInfo(app, false);
    processPendingDelete(app);
    ensureDisplayConnections(app);
    for (0..app.count) |i| {
        if (app.vms[i].display) |ed| c.zdisplay_poll(ed);
    }
    pollInputs(app);
    if (app.guest_abs_pending) {
        const now_abs = nowMs();
        if (now_abs - app.guest_abs_last_ms >= 8) {
            app.guest_abs_pending = false;
            app.guest_abs_last_ms = now_abs;
            sendPointerAbsNow(app);
        }
    }
    if (app.power_pending) {
        // the VMM closes its control socket once every guest has exited
        if (app.vmm_fd < 0 or nowMs() >= app.power_deadline_ms) finishPower(app);
    }

    const now = nowMs();
    const elapsed = now - app.start_ms;

    // Demand-driven redraw: only composite + page-flip when a guest updated its
    // frame, input arrived, UI state changed, a snapshot is due, or the periodic
    // heartbeat (time-driven chrome such as the uptime/toast expiry) fired.
    var need = app.need_redraw;
    for (0..app.count) |i| {
        const vm = &app.vms[i];
        if (vm.dirty) {
            vm.dirty = false;
            if (!app.layout_focus or i == app.focused) need = true;
        }
        if (vm.cursor_moved) {
            vm.cursor_moved = false;
            if ((!app.layout_focus or i == app.focused) and guestCursorOnScreen(app, i)) need = true;
        }
    }
    for (app.snapshots) |*snap| {
        if (!snap.done and elapsed >= snap.ms) need = true;
    }
    if (now - app.last_draw_ms >= 250) need = true;

    if (need) {
        const t0 = nowMs();
        if (app.gpu) {
            compositeGpu(app);
        } else {
            composite(app);
        }
        const t1 = nowMs();
        for (app.snapshots) |*snap| {
            if (!snap.done and elapsed >= snap.ms) {
                if (app.gpu) c.zgpu_readback_bgra(app.canvas.ptr);
                writePpm(snap.path_z, app.canvas, app.cw, app.ch);
                snap.done = true;
            }
        }
        if (app.gpu) {
            if (c.zgpu_present() != 0) {
                std.debug.print("ui: GPU present failed, falling back to CPU compositor\n", .{});
                app.gpu = false;
                c.zgpu_shutdown();
            } else if (app.drm) |d| {
                d.flips += 1;
            }
        } else if (app.drm) |d| {
            drmPresent(app, d);
        }
        const t2 = nowMs();
        const dms: u64 = @intCast(@max(0, t1 - t0));
        const pms: u64 = @intCast(@max(0, t2 - t1));
        app.stat_draw_ms += dms;
        app.stat_pres_ms += pms;
        if (dms > app.stat_draw_max_ms) app.stat_draw_max_ms = dms;
        if (pms > app.stat_pres_max_ms) app.stat_pres_max_ms = pms;
        app.stat_drawn += 1;
        app.frames += 1;
        app.last_draw_ms = t2;
        app.need_redraw = false;
    }

    if (app.opts.autodetect and now - app.last_scan_ms >= 2000) {
        app.last_scan_ms = now;
        scanInputs(app);
    }

    if (now - app.last_log_ms >= 1000) {
        app.last_log_ms = now;
        var frames: u64 = 0;
        var updates: u64 = 0;
        var upds: [80]u8 = undefined;
        var ul: usize = 0;
        for (0..app.count) |i| {
            const vm = &app.vms[i];
            if (vm.has_frame) frames += 1;
            updates += vm.update_count;
            if (ul + 8 < upds.len) {
                if (i > 0) {
                    upds[ul] = ',';
                    ul += 1;
                }
                const w = std.fmt.bufPrint(upds[ul..], "{d}", .{vm.update_count}) catch break;
                ul += w.len;
            }
            vm.update_count = 0;
        }
        // process CPU (all threads), 100Hz clock ticks
        const cpu_now = procCpuTicks();
        if (app.proc_prev_cpu != 0 and now > app.proc_prev_ms) {
            const dt = cpu_now -| app.proc_prev_cpu;
            app.proc_cpu_pct = @intCast(@min(10000, (dt * 1000) / @as(u64, @intCast(now - app.proc_prev_ms))));
        }
        app.proc_prev_cpu = cpu_now;
        app.proc_prev_ms = now;
        const drawn: u64 = app.stat_drawn;
        const avg_draw = if (drawn > 0) app.stat_draw_ms / drawn else 0;
        const avg_pres = if (drawn > 0) app.stat_pres_ms / drawn else 0;
        const drm_info: u64 = if (app.drm) |d| d.flips else 0;
        const calls: u64 = if (app.gpu) @intCast(@max(0, c.zgpu_last_draw_calls())) else 0;
        const quads: u64 = if (app.gpu) @intCast(@max(0, c.zgpu_last_frame_quads())) else 0;
        std.debug.print("tick: t={d}ms frames={d} vms_with_frame={d}/{d} updates/s={d} flips={d} layout={s} focus=vm{d} fps={d} upds={s} draw={d}/{d}ms pres={d}/{d}ms cpu={d}% quads={d} calls={d}\n", .{
            elapsed,                                   app.frames,     frames,          app.count, updates, drm_info,
            if (app.layout_focus) "focus" else "grid", app.focused,    drawn,           upds[0..ul], avg_draw, app.stat_draw_max_ms,
            avg_pres,                                  app.stat_pres_max_ms, app.proc_cpu_pct, quads, calls,
        });
        app.stat_draw_ms = 0;
        app.stat_pres_ms = 0;
        app.stat_draw_max_ms = 0;
        app.stat_pres_max_ms = 0;
        app.stat_drawn = 0;
    }
    if (app.opts.duration_ms > 0 and elapsed >= app.opts.duration_ms) return 1;
    return 0;
}

fn parseHostKey(s: []const u8) ?u32 {
    if (std.mem.eql(u8, s, "rightctrl")) return c.KEY_RIGHTCTRL;
    if (std.mem.eql(u8, s, "leftctrl")) return c.KEY_LEFTCTRL;
    if (std.mem.eql(u8, s, "leftmeta")) return c.KEY_LEFTMETA;
    if (std.mem.eql(u8, s, "rightmeta")) return c.KEY_RIGHTMETA;
    if (std.mem.eql(u8, s, "none")) return 0;
    return null;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var opts = Options{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--run-dir") and i + 1 < args.len) {
            i += 1;
            opts.run_dir = args[i];
        } else if (std.mem.eql(u8, a, "--vms") and i + 1 < args.len) {
            i += 1;
            opts.vms = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--duration-ms") and i + 1 < args.len) {
            i += 1;
            opts.duration_ms = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--ppm") and i + 1 < args.len) {
            i += 1;
            opts.ppm_path = args[i];
        } else if (std.mem.eql(u8, a, "--ppm-ms") and i + 1 < args.len) {
            i += 1;
            opts.ppm_ms = try std.fmt.parseInt(i64, args[i], 10);
        } else if (std.mem.eql(u8, a, "--snapshot") and i + 1 < args.len) {
            i += 1;
            const spec = args[i];
            if (std.mem.indexOfScalar(u8, spec, ':')) |pos| {
                if (opts.snapshot_count < opts.snapshots.len) {
                    const ms = try std.fmt.parseInt(i64, spec[0..pos], 10);
                    opts.snapshots[opts.snapshot_count] = .{ .ms = ms, .path = spec[pos + 1 ..] };
                    opts.snapshot_count += 1;
                }
            }
        } else if (std.mem.eql(u8, a, "--drm") and i + 1 < args.len) {
            i += 1;
            opts.drm_path = args[i];
        } else if (std.mem.eql(u8, a, "--res") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "auto")) {
                opts.res_w = 0;
                opts.res_h = 0;
            } else {
                var it = std.mem.splitScalar(u8, args[i], 'x');
                const ws = it.next() orelse "0";
                const hs = it.next() orelse "0";
                opts.res_w = try std.fmt.parseInt(u32, ws, 10);
                opts.res_h = try std.fmt.parseInt(u32, hs, 10);
            }
        } else if (std.mem.eql(u8, a, "--no-gpu")) {
            opts.no_gpu = true;
        } else if (std.mem.eql(u8, a, "--font") and i + 1 < args.len) {
            i += 1;
            opts.font_path = args[i];
        } else if (std.mem.eql(u8, a, "--config") and i + 1 < args.len) {
            i += 1;
            opts.config_path = args[i];
        } else if (std.mem.eql(u8, a, "--tick-ms") and i + 1 < args.len) {
            i += 1;
            opts.tick_ms = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--input") and i + 1 < args.len) {
            i += 1;
            if (opts.input_count < opts.inputs.len) {
                opts.inputs[opts.input_count] = args[i];
                opts.input_count += 1;
            }
        } else if (std.mem.eql(u8, a, "--host-key") and i + 1 < args.len) {
            i += 1;
            if (parseHostKey(args[i])) |hk| {
                opts.host_key = hk;
                opts.host_key_set = true;
            } else {
                std.debug.print("zvmm: unknown --host-key {s}, keeping rightctrl\n", .{args[i]});
            }
        } else if (std.mem.eql(u8, a, "--no-autodetect")) {
            opts.autodetect = false;
            opts.autodetect_forced = true;
        } else if (std.mem.eql(u8, a, "--autodetect")) {
            opts.autodetect = true;
            opts.autodetect_forced = true;
        } else {
            std.debug.print("zvmm: ignoring unknown arg {s}\n", .{a});
        }
    }

    if (!opts.autodetect_forced) {
        opts.autodetect = opts.input_count == 0;
    }
    if (opts.vms > 9) {
        std.debug.print("zvmm: clamping vms to 9 for M0\n", .{});
        opts.vms = 9;
    }
    if (opts.snapshot_count == 0 and opts.ppm_path != null) {
        opts.snapshots[0] = .{ .ms = opts.ppm_ms, .path = opts.ppm_path.? };
        opts.snapshot_count = 1;
    }

    const app = try arena.create(App);
    g_app = app;
    app.* = .{
        .arena = arena,
        .opts = opts,
        .vms = try arena.alloc(Slot, 9),
    };
    app.plugin_ui_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    app.input_mon = c.zvmm_path_exists("/tmp/zvmm-input-mon") == 1;
    for (app.vms, 0..) |*slot, idx| {
        slot.* = .{ .index = @intCast(idx) };
    }

    if (opts.drm_path) |dp| {
        if (!std.mem.eql(u8, dp, "none") and dp.len > 0) {
            const dpz = try arena.dupeSentinel(u8, dp, 0);
            if (drmInit(arena, dpz, opts.res_w, opts.res_h)) |d| {
                app.drm = d;
                app.cw = d.width;
                app.ch = d.height;
            } else {
                std.debug.print("zvmm: DRM init failed, continuing headless\n", .{});
            }
        }
    }
    if (app.cw == 0 or app.ch == 0) {
        app.cw = if (opts.res_w != 0) opts.res_w else 1920;
        app.ch = if (opts.res_h != 0) opts.res_h else 1080;
    }
    if (app.drm) |d| {
        if (!opts.no_gpu) {
            var gerr: [256]u8 = @splat(0);
            const grc = c.zgpu_init(d.fd, d.crtc_id, d.conn_id, @ptrCast(&d.mode), @intCast(d.width), @intCast(d.height), @ptrCast(&gerr), gerr.len);
            if (grc == 0) {
                app.gpu = true;
                app.gpu_font_tex = c.zgpu_font_texture_create(@ptrCast(&font.glyphs), 95);
                std.debug.print("ui: GPU renderer enabled: {s} (font_tex={d})\n", .{ std.mem.span(c.zgpu_renderer_string()), app.gpu_font_tex });
            } else {
                std.debug.print("ui: GPU init failed: {s}; using CPU compositor\n", .{std.mem.sliceTo(gerr[0..], 0)});
            }
        } else {
            std.debug.print("ui: GPU disabled by --no-gpu\n", .{});
        }
    }
    const canvas_size = @as(usize, app.cw) * @as(usize, app.ch) * 4;
    app.canvas = try arena.alloc(u8, canvas_size);
    @memset(app.canvas, 0);

    app.snapshots = try arena.alloc(Snapshot, opts.snapshot_count);
    for (0..opts.snapshot_count) |si| {
        app.snapshots[si] = .{
            .ms = opts.snapshots[si].ms,
            .path_z = try arena.dupeSentinel(u8, opts.snapshots[si].path, 0),
        };
    }

    // Chinese OTF/TTF font initialization (FreeType)
    {
        var ferr: [256]u8 = @splat(0);
        var font_ok = false;
        if (opts.font_path) |fp| {
            const fpz = try arena.dupeSentinel(u8, fp, 0);
            if (c.ztext_init(fpz.ptr, @ptrCast(&ferr), ferr.len) == 0) font_ok = true;
        } else {
            const candidates = [_][*:0]const u8{
                "/mnt/appdata/config/font.otf",
                "/mnt/appdata/config/font.ttf",
                "/mnt/appdata/config/font.ttc",
                "/usr/share/fonts/zvmm/cjk.ttc",
                "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
                "/usr/share/fonts/opentype/unifont/unifont.otf",
            };
            for (candidates) |cp| {
                if (c.ztext_init(cp, @ptrCast(&ferr), ferr.len) == 0) {
                    font_ok = true;
                    break;
                }
            }
        }
        g_text_font = font_ok;
        if (font_ok) {
            std.debug.print("ui: font loaded (FreeType UTF-8, Chinese OTF support)\n", .{});
        } else {
            std.debug.print("ui: font init failed ({s}), using builtin bitmap font\n", .{std.mem.sliceTo(ferr[0..], 0)});
        }
    }
    if (opts.config_path) |cp| {
        app.config_path = cp;
    } else if (c.zvmm_path_exists("/mnt/appdata/config/zvmm.toml") != 0) {
        app.config_path = "/mnt/appdata/config/zvmm.toml";
    }
    app.ptr_x = @intCast(app.cw / 2);
    app.ptr_y = @intCast(app.ch / 2);

    // Connect to the VMM control socket; slots are populated from its list response.
    vmmTryConnect(app);
    pluginPoll(app);
    std.debug.print("zvmm: UI ready, run_dir={s}, output {d}x{d}, drm={s}, host_key={d}, autodetect={}, max_slots=9\n", .{
        opts.run_dir, app.cw, app.ch, if (app.drm != null) "yes" else "no", opts.host_key, opts.autodetect,
    });

    // Input devices.
    if (opts.input_count > 0) {
        for (opts.inputs[0..opts.input_count]) |p| {
            const pz = try arena.dupeSentinel(u8, p, 0);
            _ = openInputPath(app, pz, pz);
        }
    }
    if (opts.autodetect) {
        scanInputs(app);
    }
    app.last_scan_ms = nowMs();

    // Restart the UI process if a display/update backlog ever grows past a
    // safe limit; VMs and VMM stay alive and the init respawn loop reconnects.
    c.zvmm_start_watchdog(320);

    refreshSysInfo(app, true);
    app.start_ms = nowMs();
    app.last_log_ms = app.start_ms;

    c.zmain_run(tick, app, @intCast(opts.tick_ms));

    for (0..app.in_count) |k| {
        _ = c.zvmm_evdev_ungrab(app.in_fds[k]);
        _ = c.close(app.in_fds[k]);
    }
    if (app.vmm_fd >= 0) _ = c.close(app.vmm_fd);
    pluginClose(app);
    for (0..9) |si| disconnectSlot(app, si);
    if (app.gpu) c.zgpu_shutdown();
    if (app.drm) |d| {
        _ = c.drmDropMaster(d.fd);
        _ = c.close(d.fd);
    }
}
