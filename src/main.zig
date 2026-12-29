const std = @import("std");
const builtin = @import("builtin");
const ghostty_vt = @import("ghostty-vt");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const pty_mod = @import("pty.zig");
const session_mod = @import("session.zig");
const url_detect = @import("url_detect.zig");
const workspace_mod = @import("workspace.zig");
const key_encoder = @import("key_encoder.zig");
const renderer_mod = @import("renderer.zig");
const notify_mod = @import("notify.zig");
const sanitize = @import("sanitize.zig");
const image_preview = @import("image_preview.zig");
const mouse = @import("mouse.zig");
const self_install = @import("self_install.zig");
const updater = @import("updater.zig");
const zarp_build = @import("zarp_build");

const sdl = renderer_mod.sdl;

var g_wakeup_event_type: u32 = 0;
var g_visible_pane_ids: [workspace_mod.MAX_PANES]std.atomic.Value(u64) = .{
    .init(0), .init(0), .init(0), .init(0),
};

/// Decodes PNG payloads for Ghostty's Kitty Graphics Protocol using SDL3's built-in PNG loader.
fn decodePngSdl(alloc: std.mem.Allocator, data: []const u8) ghostty_vt.sys.DecodeError!ghostty_vt.sys.Image {
    const io_stream = sdl.SDL_IOFromConstMem(data.ptr, data.len) orelse return error.InvalidData;
    const raw_surf = sdl.SDL_LoadPNG_IO(io_stream, true) orelse return error.InvalidData;
    defer sdl.SDL_DestroySurface(raw_surf);

    const rgba_surf = sdl.SDL_ConvertSurface(raw_surf, sdl.SDL_PIXELFORMAT_RGBA32) orelse return error.InvalidData;
    defer sdl.SDL_DestroySurface(rgba_surf);

    const w: u32 = @intCast(rgba_surf.*.w);
    const h: u32 = @intCast(rgba_surf.*.h);
    const row_bytes: usize = @as(usize, w) * 4;
    const out = try alloc.alloc(u8, row_bytes * h);
    const pitch: usize = @intCast(rgba_surf.*.pitch);
    const src_base: [*]const u8 = @ptrCast(rgba_surf.*.pixels);

    var y: usize = 0;
    while (y < h) : (y += 1) {
        @memcpy(out[y * row_bytes .. (y + 1) * row_bytes], src_base[y * pitch .. y * pitch + row_bytes]);
    }
    return .{ .width = w, .height = h, .data = out };
}

fn hasClipboardImage() bool {
    if (builtin.os.tag == .windows) {
        if (@import("pty_windows.zig").hasClipboardImage()) return true;
    }
    return sdl.SDL_HasClipboardData("image/png") or
        sdl.SDL_HasClipboardData("image/bmp") or
        sdl.SDL_HasClipboardData("image/tiff") or
        sdl.SDL_HasClipboardData("image/jpeg");
}

fn isSessionVisible(session_id: u64) bool {
    for (&g_visible_pane_ids) |*slot| {
        if (slot.load(.monotonic) == session_id) return true;
    }
    return false;
}

fn findSession(ws: *workspace_mod.Workspace, id: u64) ?*session_mod.Session {
    for (ws.tabs.items) |tab| {
        for (tab.panes.items) |p| {
            if (p.id == id) return p;
        }
    }
    return null;
}

/// Tells programs that asked for it (mode 1004) when their pane gets or loses the keyboard.
fn syncFocusReports(ws: *workspace_mod.Workspace, window: *sdl.SDL_Window, io: std.Io, focused_id: *u64) void {
    const has_focus = (sdl.SDL_GetWindowFlags(window) & sdl.SDL_WINDOW_INPUT_FOCUS) != 0;
    const now: ?*session_mod.Session = if (has_focus) ws.activeSession() else null;
    const id: u64 = if (now) |s| s.id else 0;
    if (id == focused_id.*) return;
    if (findSession(ws, focused_id.*)) |old| reportFocus(old, io, "\x1b[O");
    if (now) |s| reportFocus(s, io, "\x1b[I");
    focused_id.* = id;
}

fn reportFocus(sess: *session_mod.Session, io: std.Io, seq: []const u8) void {
    sess.mutex.lockUncancelable(io);
    const wanted = sess.terminal.modes.get(.focus_event);
    sess.mutex.unlock(io);
    if (wanted) sess.pty.write(seq) catch {};
}

/// How much larger than 100% text and buttons are drawn. On macOS the pixel density says it; on
/// Windows that is always 1 and the display scale says it.
fn uiScale(window: *sdl.SDL_Window) f32 {
    const scale = if (builtin.os.tag == .macos) sdl.SDL_GetWindowPixelDensity(window) else sdl.SDL_GetWindowDisplayScale(window);
    return @max(1.0, scale);
}

/// True when Alt and this key type a character in the layout of the user, such as `@`.
fn altTypesText(ev: sdl.SDL_KeyboardEvent) bool {
    if ((ev.mod & sdl.SDL_KMOD_ALT) == 0) return false;
    if (builtin.os.tag == .macos) return true;
    if ((ev.mod & sdl.SDL_KMOD_RALT) == 0) return false;
    // SDL calls AltGr "mode". A layout without it gives the same key with and without.
    const plain = sdl.SDL_GetKeyFromScancode(ev.scancode, sdl.SDL_KMOD_NONE, false);
    return sdl.SDL_GetKeyFromScancode(ev.scancode, sdl.SDL_KMOD_MODE, false) != plain;
}

fn syncVisiblePaneIds(ws: *workspace_mod.Workspace) void {
    const tab = ws.activeTab();
    for (&g_visible_pane_ids, 0..) |*slot, i| {
        const id: u64 = if (tab) |t|
            (if (i < t.panes.items.len) t.panes.items[i].id else 0)
        else
            0;
        slot.store(id, .monotonic);
    }
}

/// Called from background PTY reader threads whenever new shell bytes arrive.
fn onPtyWakeup(session_id: u64, throttled_bg: bool) void {
    if (!isSessionVisible(session_id) and throttled_bg) return;
    if (g_wakeup_event_type == 0) return;

    var ev: sdl.SDL_Event = std.mem.zeroes(sdl.SDL_Event);
    ev.type = g_wakeup_event_type;
    _ = sdl.SDL_PushEvent(&ev);
}

/// When Cmd+W was pressed last (see SDL_EVENT_WINDOW_CLOSE_REQUESTED).
var g_cmd_w_ms: i64 = -1000;
/// The key that is down was sent as a control code: the text that macOS makes of it is dropped.
var g_drop_key_text = false;

const MouseTrackState = struct {
    /// The place last sent to a program, and its pane.
    last: mouse.Pos = .{},
    last_pane_idx: usize = 0,
    held_btn: ?u8 = null,
    /// The pane that got the press. Its program gets the rest of the drag and the release,
    /// also when another tab shows by then.
    held_session_id: u64 = 0,
    /// The pointer went to another cell since the button went down in a program that reads the
    /// mouse.
    drag_started: bool = false,
    /// This drag made Claude Code stop following new output (see `holdViewForDrag`).
    view_held: bool = false,
    sel_pane_idx: usize = 0,
    sel_autoscroll: ghostty_vt.SelectionGesture.Autoscroll = .none,
    last_autoscroll_ms: i64 = 0,
    dragging_divider: ?usize = null,
    dragging_scrollbar: bool = false,
    dragging_sidebar_edge: bool = false,
    /// Distance from the edge of the sidebar to the pointer when the drag began.
    sidebar_grab_dx: f32 = 0,
    cursor_default: ?*sdl.SDL_Cursor = null,
    cursor_pointer: ?*sdl.SDL_Cursor = null,
    cursor_resize: ?*sdl.SDL_Cursor = null,
    cursor_is_pointer: bool = false,
    cursor_is_resize: bool = false,
    /// Wheel travel not yet turned into a whole step: in the terminal, and in lists and zoom.
    wheel_term: f32 = 0,
    wheel_list: f32 = 0,
};

/// The picture of the `[Image #N]` under the pointer. A worker thread finds and decodes the
/// file, so the window never waits for the disk; the main thread turns the result into a texture.
const ImagePreviewState = struct {
    active: bool = false,
    id: u32 = 0,
    pane_idx: usize = 0,
    /// Counts the hovers. A result of an older hover is dropped.
    gen: u32 = 0,
    last_col: i32 = -1,
    last_row: i32 = -1,
    last_pane: usize = 0,
    dirty: bool = false,
    temp: [512]u8 = undefined,
    temp_len: usize = 0,
    projects: [512]u8 = undefined,
    projects_len: usize = 0,
    mutex: std.Io.Mutex = .init,
    ready: ?*sdl.SDL_Surface = null,
    ready_gen: u32 = 0,
};

var g_img: ImagePreviewState = .{};

var g_update: updater.State = .{};
var g_update_dir: [600]u8 = undefined;
var g_update_dir_len: usize = 0;
/// The file that remembers which package the updater downloaded.
var g_update_record: [600]u8 = undefined;
var g_update_record_len: usize = 0;

/// How often a Zarp that stays open asks GitHub for a newer release.
const update_check_ms = 60 * 60 * 1000;

const UpdateJob = enum { clean_and_check, check, download, install, reveal };

fn updateWorker(io: std.Io, job: UpdateJob) void {
    const dir = g_update_dir[0..g_update_dir_len];
    const record = g_update_record[0..g_update_record_len];
    switch (job) {
        .clean_and_check, .check => if (updater.parseVersion(zarp_build.version)) |current| {
            if (job == .clean_and_check) updater.clean(io, record, current);
            updater.check(io, &g_update, current);
        },
        .download => updater.download(io, &g_update, dir, record),
        .install => updater.install(io, &g_update, dir, record),
        .reveal => updater.reveal(io, &g_update),
    }
    g_update.busy.store(false, .release);

    if (g_wakeup_event_type == 0) return;
    var ev: sdl.SDL_Event = std.mem.zeroes(sdl.SDL_Event);
    ev.type = g_wakeup_event_type;
    _ = sdl.SDL_PushEvent(&ev);
}

/// Starts a job of the updater on a worker thread, unless one runs already.
fn startUpdateJob(io: std.Io, job: UpdateJob) bool {
    if (g_update.busy.swap(true, .acq_rel)) return false;
    const before = g_update.get();
    switch (job) {
        .download => g_update.setPhase(.downloading),
        .install => g_update.setPhase(.installing),
        else => {},
    }
    if (std.Thread.spawn(.{ .stack_size = config.worker_stack_size }, updateWorker, .{ io, job })) |thread| {
        thread.detach();
        return true;
    } else |_| {
        g_update.status.store(before, .release);
        g_update.busy.store(false, .release);
        return false;
    }
}

/// What the user clicked the chip for: download the release, install it, or show the package that
/// they have to install.
fn onUpdateChipClick(io: std.Io) void {
    switch (g_update.get().phase) {
        .available, .failed => _ = startUpdateJob(io, .download),
        .ready => _ = startUpdateJob(io, .install),
        .manual => _ = startUpdateJob(io, .reveal),
        .idle, .downloading, .installing, .installed => {},
    }
}

/// Writes the chip of the updater for the renderer. Returns whether it changed.
fn syncUpdateChip(rend: *renderer_mod.Renderer) bool {
    const status = g_update.get();
    var buf: [48]u8 = undefined;
    var tag_buf: [24]u8 = undefined;
    const tag = status.version.tag(&tag_buf);
    const label: []const u8 = switch (status.phase) {
        .idle => "",
        .available => std.fmt.bufPrint(&buf, "Update {s}", .{tag}) catch "",
        .downloading => std.fmt.bufPrint(&buf, "Downloading {s}...", .{tag}) catch "",
        // It ends what runs in the tabs: the label says that before the click.
        .ready => std.fmt.bufPrint(&buf, "Install {s} and restart", .{tag}) catch "",
        .manual => std.fmt.bufPrint(&buf, "Install {s}", .{tag}) catch "",
        .installing, .installed => std.fmt.bufPrint(&buf, "Installing {s}...", .{tag}) catch "",
        .failed => "Update failed - retry",
    };
    const clickable = switch (status.phase) {
        .available, .ready, .manual, .failed => true,
        .idle, .downloading, .installing, .installed => false,
    };
    if (clickable == rend.update_clickable and std.mem.eql(u8, label, rend.update_label_buf[0..rend.update_label_len])) return false;
    @memcpy(rend.update_label_buf[0..label.len], label);
    rend.update_label_len = label.len;
    rend.update_clickable = clickable;
    return true;
}

/// The longest side a decoded preview keeps. A larger picture is shrunk on the worker.
const image_preview_max_side = 1600;

const ImageJob = struct {
    io: std.Io,
    gen: u32,
    id: u32,
    cwd: [512]u8,
    cwd_len: usize,
};

fn loadImagePreview(job: *const ImageJob) ?*sdl.SDL_Surface {
    var path_buf: [1024]u8 = undefined;
    const path = image_preview.resolve(job.io, .{
        .temp = g_img.temp[0..g_img.temp_len],
        .projects = g_img.projects[0..g_img.projects_len],
    }, job.cwd[0..job.cwd_len], job.id, path_buf[0 .. path_buf.len - 1]) orelse return null;
    path_buf[path.len] = 0;

    const stream = sdl.SDL_IOFromFile(@ptrCast(&path_buf), "rb") orelse return null;
    const raw: *sdl.SDL_Surface = sdl.SDL_LoadPNG_IO(stream, true) orelse return null;
    const longest = @max(raw.w, raw.h);
    if (longest <= image_preview_max_side) return raw;

    defer sdl.SDL_DestroySurface(raw);
    const w = @max(1, @divTrunc(raw.w * image_preview_max_side, longest));
    const h = @max(1, @divTrunc(raw.h * image_preview_max_side, longest));
    return sdl.SDL_ScaleSurface(raw, w, h, sdl.SDL_SCALEMODE_LINEAR);
}

fn imagePreviewWorker(job: ImageJob) void {
    const surf = loadImagePreview(&job);
    g_img.mutex.lockUncancelable(job.io);
    if (g_img.ready) |old| sdl.SDL_DestroySurface(old);
    g_img.ready = surf;
    g_img.ready_gen = job.gen;
    g_img.mutex.unlock(job.io);

    if (g_wakeup_event_type == 0) return;
    var ev: sdl.SDL_Event = std.mem.zeroes(sdl.SDL_Event);
    ev.type = g_wakeup_event_type;
    _ = sdl.SDL_PushEvent(&ev);
}

/// Hides the preview and drops the one on its way.
fn clearImagePreview(rend: *renderer_mod.Renderer) void {
    g_img.last_col = -1;
    g_img.last_row = -1;
    if (!g_img.active) return;
    g_img.active = false;
    g_img.gen +%= 1;
    g_img.dirty = true;
    rend.clearImagePreview();
}

/// Follows the pointer: over an `[Image #N]` it starts the preview, off it the preview ends.
/// Returns whether the pointer is on one.
fn updateImageHover(
    ws: *workspace_mod.Workspace,
    rend: *renderer_mod.Renderer,
    io: std.Io,
    mx: f32,
    my: f32,
    busy: bool,
) bool {
    const blocked = busy or ws.history_palette_open or ws.cmd_palette_open or ws.branch_picker_open or
        ws.color_picker_target != .none or g_img.temp_len == 0;
    const tab = ws.activeTab();
    const pidx_opt: ?usize = if (blocked or tab == null) null else rend.paneIndexAt(mx, my);
    const pidx = pidx_opt orelse {
        clearImagePreview(rend);
        return false;
    };
    if (pidx >= tab.?.panes.items.len or pidx >= rend.layout.pane_count or !rend.layout.panes[pidx].grid_rect.contains(mx, my)) {
        clearImagePreview(rend);
        return false;
    }

    const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mx, my);
    if (cell.col == g_img.last_col and cell.row == g_img.last_row and pidx == g_img.last_pane) return g_img.active;

    const sess = tab.?.panes.items[pidx];
    const tag = sess.imageTagAtViewportCell(cell.col, cell.row) orelse {
        clearImagePreview(rend);
        g_img.last_col = cell.col;
        g_img.last_row = cell.row;
        g_img.last_pane = pidx;
        return false;
    };
    g_img.last_col = cell.col;
    g_img.last_row = cell.row;
    g_img.last_pane = pidx;
    if (g_img.active and g_img.id == tag.id and g_img.pane_idx == pidx) return true;

    rend.clearImagePreview();
    g_img.active = true;
    g_img.id = tag.id;
    g_img.pane_idx = pidx;
    g_img.gen +%= 1;
    g_img.dirty = true;

    var job: ImageJob = .{ .io = io, .gen = g_img.gen, .id = tag.id, .cwd = undefined, .cwd_len = 0 };
    sess.mutex.lockUncancelable(io);
    job.cwd_len = @min(sess.cwd_len, job.cwd.len);
    @memcpy(job.cwd[0..job.cwd_len], sess.cwd[0..job.cwd_len]);
    sess.mutex.unlock(io);

    if (std.Thread.spawn(.{ .stack_size = config.worker_stack_size }, imagePreviewWorker, .{job})) |thread| {
        thread.detach();
    } else |_| {
        g_img.active = false;
    }
    return true;
}

/// Takes the picture the worker decoded and hands it to the renderer. Returns whether the
/// window must draw again.
fn pollImagePreview(rend: *renderer_mod.Renderer, io: std.Io) bool {
    g_img.mutex.lockUncancelable(io);
    const surf = g_img.ready;
    const gen = g_img.ready_gen;
    g_img.ready = null;
    g_img.mutex.unlock(io);

    const redraw = g_img.dirty;
    g_img.dirty = false;
    const ready = surf orelse return redraw;
    defer sdl.SDL_DestroySurface(ready);
    if (!g_img.active or gen != g_img.gen) return redraw;

    const tex = sdl.SDL_CreateTextureFromSurface(rend.sdl_renderer, ready) orelse return redraw;
    _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
    rend.setImagePreview(tex, @floatFromInt(ready.w), @floatFromInt(ready.h));
    return true;
}

/// Answers `zarp --version`. The updater asks this of a new version before the user can install it.
fn answerVersion(init: std.process.Init) bool {
    var args = init.minimal.args.iterateAllocator(init.gpa) catch return false;
    defer args.deinit();
    _ = args.skip();
    if (!std.mem.eql(u8, args.next() orelse return false, "--version")) return false;
    std.Io.File.stdout().writeStreamingAll(init.io, self_install.version_prefix ++ zarp_build.version ++ "\n") catch {};
    return true;
}

pub fn main(init: std.process.Init) !void {
    if (answerVersion(init)) return;
    const gpa = init.gpa;
    const io = init.io;

    pty_mod.initProcessEnv(gpa, init.environ_map);
    ghostty_vt.sys.decode_png = &decodePngSdl;

    // Do not hijack SIGINT/SIGTERM inside SDL so forked shells inherit clean default signals.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    // A held key repeats, as terminals do, instead of opening the menu of accents.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_MAC_PRESS_AND_HOLD, "0");
    // Cmd+W closes a pane, and the menu of SDL also asks to close the window: Zarp decides.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0");

    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_EVENTS)) {
        std.log.err("SDL_Init failed: {s}", .{sdl.SDL_GetError()});
        return error.SdlInitFailed;
    }
    defer sdl.SDL_Quit();

    g_wakeup_event_type = sdl.SDL_RegisterEvents(1);

    const win_flags: sdl.SDL_WindowFlags = sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY;
    const window = sdl.SDL_CreateWindow("Zarp", 1360, 840, win_flags) orelse {
        std.log.err("SDL_CreateWindow failed: {s}", .{sdl.SDL_GetError()});
        return error.CreateWindowFailed;
    };
    defer sdl.SDL_DestroyWindow(window);

    // Apply flat minimalist embedded PNG icon to window titlebar & taskbar (Windows + macOS)
    const app_icon_bytes = @embedFile("app_icon_png");
    if (sdl.SDL_IOFromConstMem(app_icon_bytes.ptr, app_icon_bytes.len)) |icon_io| {
        if (sdl.SDL_LoadPNG_IO(icon_io, true)) |icon_surf| {
            _ = sdl.SDL_SetWindowIcon(window, icon_surf);
            sdl.SDL_DestroySurface(icon_surf);
        }
    }

    const sdl_renderer = sdl.SDL_CreateRenderer(window, null) orelse {
        std.log.err("SDL_CreateRenderer failed: {s}", .{sdl.SDL_GetError()});
        return error.CreateRendererFailed;
    };
    defer sdl.SDL_DestroyRenderer(sdl_renderer);

    _ = sdl.SDL_SetRenderVSync(sdl_renderer, 1);
    _ = sdl.SDL_StartTextInput(window);
    defer _ = sdl.SDL_StopTextInput(window);

    var rend = try renderer_mod.Renderer.init(gpa, sdl_renderer);
    defer rend.deinit();

    // After an update: the workspace below saved its tabs and let go of them, and this window is
    // still there, so the new version opens them and comes to the front.
    defer updater.finish(io, &g_update);

    var ws = try workspace_mod.Workspace.init(io, gpa, init.environ_map, &onPtyWakeup);

    // Updates: a release build asks GitHub at start and then every hour, on a worker thread.
    // `ZARP_NO_UPDATE_CHECK` turns it off.
    const update_checks = updater.parseVersion(zarp_build.version) != null and init.environ_map.get("ZARP_NO_UPDATE_CHECK") == null;
    if (std.fmt.bufPrint(&g_update_dir, "{s}" ++ std.fs.path.sep_str ++ "Downloads", .{config.AppConfig.homeDir(init.environ_map)})) |dir| {
        g_update_dir_len = dir.len;
    } else |_| {}
    if (config.AppConfig.configDirPath(gpa, init.environ_map)) |cfg_dir| {
        defer gpa.free(cfg_dir);
        if (std.fmt.bufPrint(&g_update_record, "{s}" ++ std.fs.path.sep_str ++ "update_package.txt", .{cfg_dir})) |path| {
            g_update_record_len = path.len;
        } else |_| {}
    } else |_| {}
    var last_update_check_ms: i64 = session_mod.nowMs(io);
    // Only the Zarp that has the tabs removes the files of old updates: another one may be in the
    // middle of an update.
    if (update_checks) _ = startUpdateJob(io, if (ws.owns_state) .clean_and_check else .check);

    if (image_preview.tempRoot(init.environ_map, &g_img.temp)) |root| g_img.temp_len = root.len;
    if (std.fmt.bufPrint(&g_img.projects, "{s}" ++ std.fs.path.sep_str ++ ".claude" ++ std.fs.path.sep_str ++ "projects", .{config.AppConfig.homeDir(init.environ_map)})) |dir| {
        g_img.projects_len = dir.len;
    } else |_| {}
    defer ws.deinit();

    var notifier = notify_mod.Notifier.init(window);
    defer notifier.deinit();

    var fb_w: c_int = 1360;
    var fb_h: c_int = 840;
    _ = sdl.SDL_GetWindowSizeInPixels(window, &fb_w, &fb_h);
    var dpi_scale: f32 = uiScale(window);

    const initial_layout = rend.computeLayout(&ws, fb_w, fb_h, dpi_scale);
    try ws.restoreOrInitTabs(initial_layout.cols, initial_layout.rows);
    syncVisiblePaneIds(&ws);

    var running = true;
    var needs_redraw = true;
    var mouse_x: f32 = -1;
    var mouse_y: f32 = -1;
    var dragging_selection = false;
    var sel_repair_pending = false;
    var mouse_waits = false;
    var status_anim = false;
    var was_hidden = false;
    var idle_ticks: u32 = 0;
    var last_status_anim_ms: i64 = 0;
    var mouse_track: MouseTrackState = .{
        .cursor_default = sdl.SDL_CreateSystemCursor(sdl.SDL_SYSTEM_CURSOR_DEFAULT),
        .cursor_pointer = sdl.SDL_CreateSystemCursor(sdl.SDL_SYSTEM_CURSOR_POINTER),
        .cursor_resize = sdl.SDL_CreateSystemCursor(sdl.SDL_SYSTEM_CURSOR_EW_RESIZE),
    };
    defer {
        if (mouse_track.cursor_default) |c| sdl.SDL_DestroyCursor(c);
        if (mouse_track.cursor_pointer) |c| sdl.SDL_DestroyCursor(c);
        if (mouse_track.cursor_resize) |c| sdl.SDL_DestroyCursor(c);
    }
    var last_click_ms: i64 = 0;
    var last_click_tab_id: u64 = 0;
    var last_tick_ms: i64 = session_mod.nowMs(io);
    var focused_session_id: u64 = 0;

    while (running) {
        const now = session_mod.nowMs(io);

        const wait_ms: i32 = if (needs_redraw)
            0
        else if (sel_repair_pending or mouse_waits or (dragging_selection and mouse_track.sel_autoscroll != .none))
            16
        else if (ws.hovered_tab_id != 0 or ws.dragging_tab_id != 0 or ws.dragging_group_id != 0)
            32
        else if (status_anim)
            renderer_mod.status_anim_ms
        else
            250;
        var ev: sdl.SDL_Event = undefined;
        if (sdl.SDL_WaitEventTimeout(&ev, wait_ms)) {
            while (true) {
                if (handleEvent(
                    &ev,
                    window,
                    &ws,
                    &rend,
                    gpa,
                    io,
                    &fb_w,
                    &fb_h,
                    &dpi_scale,
                    &mouse_x,
                    &mouse_y,
                    &dragging_selection,
                    &mouse_track,
                    &last_click_ms,
                    &last_click_tab_id,
                    &running,
                )) {
                    needs_redraw = true;
                }
                if (!sdl.SDL_PollEvent(&ev)) break;
            }
        }

        if (!running) break;

        // Flush any pending OSC 52 / Kitty clipboard writes emitted by TUIs (e.g. Claude Code)
        // Also finish selection repairs that wait for a TUI redraw to end, and send the mouse
        // events that wait for the end of a scroll.
        sel_repair_pending = false;
        mouse_waits = false;
        for (ws.tabs.items) |tab| {
            for (tab.panes.items) |p| {
                if (p.takePendingClipboard()) |clip_txt| {
                    defer gpa.free(clip_txt);
                    // Only the tab in front of the user, with the window in use, may set the
                    // clipboard. Output of a background tab is dropped.
                    const focused = (sdl.SDL_GetWindowFlags(window) & sdl.SDL_WINDOW_INPUT_FOCUS) != 0;
                    if (focused and tab.id == ws.active_tab_id) {
                        _ = sdl.SDL_SetClipboardText(clip_txt.ptr);
                    }
                }
                if (p.tickSelectionRepair()) sel_repair_pending = true;
                if (p.tickMouse()) mouse_waits = true;
                p.tickDraftRestore();
            }
        }

        syncVisiblePaneIds(&ws);

        const now2 = session_mod.nowMs(io);

        // Smooth edge autoscroll while dragging a text selection past top/bottom of the terminal
        if (dragging_selection and mouse_track.sel_autoscroll != .none and (now2 - mouse_track.last_autoscroll_ms) >= 28) {
            mouse_track.last_autoscroll_ms = now2;
            if (ws.activeTab()) |tab| {
                if (tab.panes.items.len > 0 and rend.layout.pane_count > 0) {
                    const pidx = @min(mouse_track.sel_pane_idx, @min(tab.panes.items.len - 1, rend.layout.pane_count - 1));
                    const pl = rend.layout.panes[pidx];
                    const pos = selectionGridPos(pl, rend.layout, mouse_x, mouse_y);
                    const outside_px: f32 = if (mouse_y < pl.grid_rect.y)
                        pl.grid_rect.y - mouse_y
                    else if (mouse_y > pl.grid_rect.y + pl.grid_rect.h)
                        mouse_y - (pl.grid_rect.y + pl.grid_rect.h)
                    else
                        0.0;
                    const outside_rows: usize = @intFromFloat(@floor(outside_px / @max(1.0, rend.layout.cell_h)));
                    const steps: usize = std.math.clamp(1 + outside_rows / 2, 1, 4);
                    const mod_now = sdl.SDL_GetModState();
                    const rect_sel = (builtin.os.tag != .macos) and ((mod_now & sdl.SDL_KMOD_ALT) != 0);
                    if (tab.panes.items[pidx].autoscrollSelectionTick(
                        pos.col,
                        pos.row,
                        pos.rel_x,
                        pos.rel_y,
                        pos.cell_w_u32,
                        pos.screen_h_u32,
                        rect_sel,
                        steps,
                    )) {
                        needs_redraw = true;
                    }
                }
            }
        }

        if (now2 - last_tick_ms >= 400) {
            last_tick_ms = now2;
            ws.tick();
            if (ws.pending_notify) {
                ws.pending_notify = false;
                const unfocused = (sdl.SDL_GetWindowFlags(window) & sdl.SDL_WINDOW_INPUT_FOCUS) == 0;
                if (ws.pending_notify_from_bg or unfocused) {
                    notifier.send(
                        window,
                        ws.pending_notify_title[0..ws.pending_notify_title_len],
                        ws.pending_notify_body[0..ws.pending_notify_body_len],
                        now2,
                    );
                }
            }
            // The tick redraws for the cursor blink and for what it refreshed (branch, state).
            // A window without the keyboard does not blink: every fifth tick is enough there.
            // Output of a shell still redraws at once.
            idle_ticks +%= 1;
            if (rend.window_focused or idle_ticks % 5 == 0) needs_redraw = true;
        }

        const focused_now = (sdl.SDL_GetWindowFlags(window) & sdl.SDL_WINDOW_INPUT_FOCUS) != 0;
        if (focused_now != rend.window_focused) {
            rend.window_focused = focused_now;
            needs_redraw = true;
        }

        const layout = rend.computeLayout(&ws, fb_w, fb_h, dpi_scale);
        if (ws.activeTab()) |tab| {
            const cw_px: u32 = @intFromFloat(@round(layout.cell_w));
            const ch_px: u32 = @intFromFloat(@round(layout.cell_h));
            for (tab.panes.items, 0..) |p, pi| {
                if (pi < layout.pane_count) {
                    p.resize(layout.panes[pi].cols, layout.panes[pi].rows, cw_px, ch_px);
                }
                if (p.dirty.load(.acquire)) needs_redraw = true;
            }
        } else {
            running = false;
            break;
        }

        if (ws.hovered_tab_id != 0 and (now2 - ws.hover_start_ms) >= 240 and (now2 - ws.hover_start_ms) < 360) {
            needs_redraw = true;
        }

        // The sidebar animates the tabs that work or wait for the user: redraw at its pace, only
        // while one does and the sidebar shows.
        if (pollImagePreview(&rend, io)) needs_redraw = true;

        if (update_checks and now2 - last_update_check_ms >= update_check_ms and startUpdateJob(io, .check)) {
            last_update_check_ms = now2;
        }
        if (syncUpdateChip(&rend)) needs_redraw = true;
        if (g_update.get().phase == .installed) break;
        syncFocusReports(&ws, window, io, &focused_session_id);

        status_anim = ws.cfg.sidebar_visible and !was_hidden and anyTabAnimates(&ws);
        if (status_anim and now2 - last_status_anim_ms >= renderer_mod.status_anim_ms) {
            last_status_anim_ms = now2;
            needs_redraw = true;
        }

        // A window nobody can see is not drawn: a minimized Zarp costs no GPU and almost no CPU.
        // The shells keep running and their output is kept; the first frame after it shows
        // again draws it.
        const window_hidden = (sdl.SDL_GetWindowFlags(window) & (sdl.SDL_WINDOW_MINIMIZED | sdl.SDL_WINDOW_HIDDEN)) != 0;
        if (window_hidden) {
            needs_redraw = false;
            was_hidden = true;
        } else if (was_hidden) {
            was_hidden = false;
            needs_redraw = true;
        }

        if (needs_redraw) {
            const atlas_gen = rend.atlas.generation;
            rend.renderFrame(&ws, fb_w, fb_h, dpi_scale, mouse_x, mouse_y, now);
            // The glyph atlas was rebuilt while this frame was drawn: the glyphs drawn before
            // that point to places that no longer hold them. Draw once more.
            needs_redraw = rend.atlas.generation != atlas_gen;
        }
    }
}

fn handleEvent(
    ev: *const sdl.SDL_Event,
    window: *sdl.SDL_Window,
    ws: *workspace_mod.Workspace,
    rend: *renderer_mod.Renderer,
    gpa: std.mem.Allocator,
    io: std.Io,
    fb_w: *c_int,
    fb_h: *c_int,
    dpi_scale: *f32,
    mouse_x: *f32,
    mouse_y: *f32,
    dragging_selection: *bool,
    mouse_track: *MouseTrackState,
    last_click_ms: *i64,
    last_click_tab_id: *u64,
    running: *bool,
) bool {
    if (ev.type == g_wakeup_event_type) return true;

    // Typing, a click, the wheel or the pointer leaving the window end the picture preview.
    switch (ev.type) {
        sdl.SDL_EVENT_KEY_DOWN,
        sdl.SDL_EVENT_MOUSE_BUTTON_DOWN,
        sdl.SDL_EVENT_MOUSE_WHEEL,
        sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE,
        sdl.SDL_EVENT_WINDOW_FOCUS_LOST,
        => clearImagePreview(rend),
        else => {},
    }

    switch (ev.type) {
        sdl.SDL_EVENT_QUIT, sdl.SDL_EVENT_WINDOW_CLOSE_REQUESTED => {
            // The key was handled above as "close the pane"; this is the echo of the menu.
            if (ev.type == sdl.SDL_EVENT_WINDOW_CLOSE_REQUESTED and
                session_mod.nowMs(io) - g_cmd_w_ms < 500) return false;
            ws.saveStateAtomic();
            running.* = false;
            return false;
        },

        sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
        sdl.SDL_EVENT_WINDOW_RESIZED,
        sdl.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
        sdl.SDL_EVENT_WINDOW_EXPOSED,
        => {
            _ = sdl.SDL_GetWindowSizeInPixels(window, fb_w, fb_h);
            const new_scale = uiScale(window);
            if (@abs(new_scale - dpi_scale.*) > 0.01) {
                dpi_scale.* = new_scale;
                rend.atlas.resetAtlas();
                rend.cached_term_px = 0;
            }
            return true;
        },

        sdl.SDL_EVENT_TEXT_INPUT => {
            const raw_ptr = ev.text.text;
            if (raw_ptr == null) return false;
            const txt = std.mem.span(raw_ptr);
            if (txt.len == 0) return false;
            // Control keys (Ctrl+C, Enter, Tab, Esc) are encoded in SDL_EVENT_KEY_DOWN;
            // never forward raw ASCII control bytes from TEXT_INPUT (prevents double ^C on macOS).
            if (txt.len == 1 and txt[0] < 0x20) return false;
            if (g_drop_key_text) {
                g_drop_key_text = false;
                return false;
            }

            if (ws.cmd_palette_open) {
                appendTextToBuf(&ws.cmd_query, &ws.cmd_query_len, txt);
                ws.refreshCommandPalette();
                return true;
            }
            if (ws.branch_picker_open) {
                appendTextToBuf(&ws.branch_query, &ws.branch_query_len, txt);
                ws.refreshBranchFilter();
                return true;
            }
            if (ws.history_palette_open) {
                appendTextToBuf(&ws.history_query, &ws.history_query_len, txt);
                ws.refreshHistoryPalette();
                return true;
            }
            if (ws.edit_mode != .none) {
                ws.edit_line.insert(editBuf(ws), &ws.edit_len, txt);
                return true;
            }
            if (ws.search_focused) {
                appendTextToBuf(&ws.search_query, &ws.search_len, txt);
                ws.sidebar_scroll_y = 0;
                return true;
            }
            if (ws.activeSession()) |active| {
                // Option+Space types a no-break space on macOS. After Option+1 (`|`) it slips in
                // easily, and the shell takes it as a part of the next word.
                active.writeInput(if (std.mem.eql(u8, txt, "\xc2\xa0")) " " else txt);
            }
            return true;
        },

        sdl.SDL_EVENT_KEY_DOWN => {
            const key = ev.key.key;
            const mod = ev.key.mod;
            const ctrl = (mod & sdl.SDL_KMOD_CTRL) != 0;
            const alt = (mod & sdl.SDL_KMOD_ALT) != 0;
            const shift = (mod & sdl.SDL_KMOD_SHIFT) != 0;
            const gui = (mod & sdl.SDL_KMOD_GUI) != 0;
            const is_macos = (builtin.os.tag == .macos);
            const app_mod = if (is_macos) gui else (ctrl and shift);
            g_drop_key_text = false;

            // Live Ctrl/Cmd hover underline when pressing modifier over a URL
            if (key == sdl.SDLK_LCTRL or key == sdl.SDLK_RCTRL or key == sdl.SDLK_LGUI or key == sdl.SDLK_RGUI) {
                return updateHoveredLink(ws, rend, mouse_x.*, mouse_y.*, mouse_track);
            }

            // Dismiss open color popover on Escape
            if (ws.color_picker_target != .none and key == sdl.SDLK_ESCAPE) {
                ws.color_picker_target = .none;
                return true;
            }

            // 0. Warp-style Git Branch Switcher Popover modal
            if (ws.branch_picker_open) {
                const total = ws.branchTotalRows();
                switch (key) {
                    sdl.SDLK_ESCAPE => {
                        ws.branch_picker_open = false;
                        return true;
                    },
                    sdl.SDLK_UP => {
                        if (total > 0) {
                            ws.branch_selected_idx = if (ws.branch_selected_idx == 0)
                                total - 1
                            else
                                ws.branch_selected_idx - 1;
                            ws.ensureBranchSelectedVisible(8);
                        }
                        return true;
                    },
                    sdl.SDLK_DOWN => {
                        if (total > 0) {
                            ws.branch_selected_idx = (ws.branch_selected_idx + 1) % total;
                            ws.ensureBranchSelectedVisible(8);
                        }
                        return true;
                    },
                    sdl.SDLK_P => {
                        if (ctrl and total > 0) {
                            ws.branch_selected_idx = if (ws.branch_selected_idx == 0)
                                total - 1
                            else
                                ws.branch_selected_idx - 1;
                            ws.ensureBranchSelectedVisible(8);
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_N => {
                        if (ctrl and total > 0) {
                            ws.branch_selected_idx = (ws.branch_selected_idx + 1) % total;
                            ws.ensureBranchSelectedVisible(8);
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_V => {
                        if ((if (is_macos) gui else ctrl) and !alt) {
                            pasteClipboardIntoBuf(&ws.branch_query, &ws.branch_query_len);
                            ws.refreshBranchFilter();
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_BACKSPACE => {
                        if (ctrl) {
                            ws.branch_query_len = 0;
                        } else {
                            popUtf8Char(&ws.branch_query, &ws.branch_query_len);
                        }
                        ws.refreshBranchFilter();
                        return true;
                    },
                    sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => {
                        if (total > 0 and ws.branch_selected_idx < total) {
                            acceptBranchPickerRow(ws, ws.branch_selected_idx);
                        } else {
                            ws.branch_picker_open = false;
                        }
                        return true;
                    },
                    else => return false,
                }
            }

            // 0a. Ctrl+P Project Commands & Memory Palette modal
            if (ws.cmd_palette_open) {
                const save_mod = if (is_macos) gui else ctrl;
                if (save_mod and !alt and key == sdl.SDLK_S) {
                    if (ws.cmd_query_len > 0) {
                        _ = ws.pinTypedCommand();
                    } else if (ws.cmd_count > 0 and ws.cmd_selected_idx < ws.cmd_count) {
                        var cwd_buf: [512]u8 = undefined;
                        const cwd = ws.activeCwdCopy(&cwd_buf);
                        const item = ws.cmd_results[ws.cmd_selected_idx];
                        if (item.source.isPinned()) {
                            _ = ws.commands.unpin(cwd, item.cmd);
                        } else {
                            ws.commands.pin(cwd, item.label, item.cmd);
                        }
                        ws.refreshCommandPalette();
                    }
                    return true;
                }
                switch (key) {
                    sdl.SDLK_ESCAPE => {
                        ws.cmd_palette_open = false;
                        return true;
                    },
                    sdl.SDLK_UP => {
                        if (ws.cmd_count > 0) {
                            ws.cmd_selected_idx = if (ws.cmd_selected_idx == 0)
                                ws.cmd_count - 1
                            else
                                ws.cmd_selected_idx - 1;
                        }
                        return true;
                    },
                    sdl.SDLK_DOWN => {
                        if (ws.cmd_count > 0) {
                            ws.cmd_selected_idx = (ws.cmd_selected_idx + 1) % ws.cmd_count;
                        }
                        return true;
                    },
                    sdl.SDLK_P => {
                        if (ctrl and ws.cmd_count > 0) {
                            ws.cmd_selected_idx = if (ws.cmd_selected_idx == 0)
                                ws.cmd_count - 1
                            else
                                ws.cmd_selected_idx - 1;
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_N => {
                        if (ctrl and ws.cmd_count > 0) {
                            ws.cmd_selected_idx = (ws.cmd_selected_idx + 1) % ws.cmd_count;
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_V => {
                        if ((if (is_macos) gui else ctrl) and !alt) {
                            pasteClipboardIntoBuf(&ws.cmd_query, &ws.cmd_query_len);
                            ws.refreshCommandPalette();
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_DELETE => {
                        if (ws.cmd_count > 0 and ws.cmd_selected_idx < ws.cmd_count) {
                            const item = ws.cmd_results[ws.cmd_selected_idx];
                            if (item.source.isPinned()) {
                                var cwd_buf: [512]u8 = undefined;
                                const cwd = ws.activeCwdCopy(&cwd_buf);
                                _ = ws.commands.unpin(cwd, item.cmd);
                                ws.refreshCommandPalette();
                                return true;
                            }
                        }
                        return false;
                    },
                    sdl.SDLK_BACKSPACE => {
                        if (ctrl) {
                            ws.cmd_query_len = 0;
                        } else {
                            popUtf8Char(&ws.cmd_query, &ws.cmd_query_len);
                        }
                        ws.refreshCommandPalette();
                        return true;
                    },
                    sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => {
                        if (ws.cmd_count > 0 and ws.cmd_selected_idx < ws.cmd_count) {
                            acceptCommandPaletteItem(ws, ws.cmd_selected_idx, !shift);
                        } else {
                            ws.cmd_palette_open = false;
                        }
                        return true;
                    },
                    else => return false,
                }
            }

            // 0b. Ctrl+R Fuzzy Command History Palette modal
            if (ws.history_palette_open) {
                const pin_mod = if (is_macos) gui else ctrl;
                if (pin_mod and !alt and key == sdl.SDLK_S) {
                    if (ws.history_count > 0 and ws.history_selected_idx < ws.history_count) {
                        var cwd_buf: [512]u8 = undefined;
                        const cwd = ws.activeCwdCopy(&cwd_buf);
                        _ = ws.commands.togglePin(cwd, ws.history_results[ws.history_selected_idx].cmd);
                    }
                    return true;
                }
                if (ctrl and !alt and !shift and key == sdl.SDLK_R) {
                    if (ws.history_count > 1) {
                        ws.history_selected_idx = (ws.history_selected_idx + 1) % ws.history_count;
                    }
                    return true;
                }
                switch (key) {
                    sdl.SDLK_ESCAPE => {
                        ws.history_palette_open = false;
                        return true;
                    },
                    sdl.SDLK_TAB => {
                        ws.history_project_only = !ws.history_project_only;
                        ws.refreshHistoryPalette();
                        return true;
                    },
                    sdl.SDLK_UP => {
                        if (ws.history_count > 0) {
                            ws.history_selected_idx = if (ws.history_selected_idx == 0)
                                ws.history_count - 1
                            else
                                ws.history_selected_idx - 1;
                        }
                        return true;
                    },
                    sdl.SDLK_DOWN => {
                        if (ws.history_count > 0) {
                            ws.history_selected_idx = (ws.history_selected_idx + 1) % ws.history_count;
                        }
                        return true;
                    },
                    sdl.SDLK_P => {
                        if (ctrl and ws.history_count > 0) {
                            ws.history_selected_idx = if (ws.history_selected_idx == 0)
                                ws.history_count - 1
                            else
                                ws.history_selected_idx - 1;
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_N => {
                        if (ctrl and ws.history_count > 0) {
                            ws.history_selected_idx = (ws.history_selected_idx + 1) % ws.history_count;
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_V => {
                        if ((if (is_macos) gui else ctrl) and !alt) {
                            pasteClipboardIntoBuf(&ws.history_query, &ws.history_query_len);
                            ws.refreshHistoryPalette();
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_BACKSPACE => {
                        if (ctrl) {
                            ws.history_query_len = 0;
                        } else {
                            popUtf8Char(&ws.history_query, &ws.history_query_len);
                        }
                        ws.refreshHistoryPalette();
                        return true;
                    },
                    sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => {
                        if (ws.history_count > 0 and ws.history_selected_idx < ws.history_count) {
                            acceptHistoryPaletteItem(ws, ws.history_selected_idx, !shift);
                        } else {
                            ws.history_palette_open = false;
                        }
                        return true;
                    },
                    else => return false,
                }
            }

            // 1. Inline Tab Rename (`F2`) or Tag Edit (`F3`) mode: a normal one-line text field
            //    (caret moves with arrows/Home/End, Shift selects, Ctrl works by word).
            if (ws.edit_mode != .none) {
                const buf = editBuf(ws);
                const word = if (is_macos) alt else ctrl;
                const cmd = if (is_macos) gui else ctrl; // clipboard + select all
                const st = &ws.edit_line;
                switch (key) {
                    sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => commitEdit(ws),
                    sdl.SDLK_ESCAPE => {
                        ws.edit_mode = .none;
                        ws.edit_tab_id = 0;
                    },
                    sdl.SDLK_LEFT => if (is_macos and gui) st.home(shift) else st.left(buf, word, shift),
                    sdl.SDLK_RIGHT => if (is_macos and gui) st.end(ws.edit_len, shift) else st.right(buf, ws.edit_len, word, shift),
                    sdl.SDLK_HOME, sdl.SDLK_UP => st.home(shift),
                    sdl.SDLK_END, sdl.SDLK_DOWN => st.end(ws.edit_len, shift),
                    sdl.SDLK_BACKSPACE => if (is_macos and gui) st.deleteToStart(buf, &ws.edit_len) else st.deleteBackward(buf, &ws.edit_len, word),
                    sdl.SDLK_DELETE => st.deleteForward(buf, &ws.edit_len, word),
                    sdl.SDLK_A => {
                        if (!cmd or alt) return false;
                        st.selectAll(ws.edit_len);
                    },
                    sdl.SDLK_C, sdl.SDLK_X => {
                        if (!cmd or alt or !st.hasSelection()) return false;
                        var clip: [129]u8 = undefined;
                        const sel = buf[st.selStart()..st.selEnd()];
                        @memcpy(clip[0..sel.len], sel);
                        clip[sel.len] = 0;
                        _ = sdl.SDL_SetClipboardText(&clip);
                        if (key == sdl.SDLK_X) _ = st.deleteSelection(buf, &ws.edit_len);
                    },
                    sdl.SDLK_V => {
                        if (!cmd or alt) return false;
                        const raw = sdl.SDL_GetClipboardText();
                        if (raw == null) return true;
                        defer sdl.SDL_free(raw);
                        st.insert(buf, &ws.edit_len, std.mem.span(raw));
                    },
                    else => return false,
                }
                return true;
            }

            // 2. Sidebar Search input mode
            if (ws.search_focused) {
                switch (key) {
                    sdl.SDLK_ESCAPE => {
                        ws.search_focused = false;
                        ws.search_len = 0;
                        return true;
                    },
                    sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => {
                        for (ws.tabs.items) |t| {
                            if (ws.matchesSearch(t)) {
                                ws.selectTab(t.id);
                                break;
                            }
                        }
                        ws.search_focused = false;
                        return true;
                    },
                    sdl.SDLK_V => {
                        if ((if (is_macos) gui else ctrl) and !alt) {
                            pasteClipboardIntoBuf(&ws.search_query, &ws.search_len);
                            ws.sidebar_scroll_y = 0;
                            return true;
                        }
                        return false;
                    },
                    sdl.SDLK_BACKSPACE => {
                        if (ctrl) {
                            ws.search_len = 0;
                        } else {
                            popUtf8Char(&ws.search_query, &ws.search_len);
                        }
                        return true;
                    },
                    else => return false,
                }
            }

            // 3. Global Zarp Shortcuts

            // Ctrl+Shift+G (or Cmd+G on macOS): Toggle Warp-style Git Branch Switcher
            if (app_mod and key == sdl.SDLK_G) {
                if (ws.branch_picker_open) {
                    ws.branch_picker_open = false;
                } else {
                    _ = ws.openBranchPicker();
                }
                return true;
            }

            // Ctrl+P (or Cmd+P on macOS): Open Project Commands & Memory Palette (Pinned + venv/FastAPI/pnpm/deno)
            if (((!is_macos and ctrl) or (is_macos and gui)) and !shift and !alt and key == sdl.SDLK_P) {
                var in_alt_screen = false;
                if (ws.activeSession()) |active| {
                    active.mutex.lockUncancelable(io);
                    in_alt_screen = (active.terminal.screens.active_key == .alternate);
                    active.mutex.unlock(io);
                }
                if (!in_alt_screen or (is_macos and gui)) {
                    ws.cmd_palette_open = true;
                    ws.cmd_query_len = 0;
                    ws.cmd_selected_idx = 0;
                    ws.history_palette_open = false;
                    ws.branch_picker_open = false;
                    ws.search_focused = false;
                    commitEdit(ws);
                    ws.color_picker_target = .none;
                    ws.ac_dismissed = true;
                    ws.refreshCommandPalette();
                    return true;
                }
            }

            // Ctrl+Shift+R (or Cmd+Shift+R on macOS): Relaunch saved last command in active pane
            if (app_mod and key == sdl.SDLK_R) {
                relaunchSavedPaneCommand(ws);
                return true;
            }

            // Ctrl+R (or Cmd+R on macOS): Open Warp-style Fuzzy Command History Picker
            if (((!is_macos and ctrl) or (is_macos and (ctrl or gui))) and !shift and !alt and key == sdl.SDLK_R) {
                var in_alt_screen = false;
                if (ws.activeSession()) |active| {
                    active.mutex.lockUncancelable(io);
                    in_alt_screen = (active.terminal.screens.active_key == .alternate);
                    active.mutex.unlock(io);
                }
                if (!in_alt_screen or (is_macos and gui)) {
                    ws.history_palette_open = true;
                    ws.history_query_len = 0;
                    ws.history_selected_idx = 0;
                    ws.branch_picker_open = false;
                    ws.search_focused = false;
                    commitEdit(ws);
                    ws.color_picker_target = .none;
                    ws.ac_dismissed = true;
                    ws.refreshHistoryPalette();
                    return true;
                }
            }

            // Warp-style Inline Autocomplete controls (ONLY when suggestions are visible at prompt)
            if (!ws.ac_dismissed and ws.ac_count > 0 and ws.ac_prefix_len > 0) {
                if (!ctrl and !alt and !shift and !gui and key == sdl.SDLK_RIGHT and ws.ac_cursor_at_end) {
                    acceptAutocompleteSuggestion(ws, ws.ac_selected_idx);
                    return true;
                }
                // Tab accepts the highlighted row wherever the cursor is (Esc hides the dropdown
                // first when the shell's own Tab completion is wanted instead).
                if (!ctrl and !alt and !shift and !gui and key == sdl.SDLK_TAB) {
                    acceptAutocompleteSuggestion(ws, ws.ac_selected_idx);
                    return true;
                }
                if (alt and !ctrl and !shift and (key == sdl.SDLK_RETURN or key == sdl.SDLK_KP_ENTER)) {
                    acceptAutocompleteSuggestion(ws, ws.ac_selected_idx);
                    return true;
                }
                if (alt and !ctrl and !shift and ws.ac_count > 1) {
                    if (key == sdl.SDLK_DOWN) {
                        ws.ac_selected_idx = (ws.ac_selected_idx + 1) % ws.ac_count;
                        return true;
                    }
                    if (key == sdl.SDLK_UP) {
                        ws.ac_selected_idx = if (ws.ac_selected_idx == 0)
                            ws.ac_count - 1
                        else
                            ws.ac_selected_idx - 1;
                        return true;
                    }
                }
                if (!ctrl and !alt and !shift and !gui and key == sdl.SDLK_ESCAPE) {
                    ws.ac_dismissed = true;
                    return true;
                }
            }

            // Ctrl+Space: Split console horizontally (same group & cwd, like Warp!)
            // Ctrl+Shift+Space: Split console vertically (top / bottom)
            if (ctrl and !alt and !gui and key == sdl.SDLK_SPACE) {
                const dir: workspace_mod.SplitDir = if (shift) .vertical else .horizontal;
                const m = rend.layout;
                _ = ws.splitActiveTab(dir, m.cols, m.rows) catch {};
                return true;
            }

            // Alt+Arrow keys: switch focus between split panes!
            if (alt and !ctrl and !shift) {
                if (ws.activeTab()) |tab| {
                    if (tab.panes.items.len > 1) {
                        if (key == sdl.SDLK_LEFT or key == sdl.SDLK_UP) {
                            ws.focusPaneDelta(-1);
                            return true;
                        }
                        if (key == sdl.SDLK_RIGHT or key == sdl.SDLK_DOWN) {
                            ws.focusPaneDelta(1);
                            return true;
                        }
                    }
                }
            }

            // Ctrl+Shift+F (or Cmd+K on macOS, or Ctrl+K outside alt-screen): Focus tab search
            if ((app_mod and key == sdl.SDLK_F) or (is_macos and gui and !shift and key == sdl.SDLK_K)) {
                ws.cfg.sidebar_visible = true;
                ws.search_focused = true;
                return true;
            }
            if (!is_macos and ctrl and !shift and !alt and key == sdl.SDLK_K) {
                var in_alt_screen = false;
                if (ws.activeSession()) |active| {
                    active.mutex.lockUncancelable(io);
                    in_alt_screen = (active.terminal.screens.active_key == .alternate);
                    active.mutex.unlock(io);
                }
                if (!in_alt_screen) {
                    ws.cfg.sidebar_visible = true;
                    ws.search_focused = true;
                    return true;
                }
            }

            // Ctrl+Shift+T / Cmd+T: New standalone group (like Warp's top +)
            if (app_mod and key == sdl.SDLK_T) {
                const m = rend.layout;
                _ = ws.newGroupTab(m.cols, m.rows) catch {};
                return true;
            }
            // Ctrl+Shift+W / Cmd+W: Close active split pane (or tab if single pane)
            if (app_mod and key == sdl.SDLK_W) {
                g_cmd_w_ms = session_mod.nowMs(io);
                ws.closeActivePane();
                return true;
            }
            // Ctrl+Shift+B / Cmd+B: Toggle sidebar
            if (app_mod and key == sdl.SDLK_B) {
                ws.cfg.sidebar_visible = !ws.cfg.sidebar_visible;
                ws.saveStateAtomic();
                return true;
            }
            // Ctrl+Shift+Y / Cmd+Y: Next theme
            if (app_mod and key == sdl.SDLK_Y) {
                ws.cycleTheme();
                return true;
            }
            // F2: Rename active tab
            if (key == sdl.SDLK_F2) {
                if (ws.activeTab()) |tab| startEdit(ws, tab, .rename_tab, io);
                return true;
            }
            // F3: Edit active tab Tag / Etiqueta
            if (key == sdl.SDLK_F3) {
                if (ws.activeTab()) |tab| startEdit(ws, tab, .edit_tag, io);
                return true;
            }
            // Ctrl+Tab / Ctrl+Shift+Tab: Cycle tabs
            if (ctrl and key == sdl.SDLK_TAB) {
                ws.cycleNextTab(!shift);
                return true;
            }
            // Ctrl+1..9 / Cmd+1..9: Jump directly to tab
            if ((if (is_macos) gui else ctrl) and !shift and !alt and key >= sdl.SDLK_1 and key <= sdl.SDLK_9) {
                const idx: usize = @intCast(key - sdl.SDLK_1);
                ws.selectTabByIndex(idx);
                return true;
            }
            // Copy: Ctrl+Shift+C / Cmd+C (always) OR smart Ctrl+C on Windows/Linux when text is selected!
            // (When nothing is selected, Ctrl+C falls through and sends SIGINT ^C normally.)
            if (app_mod and key == sdl.SDLK_C) {
                if (ws.activeSession()) |active| {
                    if (active.copySelectionText(gpa) catch null) |txt| {
                        defer gpa.free(txt);
                        _ = sdl.SDL_SetClipboardText(txt.ptr);
                        active.clearSelection();
                    }
                }
                return true;
            }
            if (!is_macos and ctrl and !shift and !alt and key == sdl.SDLK_C) {
                if (ws.activeSession()) |active| {
                    if (active.hasSelection()) {
                        if (active.copySelectionText(gpa) catch null) |txt| {
                            defer gpa.free(txt);
                            _ = sdl.SDL_SetClipboardText(txt.ptr);
                        }
                        active.clearSelection();
                        return true;
                    }
                }
            }
            // Paste: Ctrl+Shift+V / Cmd+V AND Windows Ctrl+V (pastes BOTH text & Claude Code images!)
            if ((app_mod and key == sdl.SDLK_V) or (!is_macos and ctrl and !shift and !alt and key == sdl.SDLK_V)) {
                pasteClipboard(ws, io);
                return true;
            }
            // Font zoom: Ctrl+= / Ctrl+- / Ctrl+0 (Cmd on macOS)
            if ((if (is_macos) gui else ctrl) and (key == sdl.SDLK_EQUALS or key == sdl.SDLK_KP_PLUS)) {
                ws.cfg.term_font_size = @min(28.0, ws.cfg.term_font_size + 1.0);
                rend.cached_term_px = 0;
                ws.state_dirty = true;
                return true;
            }
            if ((if (is_macos) gui else ctrl) and (key == sdl.SDLK_MINUS or key == sdl.SDLK_KP_MINUS)) {
                ws.cfg.term_font_size = @max(10.0, ws.cfg.term_font_size - 1.0);
                rend.cached_term_px = 0;
                ws.state_dirty = true;
                return true;
            }
            if ((if (is_macos) gui else ctrl) and key == sdl.SDLK_0) {
                ws.cfg.term_font_size = 14.0;
                rend.cached_term_px = 0;
                ws.state_dirty = true;
                return true;
            }
            // Shift+PageUp / Shift+PageDown: scrollback
            if (shift and key == sdl.SDLK_PAGEUP) {
                if (ws.activeSession()) |active| active.scrollBy(-@as(isize, @intCast(@max(@as(u16, 4), rend.layout.rows / 2))));
                return true;
            }
            if (shift and key == sdl.SDLK_PAGEDOWN) {
                if (ws.activeSession()) |active| active.scrollBy(@intCast(@max(@as(u16, 4), rend.layout.rows / 2)));
                return true;
            }

            // 4. Forward encoded keystroke to active terminal pane
            if (ws.activeSession()) |active| {
                // A question of Claude Code takes no keys while the prompt holds an unsent message.
                // The first arrow puts the message aside; the next ones move through the answers.
                if ((key == sdl.SDLK_UP or key == sdl.SDLK_DOWN) and !ctrl and !alt and !shift and !gui and
                    active.stashDraftForQuestion()) return true;

                active.mutex.lockUncancelable(io);
                const key_opts: ghostty_vt.input.KeyEncodeOptions = .fromTerminal(&active.terminal);
                const csi_enter = active.is_claude or !active.at_prompt or key_opts.modify_other_keys_state_2;
                active.mutex.unlock(io);

                const alt_is_text = altTypesText(ev.key);
                var kitty_buf: [64]u8 = undefined;
                var seq_buf: [32]u8 = undefined;
                // Cmd keys are Zarp's own, so they keep their classic codes.
                const seq = if (key_opts.kitty_flags.int() != 0 and !gui)
                    key_encoder.encodeKitty(ev.key, key_opts, alt_is_text, &kitty_buf)
                else
                    key_encoder.encodeKeyDown(key, mod, .{
                        .app_cursor_keys = key_opts.cursor_key_application,
                        .csi_enter = csi_enter,
                        .alt_is_text = alt_is_text,
                    }, &seq_buf);
                if (seq.len > 0) {
                    g_drop_key_text = ctrl and !alt and key_encoder.isPrintable(key);
                    active.writeInput(seq);
                    return true;
                }
            }
            return false;
        },

        sdl.SDL_EVENT_KEY_UP => {
            const key = ev.key.key;
            g_drop_key_text = false;
            if (ws.activeSession()) |active| {
                active.mutex.lockUncancelable(io);
                const key_opts: ghostty_vt.input.KeyEncodeOptions = .fromTerminal(&active.terminal);
                active.mutex.unlock(io);
                if (key_opts.kitty_flags.report_events and (ev.key.mod & sdl.SDL_KMOD_GUI) == 0) {
                    var kitty_buf: [64]u8 = undefined;
                    const seq = key_encoder.encodeKitty(ev.key, key_opts, altTypesText(ev.key), &kitty_buf);
                    if (seq.len > 0) active.pty.write(seq) catch {};
                }
            }
            if (key == sdl.SDLK_LCTRL or key == sdl.SDLK_RCTRL or key == sdl.SDLK_LGUI or key == sdl.SDLK_RGUI) {
                return updateHoveredLink(ws, rend, mouse_x.*, mouse_y.*, mouse_track);
            }
            return false;
        },

        sdl.SDL_EVENT_DROP_FILE => {
            const raw = ev.drop.data;
            if (raw != null) {
                const path = std.mem.span(raw);
                if (path.len > 0) {
                    if (ws.activeSession()) |active| {
                        active.mutex.lockUncancelable(io);
                        const bracketed = active.terminal.modes.get(.bracketed_paste);
                        active.mutex.unlock(io);

                        // The file name is not typed text: `;`, `$( )` or quotes in it must reach
                        // the shell as one literal argument.
                        var quoted_buf: [8192]u8 = undefined;
                        const shell_kind: sanitize.ShellKind = if (builtin.os.tag == .windows) .windows else .posix;
                        const quoted = sanitize.quotePath(path, &quoted_buf, shell_kind) orelse return true;
                        if (bracketed) active.writeInput("\x1b[200~");
                        active.writeInput(quoted);
                        if (bracketed) active.writeInput("\x1b[201~");
                        // Several files arrive one by one: keep them apart.
                        active.writeInput(" ");
                        return true;
                    }
                }
            }
            return false;
        },

        sdl.SDL_EVENT_MOUSE_MOTION => {
            mouse_x.* = ev.motion.x * sdl.SDL_GetWindowPixelDensity(window);
            mouse_y.* = ev.motion.y * sdl.SDL_GetWindowPixelDensity(window);
            // On an `[Image #N]` Zarp shows the picture itself and the program is not told the
            // pointer is there, so a mod of its own does not open a second, slower preview.
            const over_image = updateImageHover(ws, rend, io, mouse_x.*, mouse_y.*, mouse_track.held_btn != null or dragging_selection.*);

            // 0. Live Sidebar Scrollbar Drag
            if (mouse_track.dragging_scrollbar) {
                updateSidebarScrollFromMouse(ws, rend, mouse_y.*, dpi_scale.* * ws.cfg.sidebar_zoom);
                return true;
            }

            // 0b. Live Sidebar Width Drag
            if (mouse_track.dragging_sidebar_edge) {
                const m = rend.layout;
                ws.cfg.sidebar_width = config.clampSidebarWidth((mouse_x.* - mouse_track.sidebar_grab_dx) / m.dpi_scale, m.fb_w / m.dpi_scale);
                return true;
            }

            // 1. Live Split-Pane Divider Drag Resize
            if (mouse_track.dragging_divider) |div_idx| {
                if (ws.activeTab()) |tab| {
                    if (div_idx + 1 < tab.panes.items.len) {
                        const m = rend.layout;
                        const total_span = if (tab.split_dir == .horizontal) m.term_rect.w else m.term_rect.h;
                        const rel = if (tab.split_dir == .horizontal)
                            (mouse_x.* - m.term_rect.x) / @max(1.0, total_span)
                        else
                            (mouse_y.* - m.term_rect.y) / @max(1.0, total_span);

                        var prefix: f32 = 0;
                        for (0..div_idx) |i| prefix += tab.pane_weights[i];
                        const pair_sum = tab.pane_weights[div_idx] + tab.pane_weights[div_idx + 1];
                        const min_w: f32 = 0.14;
                        const new_left = std.math.clamp(rel - prefix, min_w, @max(min_w, pair_sum - min_w));
                        tab.pane_weights[div_idx] = new_left;
                        tab.pane_weights[div_idx + 1] = @max(min_w, pair_sum - new_left);
                        tab.normalizeWeights();
                        return true;
                    }
                }
            }

            // 2. Sidebar Tab Drag-to-Reorder activation
            if (ws.drag_candidate_tab_id != 0 and ws.dragging_tab_id == 0) {
                if (@abs(mouse_y.* - ws.drag_start_y) >= 6.0 * dpi_scale.*) {
                    ws.dragging_tab_id = ws.drag_candidate_tab_id;
                    ws.color_picker_target = .none;
                }
            }
            if (ws.dragging_tab_id != 0) return true;

            // 2b. Sidebar Group Drag-to-Reorder activation (moves the whole group block)
            if (ws.drag_candidate_group_id != 0 and ws.dragging_group_id == 0) {
                if (@abs(mouse_y.* - ws.drag_start_y) >= 6.0 * dpi_scale.*) {
                    ws.dragging_group_id = ws.drag_candidate_group_id;
                    ws.color_picker_target = .none;
                }
            }
            if (ws.dragging_group_id != 0) return true;

            // 3. Text Selection Drag (Ghostty Pin-tracked across scrollback + edge autoscroll)
            if (dragging_selection.*) {
                if (ws.activeTab()) |tab| {
                    if (tab.panes.items.len > 0 and rend.layout.pane_count > 0) {
                        const pidx = @min(mouse_track.sel_pane_idx, @min(tab.panes.items.len - 1, rend.layout.pane_count - 1));
                        const active = tab.panes.items[pidx];
                        const pl = rend.layout.panes[pidx];
                        const pos = selectionGridPos(pl, rend.layout, mouse_x.*, mouse_y.*);
                        const mod_now = sdl.SDL_GetModState();
                        const rect_sel = (builtin.os.tag != .macos) and ((mod_now & sdl.SDL_KMOD_ALT) != 0);
                        mouse_track.sel_autoscroll = active.dragSelection(
                            pos.col,
                            pos.row,
                            pos.rel_x,
                            pos.rel_y,
                            pos.cell_w_u32,
                            pos.screen_h_u32,
                            rect_sel,
                        );
                        return true;
                    }
                }
            }

            // 4. Ctrl+Hover (Cmd+Hover on macOS) URL highlight + pointer cursor
            _ = updateHoveredLink(ws, rend, mouse_x.*, mouse_y.*, mouse_track);
            updateResizeCursor(rend, mouse_x.*, mouse_y.*, mouse_track);

            // 5. VT Mouse Hover / Drag forwarding (required for Claude Code fullscreen & image-preview!)
            if ((mouse_track.held_btn != null or rend.layout.term_rect.contains(mouse_x.*, mouse_y.*)) and ws.color_picker_target == .none) {
                const mod = sdl.SDL_GetModState();
                const bypass_mouse = (mod & sdl.SDL_KMOD_SHIFT) != 0 or (builtin.os.tag == .macos and (mod & sdl.SDL_KMOD_ALT) != 0);
                if (mouse_track.held_btn != null or !bypass_mouse) {
                    const target_pidx: ?usize = if (mouse_track.held_btn != null)
                        heldPaneIndex(ws, mouse_track)
                    else
                        rend.paneIndexAt(mouse_x.*, mouse_y.*);
                    if (target_pidx) |raw_pidx| {
                        if (ws.activeTab()) |tab| {
                            if (tab.panes.items.len > 0 and rend.layout.pane_count > 0) {
                                const pidx = @min(raw_pidx, @min(tab.panes.items.len - 1, rend.layout.pane_count - 1));
                                const sess = tab.panes.items[pidx];
                                const m_modes = queryMouseModes(sess, io);
                                const want_motion = m_modes.any_event or (m_modes.button_event and mouse_track.held_btn != null);
                                if (want_motion and !over_image) {
                                    const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                                    if (cell.movedFrom(mouse_track.last, m_modes.format) or pidx != mouse_track.last_pane_idx) {
                                        const same_cell = cell.sameCell(mouse_track.last);
                                        mouse_track.last = cell;
                                        mouse_track.last_pane_idx = pidx;
                                        const btn_code: u8 = mouse_track.held_btn orelse 3;
                                        sess.sendMouse(key_encoder.mouseEvent(.motion, btn_code, cell, mod));
                                        if (btn_code == 0 and !same_cell and !mouse_track.drag_started) {
                                            mouse_track.drag_started = true;
                                            holdViewForDrag(sess, mouse_track);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return true;
        },

        sdl.SDL_EVENT_MOUSE_BUTTON_DOWN => {
            mouse_x.* = ev.button.x * sdl.SDL_GetWindowPixelDensity(window);
            mouse_y.* = ev.button.y * sdl.SDL_GetWindowPixelDensity(window);
            const btn = ev.button.button;
            // The side buttons of a mouse have no meaning here, and are not a left click.
            if (btn != sdl.SDL_BUTTON_LEFT and btn != sdl.SDL_BUTTON_MIDDLE and btn != sdl.SDL_BUTTON_RIGHT) return false;
            // A program already follows a drag: one button at a time. The same button again
            // means that its release got lost.
            if (mouse_track.held_btn) |held| {
                if (buttonCode(btn) != held and findSession(ws, mouse_track.held_session_id) != null) return false;
                mouse_track.held_btn = null;
            }

            if (rend.hitTest(mouse_x.*, mouse_y.*)) |hit| {
                if (hit.kind != .search_box) ws.search_focused = false;
                if (hit.kind != .tab_row and hit.kind != .tab_tag_btn) commitEdit(ws);
                if (hit.kind != .color_swatch_pick and hit.kind != .group_color_swatch and hit.kind != .tab_color_btn) {
                    ws.color_picker_target = .none;
                }
                if (hit.kind != .hist_item and hit.kind != .hist_scope_toggle and hit.kind != .hist_pin_toggle) {
                    ws.history_palette_open = false;
                }
                if (hit.kind != .cmd_item and hit.kind != .cmd_toggle_pin and hit.kind != .cmd_pin_typed) {
                    ws.cmd_palette_open = false;
                }
                if (hit.kind != .status_branch_btn and hit.kind != .branch_item and hit.kind != .branch_create_item) {
                    ws.branch_picker_open = false;
                }

                switch (hit.kind) {
                    .status_branch_btn => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            if (ws.branch_picker_open) {
                                ws.branch_picker_open = false;
                            } else {
                                _ = ws.openBranchPicker();
                            }
                        }
                        return true;
                    },
                    .branch_item => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            acceptBranchPickerRow(ws, @intCast(hit.id));
                        }
                        return true;
                    },
                    .branch_create_item => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            acceptBranchPickerRow(ws, ws.branch_filtered_count);
                        }
                        return true;
                    },
                    .cmd_pin_typed => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            _ = ws.pinTypedCommand();
                        }
                        return true;
                    },
                    .cmd_toggle_pin => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            const idx: usize = @intCast(hit.id);
                            if (idx < ws.cmd_count) {
                                var cwd_buf: [512]u8 = undefined;
                                const cwd = ws.activeCwdCopy(&cwd_buf);
                                const item = ws.cmd_results[idx];
                                if (item.source.isPinned()) {
                                    _ = ws.commands.unpin(cwd, item.cmd);
                                } else {
                                    ws.commands.pin(cwd, item.label, item.cmd);
                                }
                                ws.refreshCommandPalette();
                            }
                        }
                        return true;
                    },
                    .cmd_item => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            const shift_held = (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT) != 0;
                            acceptCommandPaletteItem(ws, @intCast(hit.id), !shift_held);
                        }
                        return true;
                    },
                    .hist_pin_toggle => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            const idx: usize = @intCast(hit.id);
                            if (idx < ws.history_count) {
                                var cwd_buf: [512]u8 = undefined;
                                const cwd = ws.activeCwdCopy(&cwd_buf);
                                _ = ws.commands.togglePin(cwd, ws.history_results[idx].cmd);
                            }
                        }
                        return true;
                    },
                    .status_venv_btn => {
                        if (btn == sdl.SDL_BUTTON_LEFT and ws.commands.cached_venv.found) {
                            if (ws.activeSession()) |active| {
                                active.writeInput(ws.commands.cached_venv.activateSlice());
                                active.writeInput("\r");
                            }
                        }
                        return true;
                    },
                    .status_relaunch_btn => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            relaunchSavedPaneCommand(ws);
                        }
                        return true;
                    },
                    .status_update_btn => {
                        if (btn == sdl.SDL_BUTTON_LEFT) onUpdateChipClick(io);
                        return true;
                    },
                    .status_theme_btn => {
                        if (btn == sdl.SDL_BUTTON_LEFT) ws.cycleTheme();
                        return true;
                    },
                    .hist_scope_toggle => {
                        ws.history_project_only = !ws.history_project_only;
                        ws.refreshHistoryPalette();
                        return true;
                    },
                    .hist_item => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            const shift_held = (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT) != 0;
                            acceptHistoryPaletteItem(ws, @intCast(hit.id), !shift_held);
                        }
                        return true;
                    },
                    .ac_item => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            acceptAutocompleteSuggestion(ws, @intCast(hit.id));
                        }
                        return true;
                    },
                    .pane_close => {
                        if (btn == sdl.SDL_BUTTON_LEFT or btn == sdl.SDL_BUTTON_MIDDLE) {
                            ws.closePaneAt(hit.id, hit.extra);
                        }
                        return true;
                    },
                    .sidebar_scrollbar => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            mouse_track.dragging_scrollbar = true;
                            updateSidebarScrollFromMouse(ws, rend, mouse_y.*, dpi_scale.* * ws.cfg.sidebar_zoom);
                        }
                        return true;
                    },
                    .sidebar_edge => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            if (ev.button.clicks == 2) {
                                ws.cfg.sidebar_width = config.default_sidebar_width;
                                ws.cfg.sidebar_zoom = 1.0;
                                ws.state_dirty = true;
                            } else {
                                mouse_track.dragging_sidebar_edge = true;
                                mouse_track.sidebar_grab_dx = mouse_x.* - rend.layout.sidebar_rect.w;
                            }
                        }
                        return true;
                    },
                    .color_swatch_pick => {
                        const chosen: config.GroupColor = @enumFromInt(@as(u8, @intCast(hit.extra)));
                        if (ws.color_picker_target == .group) {
                            ws.setGroupColor(@intCast(hit.id), chosen);
                        } else if (ws.color_picker_target == .tab) {
                            ws.setTabColor(hit.id, chosen);
                        }
                        ws.color_picker_target = .none;
                        return true;
                    },
                    .split_divider => {
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            mouse_track.dragging_divider = @intCast(hit.id);
                        }
                        return true;
                    },
                    .search_box => {
                        ws.search_focused = true;
                        return true;
                    },
                    .search_clear => {
                        ws.search_len = 0;
                        ws.search_focused = true;
                        return true;
                    },
                    .new_tab_btn => {
                        const m = rend.layout;
                        _ = ws.newGroupTab(m.cols, m.rows) catch {};
                        return true;
                    },
                    .collapse_sidebar_btn => {
                        ws.cfg.sidebar_visible = false;
                        ws.saveStateAtomic();
                        return true;
                    },
                    .expand_sidebar_btn => {
                        ws.cfg.sidebar_visible = true;
                        ws.saveStateAtomic();
                        return true;
                    },
                    .group_header => {
                        // Collapse toggles on release if the press did not turn into a drag.
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            ws.drag_candidate_group_id = @intCast(hit.id);
                            ws.drag_start_y = mouse_y.*;
                        }
                        return true;
                    },
                    .group_color_swatch => {
                        ws.color_picker_target = .group;
                        ws.color_picker_id = hit.id;
                        ws.color_picker_anchor_x = mouse_x.* + 6 * dpi_scale.*;
                        ws.color_picker_anchor_y = mouse_y.* + 8 * dpi_scale.*;
                        return true;
                    },
                    .group_new_tab => {
                        const gid: u32 = @intCast(hit.id);
                        if (ws.findGroup(gid)) |g| {
                            var pbuf: [512]u8 = undefined;
                            const pslice = g.pathSlice();
                            @memcpy(pbuf[0..pslice.len], pslice);
                            const m = rend.layout;
                            _ = ws.newTab(m.cols, m.rows, pbuf[0..pslice.len], "", "", "", gid, g.color, null, true) catch {};
                        }
                        return true;
                    },
                    .tab_tag_btn => {
                        if (ws.findTab(hit.id)) |tab| startEdit(ws, tab, .edit_tag, io);
                        return true;
                    },
                    .tab_color_btn => {
                        ws.color_picker_target = .tab;
                        ws.color_picker_id = hit.id;
                        ws.color_picker_anchor_x = mouse_x.* + 6 * dpi_scale.*;
                        ws.color_picker_anchor_y = mouse_y.* + 8 * dpi_scale.*;
                        return true;
                    },
                    .tab_close => {
                        ws.closeTab(hit.id);
                        return true;
                    },
                    .tab_row => {
                        if (btn == sdl.SDL_BUTTON_MIDDLE) {
                            ws.closeTab(hit.id);
                            return true;
                        }
                        if (btn == sdl.SDL_BUTTON_RIGHT) {
                            // Right-click tab -> open inline 7-color swatch popover!
                            ws.color_picker_target = .tab;
                            ws.color_picker_id = hit.id;
                            ws.color_picker_anchor_x = mouse_x.* + 6 * dpi_scale.*;
                            ws.color_picker_anchor_y = mouse_y.* + 8 * dpi_scale.*;
                            return true;
                        }
                        if (ws.edit_mode != .none and ws.edit_tab_id == hit.id) {
                            // Click inside the field being edited: put the caret there (Shift extends).
                            if (btn == sdl.SDL_BUTTON_LEFT) {
                                const extend = (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT) != 0;
                                const pos = rend.editCaretFromX(ws, mouse_x.*);
                                ws.edit_line.cursor = pos;
                                if (!extend) ws.edit_line.anchor = pos;
                            }
                            return true;
                        }
                        commitEdit(ws);
                        if (btn == sdl.SDL_BUTTON_LEFT) {
                            ws.drag_candidate_tab_id = hit.id;
                            ws.drag_start_y = mouse_y.*;
                            const now_ms = session_mod.nowMs(io);
                            if (last_click_tab_id.* == hit.id and (now_ms - last_click_ms.*) < 360) {
                                ws.drag_candidate_tab_id = 0;
                                if (ws.findTab(hit.id)) |tab| startEdit(ws, tab, .rename_tab, io);
                            } else {
                                ws.selectTab(hit.id);
                            }
                            last_click_tab_id.* = hit.id;
                            last_click_ms.* = now_ms;
                        }
                        return true;
                    },
                }
            }

            // Click inside Ctrl+P or Ctrl+R palette keeps it open; clicking outside closes it
            if (ws.cmd_palette_open) {
                if (rend.cmd_palette_rect.contains(mouse_x.*, mouse_y.*)) {
                    return true;
                }
                ws.cmd_palette_open = false;
            }
            if (ws.history_palette_open) {
                if (rend.hist_palette_rect.contains(mouse_x.*, mouse_y.*)) {
                    return true;
                }
                ws.history_palette_open = false;
            }
            if (ws.branch_picker_open) {
                if (rend.branch_picker_rect.contains(mouse_x.*, mouse_y.*)) {
                    return true;
                }
                ws.branch_picker_open = false;
            }

            // Click outside sidebar/popovers -> dismiss popovers & focus clicked split pane
            ws.search_focused = false;
            commitEdit(ws);
            ws.color_picker_target = .none;

            if (rend.layout.term_rect.contains(mouse_x.*, mouse_y.*)) {
                if (rend.paneIndexAt(mouse_x.*, mouse_y.*)) |pidx| {
                    ws.focusPaneIndex(pidx);
                    // The title bar of a split pane is not a part of its program's screen.
                    if (rend.layout.pane_count > 1 and mouse_y.* < rend.layout.panes[pidx].grid_rect.y) return true;

                    const mod = sdl.SDL_GetModState();
                    const link_mod = if (builtin.os.tag == .macos)
                        (mod & sdl.SDL_KMOD_GUI) != 0
                    else
                        (mod & sdl.SDL_KMOD_CTRL) != 0;

                    // Ctrl+Click (Cmd+Click on macOS) opens URLs / OSC 8 hyperlinks directly!
                    if (btn == sdl.SDL_BUTTON_LEFT and link_mod) {
                        if (ws.activeSession()) |active| {
                            const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                            var url_buf: [url_detect.max_url_bytes]u8 = undefined;
                            if (active.urlAtViewportCell(cell.col, cell.row, &url_buf)) |link| {
                                _ = sdl.SDL_OpenURL(link.url.ptr);
                                return true;
                            }
                        }
                    }

                    // Shift+drag (and Option+drag on macOS) bypasses TUI mouse reporting for native selection!
                    const bypass_mouse = (mod & sdl.SDL_KMOD_SHIFT) != 0 or
                        (builtin.os.tag == .macos and (mod & sdl.SDL_KMOD_ALT) != 0);

                    if (!bypass_mouse) {
                        if (ws.activeSession()) |active| {
                            const m_modes = queryMouseModes(active, io);
                            if (m_modes.enabled) {
                                active.resetSelectionGesture();
                                // The program makes its own selection now. An old one of Zarp would
                                // take the next Cmd+C / Ctrl+C.
                                active.clearSelection();
                                const btn_code = buttonCode(btn);
                                const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                                mouse_track.last = cell;
                                mouse_track.last_pane_idx = pidx;
                                mouse_track.held_btn = btn_code;
                                mouse_track.held_session_id = active.id;
                                mouse_track.drag_started = false;
                                mouse_track.view_held = false;
                                _ = sdl.SDL_CaptureMouse(true);
                                active.sendMouse(key_encoder.mouseEvent(.press, btn_code, cell, mod));
                                return true;
                            }
                        }
                    }

                    if (btn == sdl.SDL_BUTTON_RIGHT) {
                        if (ws.activeSession()) |active| {
                            if (active.hasSelection()) {
                                if (active.copySelectionText(gpa) catch null) |txt| {
                                    defer gpa.free(txt);
                                    _ = sdl.SDL_SetClipboardText(txt.ptr);
                                }
                                active.clearSelection();
                                return true;
                            }
                        }
                        pasteClipboard(ws, io);
                        return true;
                    }
                    if (btn == sdl.SDL_BUTTON_LEFT) {
                        if (ws.activeSession()) |active| {
                            const pos = selectionGridPos(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                            active.pressSelection(pos.col, pos.row, pos.rel_x, pos.rel_y, @floatFromInt(pos.cell_w_u32));
                            mouse_track.sel_pane_idx = pidx;
                            mouse_track.sel_autoscroll = .none;
                            dragging_selection.* = true;
                            _ = sdl.SDL_CaptureMouse(true);
                        }
                    }
                }
            }
            return true;
        },

        sdl.SDL_EVENT_MOUSE_BUTTON_UP => {
            mouse_x.* = ev.button.x * sdl.SDL_GetWindowPixelDensity(window);
            mouse_y.* = ev.button.y * sdl.SDL_GetWindowPixelDensity(window);
            const btn = ev.button.button;

            if (btn == sdl.SDL_BUTTON_LEFT) {
                if (dragging_selection.*) {
                    dragging_selection.* = false;
                    mouse_track.sel_autoscroll = .none;
                    _ = sdl.SDL_CaptureMouse(false);
                    if (ws.activeTab()) |tab| {
                        if (tab.panes.items.len > 0 and rend.layout.pane_count > 0) {
                            const pidx = @min(mouse_track.sel_pane_idx, @min(tab.panes.items.len - 1, rend.layout.pane_count - 1));
                            const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                            tab.panes.items[pidx].releaseSelection(cell.col, cell.row);
                        }
                    }
                }

                if (mouse_track.dragging_scrollbar) {
                    mouse_track.dragging_scrollbar = false;
                    return true;
                }

                if (mouse_track.dragging_sidebar_edge) {
                    mouse_track.dragging_sidebar_edge = false;
                    ws.saveStateAtomic();
                    return true;
                }

                if (mouse_track.dragging_divider != null) {
                    mouse_track.dragging_divider = null;
                    ws.saveStateAtomic();
                    return true;
                }

                // The drop targets come from the last frame. The pointer can have moved since.
                if (ws.dragging_tab_id != 0 or ws.dragging_group_id != 0) {
                    rend.renderFrame(ws, fb_w.*, fb_h.*, dpi_scale.*, mouse_x.*, mouse_y.*, session_mod.nowMs(io));
                }

                // Finish Sidebar Tab Drag-to-Reorder!
                if (ws.dragging_tab_id != 0) {
                    if (ws.drag_drop_target_tab_id != 0) {
                        ws.moveTab(
                            ws.dragging_tab_id,
                            ws.drag_drop_target_tab_id,
                            ws.drag_drop_after,
                        );
                    } else if (ws.drag_drop_target_group_id != 0) {
                        ws.placeTab(ws.dragging_tab_id, ws.drag_drop_target_group_id, ws.drag_drop_after);
                    }
                    ws.dragging_tab_id = 0;
                    ws.drag_candidate_tab_id = 0;
                    ws.drag_drop_target_tab_id = 0;
                    ws.drag_drop_target_group_id = 0;
                    return true;
                }
                ws.drag_candidate_tab_id = 0;

                // Finish Sidebar Group Drag-to-Reorder, or toggle collapse on a plain click.
                if (ws.dragging_group_id != 0) {
                    if (ws.drag_drop_target_group_id != 0) {
                        ws.moveGroup(ws.dragging_group_id, ws.drag_drop_target_group_id, ws.drag_drop_after);
                    }
                    ws.dragging_group_id = 0;
                    ws.drag_candidate_group_id = 0;
                    ws.drag_drop_target_group_id = 0;
                    return true;
                }
                if (ws.drag_candidate_group_id != 0) {
                    ws.toggleGroupCollapsed(ws.drag_candidate_group_id);
                    ws.drag_candidate_group_id = 0;
                    return true;
                }
            }

            if (mouse_track.held_btn) |held| {
                if (buttonCode(btn) != held) return false;
                // The pane is on screen, or another tab took its place during the drag.
                const shown_pidx = heldPaneIndex(ws, mouse_track);
                mouse_track.held_btn = null;
                _ = sdl.SDL_CaptureMouse(false);
                if (findSession(ws, mouse_track.held_session_id)) |sess| {
                    const m_modes = queryMouseModes(sess, io);
                    if (m_modes.enabled and !m_modes.x10_only) {
                        const mod = sdl.SDL_GetModState();
                        var cell = mouse_track.last;
                        if (shown_pidx) |pidx| {
                            if (pidx < rend.layout.pane_count) {
                                cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                            }
                        }
                        sess.sendMouse(key_encoder.mouseEvent(.release, held, cell, mod));
                        if (mouse_track.view_held) sendWheelNotch(sess, mouse_track, .wheel_down);
                    }
                }
            }
            return false;
        },

        sdl.SDL_EVENT_MOUSE_WHEEL => {
            const dy = ev.wheel.y;
            const wheel_mod = sdl.SDL_GetModState();
            const is_macos = (builtin.os.tag == .macos);
            const zoom_mod = if (is_macos)
                (wheel_mod & (sdl.SDL_KMOD_GUI | sdl.SDL_KMOD_CTRL)) != 0
            else
                (wheel_mod & sdl.SDL_KMOD_CTRL) != 0;

            // Ctrl + Mouse Wheel (Cmd/Ctrl + Wheel on macOS): smooth font zoom!
            if (zoom_mod and dy != 0) {
                const zoom_steps = image_preview.wheelSteps(&mouse_track.wheel_list, dy, 1.0);
                if (zoom_steps == 0) return true;
                const step: f32 = if (zoom_steps > 0) 1.0 else -1.0;
                // Over the sidebar it changes the size of the sidebar only.
                if (ws.cfg.sidebar_visible and rend.layout.sidebar_rect.contains(mouse_x.*, mouse_y.*)) {
                    ws.cfg.sidebar_zoom = config.clampSidebarZoom(ws.cfg.sidebar_zoom + step * 0.1);
                    ws.state_dirty = true;
                    return true;
                }
                const next_sz = std.math.clamp(ws.cfg.term_font_size + step, 10.0, 28.0);
                if (next_sz != ws.cfg.term_font_size) {
                    ws.cfg.term_font_size = next_sz;
                    rend.cached_term_px = 0;
                    ws.state_dirty = true;
                }
                return true;
            }

            if (ws.branch_picker_open and rend.branch_picker_rect.contains(mouse_x.*, mouse_y.*)) {
                const list_dy = image_preview.wheelSteps(&mouse_track.wheel_list, dy, 1.0);
                const total = ws.branchTotalRows();
                if (total > 8) {
                    const max_off = total - 8;
                    if (list_dy > 0 and ws.branch_scroll_offset > 0) {
                        ws.branch_scroll_offset -= 1;
                    } else if (list_dy < 0 and ws.branch_scroll_offset < max_off) {
                        ws.branch_scroll_offset += 1;
                    }
                } else if (total > 1) {
                    if (list_dy > 0) {
                        ws.branch_selected_idx = if (ws.branch_selected_idx == 0) total - 1 else ws.branch_selected_idx - 1;
                    } else if (list_dy < 0) {
                        ws.branch_selected_idx = (ws.branch_selected_idx + 1) % total;
                    }
                }
                return true;
            }
            if (ws.cmd_palette_open and rend.cmd_palette_rect.contains(mouse_x.*, mouse_y.*)) {
                const list_dy = image_preview.wheelSteps(&mouse_track.wheel_list, dy, 1.0);
                if (ws.cmd_count > 1) {
                    if (list_dy > 0) {
                        ws.cmd_selected_idx = if (ws.cmd_selected_idx == 0)
                            ws.cmd_count - 1
                        else
                            ws.cmd_selected_idx - 1;
                    } else if (list_dy < 0) {
                        ws.cmd_selected_idx = (ws.cmd_selected_idx + 1) % ws.cmd_count;
                    }
                }
                return true;
            }
            if (ws.history_palette_open and rend.hist_palette_rect.contains(mouse_x.*, mouse_y.*)) {
                const list_dy = image_preview.wheelSteps(&mouse_track.wheel_list, dy, 1.0);
                if (ws.history_count > 1) {
                    if (list_dy > 0) {
                        ws.history_selected_idx = if (ws.history_selected_idx == 0)
                            ws.history_count - 1
                        else
                            ws.history_selected_idx - 1;
                    } else if (list_dy < 0) {
                        ws.history_selected_idx = (ws.history_selected_idx + 1) % ws.history_count;
                    }
                }
                return true;
            }
            if (ws.cfg.sidebar_visible and rend.layout.sidebar_rect.contains(mouse_x.*, mouse_y.*)) {
                ws.sidebar_scroll_y = std.math.clamp(
                    ws.sidebar_scroll_y - dy * 42.0 * dpi_scale.*,
                    0.0,
                    rend.sidebar_max_scroll,
                );
                return true;
            }
            if (rend.paneIndexAt(mouse_x.*, mouse_y.*)) |pidx| {
                if (ws.activeTab()) |tab| {
                    if (pidx < tab.panes.items.len) {
                        const sess = tab.panes.items[pidx];
                        const mod = sdl.SDL_GetModState();
                        const bypass_mouse = (mod & sdl.SDL_KMOD_SHIFT) != 0 or
                            (builtin.os.tag == .macos and (mod & sdl.SDL_KMOD_ALT) != 0);
                        const m_modes = queryMouseModes(sess, io);
                        if (!dragging_selection.* and m_modes.enabled and !bypass_mouse) {
                            // One wheel event for the program a notch of travel, as a mouse sends.
                            const notches = image_preview.wheelSteps(&mouse_track.wheel_term, dy, 1.0);
                            if (notches == 0) return true;
                            const cell = pixelToCell(rend.layout.panes[pidx], rend.layout, mouse_x.*, mouse_y.*);
                            const kind: key_encoder.MouseEventKind = if (notches > 0) .wheel_up else .wheel_down;
                            sess.sendWheel(key_encoder.mouseEvent(kind, 0, cell, mod), @min(@abs(notches), 8));
                            return true;
                        }
                        // Three lines a notch of travel.
                        const lines = image_preview.wheelSteps(&mouse_track.wheel_term, dy, 3.0);
                        if (lines == 0) return true;
                        if (m_modes.wheel_keys and !dragging_selection.*) {
                            // A full-screen program without mouse support (less, man, git log)
                            // has no scrollback to show: it scrolls with the arrow keys.
                            const arrow = if (lines > 0)
                                (if (m_modes.app_cursor) "\x1bOA" else "\x1b[A")
                            else
                                (if (m_modes.app_cursor) "\x1bOB" else "\x1b[B");
                            var keys_buf: [3 * 24]u8 = undefined;
                            const n = @min(@abs(lines), 24);
                            for (0..n) |i| @memcpy(keys_buf[i * 3 ..][0..3], arrow);
                            sess.pty.writeEvent(keys_buf[0 .. n * 3]);
                            return true;
                        }
                        sess.scrollBy(-@as(isize, lines));
                        if (dragging_selection.*) {
                            const spidx = @min(mouse_track.sel_pane_idx, @min(tab.panes.items.len - 1, rend.layout.pane_count - 1));
                            const sel_sess = tab.panes.items[spidx];
                            const pos = selectionGridPos(rend.layout.panes[spidx], rend.layout, mouse_x.*, mouse_y.*);
                            const rect_sel = (builtin.os.tag != .macos) and ((mod & sdl.SDL_KMOD_ALT) != 0);
                            mouse_track.sel_autoscroll = sel_sess.dragSelection(
                                pos.col,
                                pos.row,
                                pos.rel_x,
                                pos.rel_y,
                                pos.cell_w_u32,
                                pos.screen_h_u32,
                                rect_sel,
                            );
                        }
                        return true;
                    }
                }
            }
            return false;
        },

        else => return false,
    }
}

const MouseModes = struct {
    enabled: bool = false,
    x10_only: bool = false,
    button_event: bool = false,
    any_event: bool = false,
    format: mouse.Format = .x10,
    /// The wheel sends arrow keys: alternate screen with mode 1007, on by default.
    wheel_keys: bool = false,
    app_cursor: bool = false,
};

fn buttonCode(btn: u8) u8 {
    return switch (btn) {
        sdl.SDL_BUTTON_MIDDLE => 1,
        sdl.SDL_BUTTON_RIGHT => 2,
        else => 0,
    };
}

/// The place in the active tab of the pane that got the press, or null when it is not on screen.
fn heldPaneIndex(ws: *workspace_mod.Workspace, mouse_track: *const MouseTrackState) ?usize {
    const tab = ws.activeTab() orelse return null;
    for (tab.panes.items, 0..) |p, i| {
        if (p.id == mouse_track.held_session_id) return i;
    }
    return null;
}

fn queryMouseModes(sess: *session_mod.Session, io: std.Io) MouseModes {
    sess.mutex.lockUncancelable(io);
    defer sess.mutex.unlock(io);
    const x10 = sess.terminal.modes.get(.mouse_event_x10);
    const normal = sess.terminal.modes.get(.mouse_event_normal);
    const btn = sess.terminal.modes.get(.mouse_event_button);
    const any = sess.terminal.modes.get(.mouse_event_any);
    return .{
        .enabled = mouse.isRead(&sess.terminal),
        .x10_only = x10 and !normal and !btn and !any,
        .button_event = btn,
        .any_event = any,
        .format = mouse.format(&sess.terminal),
        .wheel_keys = sess.terminal.screens.active_key == .alternate and sess.terminal.modes.get(.mouse_alternate_scroll),
        .app_cursor = sess.terminal.modes.get(.cursor_keys),
    };
}

/// While Claude Code works, its fullscreen view follows new output: the text moves up under a
/// drag, and the selection grows to the top of the screen. One notch up makes the view stay, and
/// the start of the selection stays on its text. The release sends the notch back.
fn holdViewForDrag(sess: *session_mod.Session, mouse_track: *MouseTrackState) void {
    if (!sess.claudeIsWorking()) return;
    mouse_track.view_held = true;
    sendWheelNotch(sess, mouse_track, .wheel_up);
}

fn sendWheelNotch(sess: *session_mod.Session, mouse_track: *const MouseTrackState, kind: key_encoder.MouseEventKind) void {
    sess.sendMouse(key_encoder.mouseEvent(kind, 0, mouse_track.last, 0));
}

fn pasteClipboard(ws: *workspace_mod.Workspace, io: std.Io) void {
    const active = ws.activeSession() orelse return;

    if (!sdl.SDL_HasClipboardText() and hasClipboardImage()) {
        active.writeInput(if (builtin.os.tag == .windows) "\x1bv" else "\x16");
        return;
    }

    const raw = sdl.SDL_GetClipboardText();
    if (raw == null) return;
    defer sdl.SDL_free(raw);
    const slice = std.mem.span(raw);
    if (slice.len == 0) {
        if (hasClipboardImage()) {
            active.writeInput(if (builtin.os.tag == .windows) "\x1bv" else "\x16");
        }
        return;
    }

    active.mutex.lockUncancelable(io);
    const bracketed = active.terminal.modes.get(.bracketed_paste);
    active.mutex.unlock(io);

    // The clipboard is not typed text: ESC[201~ inside it would close bracketed paste and the
    // rest would run as commands. Line breaks and tabs stay.
    if (bracketed) active.writeInput("\x1b[200~");
    writeCleanInput(active, slice, .whitespace);
    if (bracketed) active.writeInput("\x1b[201~");
}

fn pasteClipboardIntoBuf(buf: []u8, len: *usize) void {
    const raw = sdl.SDL_GetClipboardText();
    if (raw == null) return;
    defer sdl.SDL_free(raw);
    const slice = std.mem.span(raw);
    // Keep single-line inputs clean by replacing newlines with spaces
    for (slice) |b| {
        if (len.* >= buf.len) break;
        if (b == '\r') continue;
        buf[len.*] = if (b == '\n') ' ' else b;
        len.* += 1;
    }
}

/// The edit buffer limited to the field's capacity (tags are short).
fn editBuf(ws: *workspace_mod.Workspace) []u8 {
    const max_len: usize = if (ws.edit_mode == .edit_tag) 22 else ws.edit_buf.len;
    return ws.edit_buf[0..max_len];
}

/// Saves the open rename/tag field (Enter, or focus moving elsewhere). Escape cancels instead.
/// An empty name clears the custom name, so the tab goes back to its automatic title.
fn commitEdit(ws: *workspace_mod.Workspace) void {
    if (ws.edit_mode == .none) return;
    if (ws.findTab(ws.edit_tab_id)) |tab| {
        const val = ws.edit_buf[0..ws.edit_len];
        if (ws.edit_mode == .rename_tab) tab.setCustomName(val) else tab.setTag(val);
        ws.saveStateAtomic();
    }
    ws.edit_mode = .none;
    ws.edit_tab_id = 0;
}

fn startEdit(ws: *workspace_mod.Workspace, tab: *workspace_mod.Tab, mode: workspace_mod.InlineEditMode, io: std.Io) void {
    var tmp_buf: [128]u8 = undefined;
    const init_txt = switch (mode) {
        .rename_tab => tab.displayName(io, &tmp_buf),
        .edit_tag => tab.tagSlice(),
        .none => "",
    };
    const n = sanitize.truncateUtf8(init_txt, ws.edit_buf.len).len;
    @memcpy(ws.edit_buf[0..n], init_txt[0..n]);
    ws.edit_len = n;
    ws.edit_line.selectAll(n);
    ws.edit_mode = mode;
    ws.edit_tab_id = tab.id;
    ws.search_focused = false;
    ws.color_picker_target = .none;
}

fn pixelToCell(pl: renderer_mod.PaneLayout, m: renderer_mod.LayoutMetrics, px: f32, py: f32) mouse.Pos {
    return .at(px - pl.grid_rect.x, py - pl.grid_rect.y, m.cell_w, m.cell_h, pl.cols, pl.rows);
}

fn selectionGridPos(
    pl: renderer_mod.PaneLayout,
    m: renderer_mod.LayoutMetrics,
    px: f32,
    py: f32,
) struct { col: i32, row: i32, rel_x: f64, rel_y: f64, cell_w_u32: u32, screen_h_u32: u32 } {
    const cell = pixelToCell(pl, m, px, py);
    const cell_w_u32: u32 = @max(@as(u32, 1), @as(u32, @intFromFloat(@round(m.cell_w))));
    const screen_h_u32: u32 = @max(@as(u32, 1), @as(u32, @intFromFloat(@round(pl.grid_rect.h))));
    const raw_col_f = (px - pl.grid_rect.x) / @max(1.0, m.cell_w);
    const clamped_col_f = std.math.clamp(raw_col_f, 0.0, @as(f32, @floatFromInt(pl.cols)));
    const rel_x: f64 = @as(f64, clamped_col_f) * @as(f64, @floatFromInt(cell_w_u32));
    const rel_y: f64 = @as(f64, py - pl.grid_rect.y);
    return .{
        .col = cell.col,
        .row = cell.row,
        .rel_x = rel_x,
        .rel_y = rel_y,
        .cell_w_u32 = cell_w_u32,
        .screen_h_u32 = screen_h_u32,
    };
}

fn appendTextToBuf(buf: []u8, len: *usize, txt: []const u8) void {
    const part = sanitize.truncateUtf8(txt, buf.len - len.*);
    @memcpy(buf[len.*..][0..part.len], part);
    len.* += part.len;
}

fn updateHoveredLink(
    ws: *workspace_mod.Workspace,
    rend: *renderer_mod.Renderer,
    mx: f32,
    my: f32,
    mouse_track: *MouseTrackState,
) bool {
    const had_link = rend.hovered_link != null;
    const mod = sdl.SDL_GetModState();
    const link_mod = if (builtin.os.tag == .macos)
        (mod & sdl.SDL_KMOD_GUI) != 0
    else
        (mod & sdl.SDL_KMOD_CTRL) != 0;

    if (link_mod and !ws.history_palette_open and !ws.cmd_palette_open and !ws.branch_picker_open and ws.color_picker_target == .none and rend.layout.term_rect.contains(mx, my)) {
        if (rend.paneIndexAt(mx, my)) |pidx| {
            if (ws.activeTab()) |tab| {
                if (pidx < tab.panes.items.len) {
                    const pl = rend.layout.panes[pidx];
                    if (pl.grid_rect.contains(mx, my)) {
                        const cell = pixelToCell(pl, rend.layout, mx, my);
                        var url_buf: [url_detect.max_url_bytes]u8 = undefined;
                        if (tab.panes.items[pidx].urlAtViewportCell(cell.col, cell.row, &url_buf)) |link| {
                            var hl: renderer_mod.HoveredLink = .{
                                .pane_idx = pidx,
                                .start_row = link.start_row,
                                .start_col = link.start_col,
                                .end_row = link.end_row,
                                .end_col = link.end_col,
                                .url_len = link.url.len,
                            };
                            @memcpy(hl.url_buf[0..hl.url_len], link.url[0..hl.url_len]);
                            rend.hovered_link = hl;
                            if (!mouse_track.cursor_is_pointer) {
                                if (mouse_track.cursor_pointer) |c| _ = sdl.SDL_SetCursor(c);
                                mouse_track.cursor_is_pointer = true;
                            }
                            return true;
                        }
                    }
                }
            }
        }
    }

    rend.hovered_link = null;
    if (mouse_track.cursor_is_pointer) {
        if (mouse_track.cursor_default) |c| _ = sdl.SDL_SetCursor(c);
        mouse_track.cursor_is_pointer = false;
    }
    return had_link;
}

/// Shows the resize pointer over the edge of the sidebar.
fn updateResizeCursor(rend: *const renderer_mod.Renderer, mx: f32, my: f32, mouse_track: *MouseTrackState) void {
    const on_edge = if (rend.hitTest(mx, my)) |hit| hit.kind == .sidebar_edge else false;
    if (on_edge == mouse_track.cursor_is_resize) return;
    mouse_track.cursor_is_resize = on_edge;
    const next = if (on_edge)
        mouse_track.cursor_resize
    else if (mouse_track.cursor_is_pointer)
        mouse_track.cursor_pointer
    else
        mouse_track.cursor_default;
    if (next) |c| _ = sdl.SDL_SetCursor(c);
}

/// Writes text that the user did not type (suggestion, saved command, clipboard, file name)
/// to the shell without its control bytes: a carriage return in it would run a command.
/// Whether a tab shows an animated state in the sidebar: working, or waiting for the user.
fn anyTabAnimates(ws: *workspace_mod.Workspace) bool {
    for (ws.tabs.items) |tab| {
        for (tab.panes.items) |p| {
            p.mutex.lockUncancelable(ws.io);
            const status = p.status;
            p.mutex.unlock(ws.io);
            if (status == .running or status == .waiting_input) return true;
        }
    }
    return false;
}

fn writeCleanInput(active: *session_mod.Session, text: []const u8, keep: sanitize.Keep) void {
    var pos: usize = 0;
    while (sanitize.nextRun(text, &pos, keep)) |run| active.writeInput(run);
}

fn acceptAutocompleteSuggestion(ws: *workspace_mod.Workspace, idx: usize) void {
    if (idx >= ws.ac_count) return;
    const active = ws.activeSession() orelse return;
    const cmd = ws.ac_suggestions[idx].cmd;
    if (cmd.len == 0) return;

    const prefix = ws.ac_prefix[0..ws.ac_prefix_len];
    if (ws.ac_cursor_at_end and cmd.len > prefix.len and std.ascii.eqlIgnoreCase(cmd[0..prefix.len], prefix)) {
        writeCleanInput(active, cmd[prefix.len..], .none);
    } else {
        active.writeInput("\x15");
        writeCleanInput(active, cmd, .none);
    }
    ws.ac_dismissed = true;
    ws.ac_count = 0;
}

fn acceptCommandPaletteItem(ws: *workspace_mod.Workspace, idx: usize, run_now: bool) void {
    ws.cmd_palette_open = false;
    if (idx >= ws.cmd_count) return;
    const active = ws.activeSession() orelse return;
    const cmd = ws.cmd_results[idx].cmd;
    if (cmd.len == 0) return;

    active.writeInput("\x15");
    writeCleanInput(active, cmd, .none);
    if (run_now) active.writeInput("\r");
    ws.ac_dismissed = true;
    ws.ac_count = 0;
}

fn acceptBranchPickerRow(ws: *workspace_mod.Workspace, row_idx: usize) void {
    ws.branch_picker_open = false;
    const active = ws.activeSession() orelse return;
    var cmd_buf: [160]u8 = undefined;
    const cmd: []const u8 = if (row_idx < ws.branch_filtered_count) blk: {
        const entry = ws.branch_all[ws.branch_filtered[row_idx]];
        if (entry.is_current) return;
        const name = entry.slice();
        if (!git_info.isValidBranchName(name)) return;
        break :blk std.fmt.bufPrint(&cmd_buf, "git checkout {s}", .{name}) catch return;
    } else if (ws.branchCanCreate()) blk: {
        const new_name = ws.branchQueryTrimmed();
        break :blk std.fmt.bufPrint(&cmd_buf, "git checkout -b {s}", .{new_name}) catch return;
    } else return;

    active.writeInput("\x15");
    writeCleanInput(active, cmd, .none);
    active.writeInput("\r");
    active.last_git_check_ms = 0;
    ws.ac_dismissed = true;
    ws.ac_count = 0;
}

fn relaunchSavedPaneCommand(ws: *workspace_mod.Workspace) void {
    const active = ws.activeSession() orelse return;
    var cmd_buf: [session_mod.max_command_bytes]u8 = undefined;
    var cmd_len: usize = 0;
    {
        active.mutex.lockUncancelable(ws.io);
        // The folder of the command is not there: it would run in the home folder.
        const rc = if (active.cwd_held) "" else active.relaunchSlice();
        cmd_len = @min(rc.len, cmd_buf.len);
        @memcpy(cmd_buf[0..cmd_len], rc[0..cmd_len]);
        active.mutex.unlock(ws.io);
    }
    if (cmd_len == 0) return;
    active.writeInput("\x15");
    writeCleanInput(active, cmd_buf[0..cmd_len], .none);
    active.writeInput("\r");
}

fn acceptHistoryPaletteItem(ws: *workspace_mod.Workspace, idx: usize, run_now: bool) void {
    ws.history_palette_open = false;
    if (idx >= ws.history_count) return;
    const active = ws.activeSession() orelse return;
    const cmd = ws.history_results[idx].cmd;
    if (cmd.len == 0) return;

    active.writeInput("\x15");
    writeCleanInput(active, cmd, .none);
    if (run_now) active.writeInput("\r");
    ws.ac_dismissed = true;
    ws.ac_count = 0;
}

fn updateSidebarScrollFromMouse(
    ws: *workspace_mod.Workspace,
    rend: *const renderer_mod.Renderer,
    mouse_y: f32,
    dpi_scale: f32,
) void {
    if (rend.sidebar_max_scroll <= 0.5) {
        ws.sidebar_scroll_y = 0;
        return;
    }
    const list_r = rend.sidebar_list_rect;
    const track_y = list_r.y + 2.0 * dpi_scale;
    const track_h = @max(16.0, list_r.h - 4.0 * dpi_scale);
    const visible_ratio = std.math.clamp(list_r.h / @max(1.0, rend.sidebar_content_h), 0.08, 1.0);
    const thumb_h = @max(22.0 * dpi_scale, track_h * visible_ratio);
    const usable = @max(1.0, track_h - thumb_h);
    const frac = std.math.clamp((mouse_y - track_y - thumb_h * 0.5) / usable, 0.0, 1.0);
    ws.sidebar_scroll_y = frac * rend.sidebar_max_scroll;
}

fn popUtf8Char(buf: []u8, len: *usize) void {
    if (len.* == 0) return;
    var i = len.* - 1;
    while (i > 0 and (buf[i] & 0xC0) == 0x80) : (i -= 1) {}
    len.* = i;
}
