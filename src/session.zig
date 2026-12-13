const std = @import("std");
const builtin = @import("builtin");
const ghostty_vt = @import("ghostty-vt");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const pty_mod = @import("pty.zig");
const url_detect = @import("url_detect.zig");
const image_preview = @import("image_preview.zig");
const sanitize = @import("sanitize.zig");

pub const TaskStatus = enum {
    idle,
    running,
    done,
    waiting_input,
    exited,
};

pub const BlockRecord = struct {
    command: [128]u8 = undefined,
    command_len: usize = 0,
    exit_code: ?i32 = null,
    duration_ms: u64 = 0,
    finished: bool = false,

    pub fn commandSlice(self: *const BlockRecord) []const u8 {
        return self.command[0..self.command_len];
    }

    pub fn setCommand(self: *BlockRecord, s: []const u8) void {
        const n = @min(s.len, self.command.len);
        @memcpy(self.command[0..n], s[0..n]);
        self.command_len = n;
    }
};

pub const WakeupFn = *const fn (session_id: u64, is_metadata: bool) void;

/// A single terminal tab/session.
/// Heap-allocated so `terminal` has a stable address for `TerminalStream.Handler` callbacks.
/// Designed for 20+ concurrent tabs:
///   - Background tabs NEVER allocate a RenderState or touch the GPU.
///   - Scrollback is strictly capped per tab via Ghostty's page pruner.
///   - Git branch is detected by directly reading `.git/HEAD` (zero process spawns).
pub const Session = struct {
    id: u64,
    group_id: u32,
    gpa: std.mem.Allocator,
    io: std.Io,

    // Core VT state & PTY (always accessed under `mutex`)
    mutex: std.Io.Mutex = .init,
    terminal: ghostty_vt.Terminal,
    stream: ghostty_vt.TerminalStream = undefined,
    stream_initialized: bool = false,
    pty: pty_mod.Pty,

    reader_thread: ?std.Thread = null,
    wakeup_fn: ?WakeupFn = null,

    // Dirty & lifecycle flags (atomic for lock-free UI polling)
    dirty: std.atomic.Value(bool) = .init(true),
    cwd_changed: std.atomic.Value(bool) = .init(false),
    alive: std.atomic.Value(bool) = .init(true),
    closing: std.atomic.Value(bool) = .init(false),

    // Metadata shown in Warp-style vertical sidebar & hover tooltip
    custom_name: [96]u8 = undefined,
    custom_name_len: usize = 0,

    title: [128]u8 = undefined,
    title_len: usize = 0,

    cwd: [512]u8 = undefined,
    cwd_len: usize = 0,

    last_command: [128]u8 = undefined,
    last_command_len: usize = 0,

    // Persisted primary command for 1-click relaunch (`↻`) after restarts (ignores trivial cd/clear/ls)
    relaunch_cmd: [256]u8 = undefined,
    relaunch_cmd_len: usize = 0,
    relaunch_cmd_dirty: bool = false,
    has_run_in_session: bool = false,

    // Active Python VIRTUAL_ENV leaf name reported silently by shell integration
    active_venv: [48]u8 = undefined,
    active_venv_len: usize = 0,

    last_notification: [160]u8 = undefined,
    last_notification_len: usize = 0,
    pending_os_notify: bool = false,
    pending_os_notify_body: [160]u8 = undefined,
    pending_os_notify_body_len: usize = 0,

    git: git_info.GitInfo = .{},
    last_git_check_ms: i64 = 0,

    // Task / Agent (Claude Code) tracking & prompt state (for Warp-style inline autocomplete)
    status: TaskStatus = .idle,
    is_claude: bool = false,
    unread: bool = false,
    at_prompt: bool = false,
    has_pending_history: bool = false,
    pending_history_cmd: [256]u8 = undefined,
    pending_history_len: usize = 0,
    last_exit_code: ?i32 = null,
    cmd_start_ms: i64 = 0,
    last_duration_ms: u64 = 0,
    last_output_ms: i64 = 0,
    last_sidebar_notify_ms: i64 = 0,

    // Recent OSC 133 command blocks metadata (capped ring)
    blocks: std.ArrayList(BlockRecord) = .empty,

    // Viewport dimensions in cells
    cols: u16,
    rows: u16,
    cell_w_px: u32 = 8,
    cell_h_px: u32 = 16,

    // Native Ghostty scrollback-tracked selection gesture (Pin-based: survives scrolling & streaming!)
    sel_gesture: ghostty_vt.SelectionGesture = .init,

    // Viewport snapshot used to re-anchor a selection after a TUI full redraw (e.g. Claude Code's
    // ESC[2J ESC[3J) erases its rows. Ghostty marks those pins garbage and moves them to the
    // top-left, which made copies grab text from the top of the screen.
    sel_repair: ?SelSnapshot = null,
    // Last bytes of the previous PTY chunk: a clear sequence can be split across two reads.
    clear_tail: [3]u8 = undefined,
    clear_tail_len: usize = 0,

    // Secret shared with the shell integration only. The integration sends it with each
    // command, so a "command started" mark printed by any other program is not believed.
    nonce: [32]u8 = undefined,
    nonce_len: usize = 0,
    trusted_cmd: [256]u8 = undefined,
    trusted_cmd_len: usize = 0,
    has_trusted_cmd: bool = false,

    // Pending OSC 52 / Kitty clipboard write decoded on the PTY reader thread, applied on the UI thread
    pending_clipboard: ?[:0]u8 = null,
    has_pending_clipboard: std.atomic.Value(bool) = .init(false),

    pub const CreateOptions = struct {
        id: u64,
        group_id: u32,
        cols: u16,
        rows: u16,
        cwd: []const u8,
        shell_override: []const u8 = "",
        integration_script: []const u8 = "",
        custom_name: []const u8 = "",
        saved_relaunch_cmd: []const u8 = "",
        cfg: *const config.AppConfig,
        wakeup_fn: ?WakeupFn = null,
    };

    pub fn create(io: std.Io, gpa: std.mem.Allocator, opts: CreateOptions) !*Session {
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);

        // Build Ghostty terminal with the theme's palette & strict scrollback memory budget
        var vt_colors: ghostty_vt.Terminal.Colors = .default;
        setThemeColors(&vt_colors);

        const term = try ghostty_vt.Terminal.init(io, gpa, .{
            .cols = @max(@as(u16, 10), opts.cols),
            .rows = @max(@as(u16, 4), opts.rows),
            .max_scrollback_bytes = opts.cfg.max_scrollback_bytes,
            .max_scrollback_lines = opts.cfg.max_scrollback_lines,
            .colors = vt_colors,
            .default_cursor_style = .bar,
            .default_cursor_blink = true,
            .kitty_image_storage_limit = 64 * 1024 * 1024,
            // Images arrive inline only. Loading by path would let program output make Zarp
            // read local files.
            .kitty_image_loading_limits = .{
                .file = false,
                .temporary_file = .disabled,
                .shared_memory = false,
            },
        });
        errdefer {
            var t = term;
            t.deinit(gpa);
        }

        var nonce_raw: [16]u8 = undefined;
        io.randomSecure(&nonce_raw) catch io.random(&nonce_raw);
        const nonce_hex = std.fmt.bytesToHex(nonce_raw, .lower);
        ensureLocalHostName();

        const pty = try pty_mod.Pty.spawn(gpa, .{
            .nonce = &nonce_hex,
            .cols = @max(@as(u16, 10), opts.cols),
            .rows = @max(@as(u16, 4), opts.rows),
            .cwd = opts.cwd,
            .shell_override = opts.shell_override,
            .integration_script = opts.integration_script,
        });
        errdefer {
            var p = pty;
            p.close();
        }

        self.* = .{
            .id = opts.id,
            .group_id = opts.group_id,
            .gpa = gpa,
            .io = io,
            .terminal = term,
            .pty = pty,
            .wakeup_fn = opts.wakeup_fn,
            .cols = @max(@as(u16, 10), opts.cols),
            .rows = @max(@as(u16, 4), opts.rows),
            .nonce = nonce_hex,
            .nonce_len = nonce_hex.len,
        };

        self.setCwd(opts.cwd);
        if (opts.custom_name.len > 0) {
            self.setCustomName(opts.custom_name);
        }
        self.git = git_info.detect(io, self.cwdSlice());
        self.last_git_check_ms = nowMs(io);
        self.last_output_ms = self.last_git_check_ms;
        if (opts.saved_relaunch_cmd.len > 0) {
            const rn = @min(opts.saved_relaunch_cmd.len, self.relaunch_cmd.len);
            @memcpy(self.relaunch_cmd[0..rn], opts.saved_relaunch_cmd[0..rn]);
            self.relaunch_cmd_len = rn;
        }

        // Wire Ghostty VT stream + full Effects callbacks (now that `self` has a permanent heap address!)
        self.stream = self.terminal.vtStream();
        self.stream.handler.effects = .{
            .write_pty = &onWritePty,
            .bell = &onBell,
            .desktop_notification = &onDesktopNotification,
            .drop = null,
            .color_scheme = &onColorScheme,
            .device_attributes = &onDeviceAttributes,
            .enquiry = null,
            .size = &onSizeQuery,
            .title_changed = &onTitleChanged,
            .pwd_changed = &onPwdChanged,
            .progress_report = &onProgressReport,
            .program_status = &onProgramStatus,
            .semantic_prompt = &onSemanticPrompt,
            .reset = &onReset,
            .resize_window = null,
            .clipboard_write = &onClipboardWrite,
            .clipboard_read = null,
            .xtversion = &onXtVersion,
            .render_hold = null,
        };
        self.stream_initialized = true;

        // Spawn dedicated blocking PTY reader thread (0% CPU when shell is idle!)
        self.reader_thread = try std.Thread.spawn(.{ .stack_size = config.worker_stack_size }, readerThreadMain, .{self});
        return self;
    }

    /// Starts shutdown without waiting: signals the shell and wakes the reader thread.
    /// Calling this on every session first lets app exit close them all in parallel.
    pub fn beginClose(self: *Session) void {
        self.closing.store(true, .release);
        self.pty.close();
    }

    pub fn destroy(self: *Session) void {
        self.beginClose();
        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        if (@hasDecl(pty_mod.Pty, "finalize")) self.pty.finalize();
        if (self.stream_initialized) {
            self.stream.deinit();
            self.stream_initialized = false;
        }
        self.sel_gesture.deinit(&self.terminal);
        if (self.pending_clipboard) |buf| {
            self.gpa.free(buf);
            self.pending_clipboard = null;
        }
        self.blocks.deinit(self.gpa);
        self.terminal.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn readerThreadMain(self: *Session) void {
        var buf: [16384]u8 = undefined;
        while (!self.closing.load(.acquire)) {
            const n = self.pty.read(&buf) catch break;
            if (n == 0) break;

            const chunk = buf[0..n];
            const now = nowMs(self.io);

            self.mutex.lockUncancelable(self.io);
            self.feedOutput(chunk);
            self.last_output_ms = now;
            if (self.status == .idle and n > 32) {
                // Heuristically recognize sustained activity when shell doesn't emit OSC 133
                self.checkClaudeHeuristics(chunk);
            } else {
                self.checkClaudeHeuristics(chunk);
            }
            const should_notify_sidebar = (now - self.last_sidebar_notify_ms) >= 180;
            if (should_notify_sidebar) {
                self.last_sidebar_notify_ms = now;
            }
            self.mutex.unlock(self.io);

            self.dirty.store(true, .release);
            if (self.wakeup_fn) |wake| {
                const urgent = should_notify_sidebar or self.has_pending_clipboard.load(.acquire);
                wake(self.id, !urgent);
            }
        }

        self.mutex.lockUncancelable(self.io);
        self.status = .exited;
        self.mutex.unlock(self.io);

        self.alive.store(false, .release);
        self.dirty.store(true, .release);
        if (self.wakeup_fn) |wake| {
            wake(self.id, false);
        }
    }

    /// Writes the default colors of the theme in use. A color that a program set (OSC 10/11)
    /// stays until the program resets it.
    fn setThemeColors(colors: *ghostty_vt.Terminal.Colors) void {
        const t = &config.theme;
        colors.background.default = .{ .r = t.term_bg.r, .g = t.term_bg.g, .b = t.term_bg.b };
        colors.foreground.default = .{ .r = t.text_primary.r, .g = t.text_primary.g, .b = t.text_primary.b };
        for (t.ansi_palette, 0..) |col, i| {
            colors.palette.set(@intCast(i), .{ .r = col.r, .g = col.g, .b = col.b });
        }
    }

    /// Repaints the terminal in the theme in use. Call on the UI thread after `config.setTheme`.
    pub fn applyTheme(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
        setThemeColors(&self.terminal.colors);
        // The renderer copies the palette only when the terminal says it changed.
        self.terminal.flags.dirty.palette = true;
        self.mutex.unlock(self.io);
        self.dirty.store(true, .release);
    }

    fn checkClaudeHeuristics(self: *Session, chunk: []const u8) void {
        if (!self.is_claude and !self.at_prompt) {
            if (std.mem.indexOf(u8, chunk, "Claude Code") != null or
                std.mem.indexOf(u8, chunk, "\xe2\x9c\xb3") != null) // ✳ U+2733
            {
                self.is_claude = true;
            }
        }
    }

    pub fn writeInput(self: *Session, data: []const u8) void {
        if (!self.alive.load(.acquire) or data.len == 0) return;
        // Clear selection and snap viewport back to bottom on typing
        self.mutex.lockUncancelable(self.io);
        self.sel_repair = null;
        self.terminal.screens.active.clearSelection();
        self.terminal.scrollViewport(.bottom);
        self.mutex.unlock(self.io);
        self.pty.write(data) catch {};
    }

    pub fn resize(self: *Session, cols: u16, rows: u16, cell_w_px: u32, cell_h_px: u32) void {
        const c = @max(@as(u16, 10), cols);
        const r = @max(@as(u16, 4), rows);
        if (c == self.cols and r == self.rows and cell_w_px == self.cell_w_px and cell_h_px == self.cell_h_px) {
            return;
        }
        self.mutex.lockUncancelable(self.io);
        self.cols = c;
        self.rows = r;
        self.cell_w_px = cell_w_px;
        self.cell_h_px = cell_h_px;
        self.terminal.resize(self.gpa, .{
            .cols = c,
            .rows = r,
            .cell_size_px = .{ .width = cell_w_px, .height = cell_h_px },
        }) catch {};
        self.mutex.unlock(self.io);

        self.pty.resize(c, r) catch {};
        self.dirty.store(true, .release);
    }

    pub fn scrollBy(self: *Session, delta_rows: isize) void {
        self.mutex.lockUncancelable(self.io);
        self.terminal.scrollViewport(.{ .delta = delta_rows });
        self.mutex.unlock(self.io);
        self.dirty.store(true, .release);
    }

    pub fn refreshGitIfStale(self: *Session, now_ms: i64, interval_ms: i64) void {
        if (now_ms - self.last_git_check_ms < interval_ms) return;
        self.last_git_check_ms = now_ms;

        var cwd_copy: [512]u8 = undefined;
        var cwd_len: usize = 0;
        self.mutex.lockUncancelable(self.io);
        cwd_len = self.cwd_len;
        @memcpy(cwd_copy[0..cwd_len], self.cwd[0..cwd_len]);
        self.mutex.unlock(self.io);

        const fresh = git_info.detect(self.io, cwd_copy[0..cwd_len]);

        self.mutex.lockUncancelable(self.io);
        self.git = fresh;
        self.mutex.unlock(self.io);
    }

    // ---- Helpers for text fields (call with mutex held or on main thread snapshot) ----

    pub fn displayName(self: *const Session) []const u8 {
        if (self.custom_name_len > 0) return self.custom_name[0..self.custom_name_len];
        if (self.title_len > 0) return self.title[0..self.title_len];
        if (self.last_command_len > 0) return self.last_command[0..self.last_command_len];
        return git_info.baseName(self.cwd[0..self.cwd_len]);
    }

    pub fn cwdSlice(self: *const Session) []const u8 {
        return self.cwd[0..self.cwd_len];
    }

    pub fn setCustomName(self: *Session, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        const n = @min(trimmed.len, self.custom_name.len);
        @memcpy(self.custom_name[0..n], trimmed[0..n]);
        self.custom_name_len = n;
    }

    pub fn setTitle(self: *Session, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        // Ignore raw Windows shell executable paths (e.g. C:\WINDOWS\System32\...\powershell.exe)
        // so the sidebar shows the clean project/folder name until a real command runs.
        if (containsIgnoreCase(trimmed, "\\powershell.exe") or
            containsIgnoreCase(trimmed, "\\pwsh.exe") or
            containsIgnoreCase(trimmed, "\\cmd.exe") or
            std.ascii.eqlIgnoreCase(trimmed, "Windows PowerShell"))
        {
            return;
        }
        const n = @min(trimmed.len, self.title.len);
        @memcpy(self.title[0..n], trimmed[0..n]);
        self.title_len = n;

        // Detect authentic Claude Code window titles set by a running Claude session
        // (e.g. "✳ Session title" or "Claude Code" — never raw shell preexec "claude")
        if (!self.at_prompt and (std.mem.indexOf(u8, trimmed, "\xe2\x9c\xb3") != null or
            std.mem.indexOf(u8, trimmed, "Claude Code") != null))
        {
            self.is_claude = true;
        }
    }

    pub fn setCwd(self: *Session, raw: []const u8) void {
        self.cwd_len = git_info.normalizePath(raw, &self.cwd);
    }

    /// Shows a command in the tab without saving it: its source is not proven.
    pub fn setDisplayCommand(self: *Session, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        const n = @min(trimmed.len, self.last_command.len);
        @memcpy(self.last_command[0..n], trimmed[0..n]);
        self.last_command_len = n;
        self.has_run_in_session = true;
    }

    pub fn setLastCommand(self: *Session, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        const n = @min(trimmed.len, self.last_command.len);
        @memcpy(self.last_command[0..n], trimmed[0..n]);
        self.last_command_len = n;
        self.has_run_in_session = true;
        if (isMeaningfulRelaunchCmd(trimmed)) {
            const rn = @min(trimmed.len, self.relaunch_cmd.len);
            if (rn != self.relaunch_cmd_len or !std.mem.eql(u8, self.relaunch_cmd[0..self.relaunch_cmd_len], trimmed[0..rn])) {
                @memcpy(self.relaunch_cmd[0..rn], trimmed[0..rn]);
                self.relaunch_cmd_len = rn;
                self.relaunch_cmd_dirty = true;
            }
        }
    }

    pub fn relaunchSlice(self: *const Session) []const u8 {
        return self.relaunch_cmd[0..self.relaunch_cmd_len];
    }

    pub fn activeVenvSlice(self: *const Session) []const u8 {
        return self.active_venv[0..self.active_venv_len];
    }

    fn queueOsNotify(self: *Session, body: []const u8) void {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        const msg = if (trimmed.len > 0) trimmed else "Task finished";
        const n = @min(msg.len, self.pending_os_notify_body.len);
        @memcpy(self.pending_os_notify_body[0..n], msg[0..n]);
        self.pending_os_notify_body_len = n;
        self.pending_os_notify = true;
    }

    pub fn setNotification(self: *Session, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        const n = @min(trimmed.len, self.last_notification.len);
        @memcpy(self.last_notification[0..n], trimmed[0..n]);
        self.last_notification_len = n;
    }

    const word_boundary_codepoints = [_]u21{
        0, ' ', '\t', '\'', '"', '│', '`', '|', ':', ';', ',', '(', ')', '[', ']', '{', '}', '<', '>', '$',
    };

    const SelSnapshot = struct {
        alt_screen: bool,
        // Index of the last screen row when the snapshot was taken.
        bottom_y: u32,
        // The redraw used synchronized output (DEC 2026): its end marks the frame as complete.
        saw_sync: bool = false,
        // Selection bounds as (column, rows above the bottom of the screen); null when there is no selection.
        sel: ?struct { sx: u16, sy: u32, ex: u16, ey: u32, rect: bool },
        // Drag anchor of the in-progress gesture, same coordinates.
        anchor: ?struct { x: u16, y: u32 },
    };

    /// Index of the last row of the screen (scrollback + active area).
    fn screenBottomY(screen: anytype) ?u32 {
        const br = screen.pages.getBottomRight(.screen) orelse return null;
        const pt = screen.pages.pointFromPin(.screen, br) orelse return null;
        return pt.screen.y;
    }

    /// Converts a pin to (column, rows above the bottom). Bottom-relative coordinates survive a
    /// redraw that reprints the same frame, even if the scrollback length changes.
    fn bottomCoord(screen: anytype, bottom_y: u32, p: ghostty_vt.Pin) ?struct { x: u16, y: u32 } {
        if (p.garbage) return null;
        const pt = screen.pages.pointFromPin(.screen, p) orelse return null;
        if (pt.screen.y > bottom_y) return null;
        return .{ .x = pt.screen.x, .y = bottom_y - pt.screen.y };
    }

    fn pinFromBottom(screen: anytype, bottom_y: u32, x: u16, dy: u32) ?ghostty_vt.Pin {
        if (dy > bottom_y) return null;
        const max_x: u16 = if (screen.pages.cols > 0) screen.pages.cols - 1 else 0;
        return screen.pages.pin(.{ .screen = .{ .x = @min(x, max_x), .y = bottom_y - dy } });
    }

    /// True when the chunk erases the whole display or scrollback (Claude Code repaints with
    /// ESC[2J ESC[3J ESC[H). Ghostty then moves the selection pins to the top of the screen.
    fn chunkClearsDisplay(chunk: []const u8) bool {
        for (clear_sequences) |seq| {
            if (std.mem.indexOf(u8, chunk, seq) != null) return true;
        }
        return false;
    }

    const clear_sequences = [_][]const u8{ "\x1b[3J", "\x1b[2J", "\x1bc" };

    /// True when a clear sequence starts in `tail` (the end of the previous chunk) and ends in `chunk`.
    fn clearSplitAcross(tail: []const u8, chunk: []const u8) bool {
        for (clear_sequences) |seq| {
            var k: usize = 1;
            while (k < seq.len) : (k += 1) {
                if (std.mem.endsWith(u8, tail, seq[0..k]) and std.mem.startsWith(u8, chunk, seq[k..])) return true;
            }
        }
        return false;
    }

    /// Keeps the last bytes of the output stream for `clearSplitAcross`.
    fn rememberClearTail(self: *Session, chunk: []const u8) void {
        const cap = self.clear_tail.len;
        if (chunk.len >= cap) {
            @memcpy(self.clear_tail[0..cap], chunk[chunk.len - cap ..]);
            self.clear_tail_len = cap;
            return;
        }
        const keep = @min(self.clear_tail_len, cap - chunk.len);
        std.mem.copyForwards(u8, self.clear_tail[0..keep], self.clear_tail[self.clear_tail_len - keep .. self.clear_tail_len]);
        @memcpy(self.clear_tail[keep .. keep + chunk.len], chunk);
        self.clear_tail_len = keep + chunk.len;
    }

    /// Captures the selection and drag anchor in bottom-relative coordinates. Caller holds the mutex.
    fn snapshotSelection(self: *Session) ?SelSnapshot {
        const screen = self.terminal.screens.active;
        const anchor_pin = self.sel_gesture.validatedLeftClickPin(&self.terminal.screens);
        if (screen.selection == null and anchor_pin == null) return null;
        const bottom_y = screenBottomY(screen) orelse return null;

        var snap: SelSnapshot = .{
            .alt_screen = self.terminal.screens.active_key == .alternate,
            .bottom_y = bottom_y,
            .sel = null,
            .anchor = null,
        };
        if (screen.selection) |sel| {
            const s = bottomCoord(screen, bottom_y, sel.start()) orelse return null;
            const e = bottomCoord(screen, bottom_y, sel.end()) orelse return null;
            snap.sel = .{ .sx = s.x, .sy = s.y, .ex = e.x, .ey = e.y, .rect = sel.rectangle };
        }
        if (anchor_pin) |ap| {
            const a = bottomCoord(screen, bottom_y, ap.*) orelse return null;
            snap.anchor = .{ .x = a.x, .y = a.y };
        }
        return snap;
    }

    /// True when output erased the rows under the selection or the drag anchor. Caller holds the mutex.
    fn selectionPinsErased(self: *Session) bool {
        const screen = self.terminal.screens.active;
        if (screen.selection) |sel| {
            if (sel.start().garbage or sel.end().garbage) return true;
        }
        if (self.sel_gesture.left_click_pin) |ap| {
            if (ap.garbage) return true;
        }
        return false;
    }

    /// Drops the selection and the drag anchor. Caller holds the mutex.
    fn dropSelectionState(self: *Session) void {
        self.terminal.screens.active.clearSelection();
        self.sel_gesture.reset(&self.terminal);
        self.sel_repair = null;
    }

    /// Output must stop for this long before a redraw that gave no other end signal counts as finished.
    const sel_repair_quiet_ms: i64 = 60;

    /// Re-anchors a selection moved by a redraw onto the same cells of the reprinted frame, once
    /// the frame is complete. Re-anchoring on a half-printed frame leaves the pins on rows that
    /// then scroll away, and the selection ends at the top of the screen. `quiet` is true when
    /// output has stopped. Returns true while the repair is still waiting. Caller holds the mutex.
    fn applySelectionRepair(self: *Session, quiet: bool) bool {
        const snap = self.sel_repair orelse return false;
        const in_sync = self.terminal.modes.get(.synchronized_output);
        const screen = self.terminal.screens.active;
        const bottom_now = screenBottomY(screen);
        // The screen is as long as before the clear: every row above the old bottom is reprinted.
        const regained = if (bottom_now) |b| b >= snap.bottom_y else false;
        if (!quiet and (in_sync or !(regained or snap.saw_sync))) return true;

        self.sel_repair = null;
        if (snap.alt_screen != (self.terminal.screens.active_key == .alternate)) {
            self.dropSelectionState();
            return false;
        }
        // A frame that grew keeps its rows at the same distance from the top; otherwise count from the bottom.
        const bottom_y = if (regained) snap.bottom_y else bottom_now orelse {
            self.dropSelectionState();
            return false;
        };

        if (snap.anchor) |a| {
            // No anchor left means the drag already ended: only the selection needs repair.
            if (self.sel_gesture.validatedLeftClickPin(&self.terminal.screens)) |ap| {
                const np = pinFromBottom(screen, bottom_y, a.x, a.y) orelse {
                    self.dropSelectionState();
                    return false;
                };
                ap.* = np;
            }
        }
        self.dirty.store(true, .release);
        if (snap.sel) |s| {
            const sp = pinFromBottom(screen, bottom_y, s.sx, s.sy);
            const ep = pinFromBottom(screen, bottom_y, s.ex, s.ey);
            if (sp != null and ep != null) {
                screen.select(ghostty_vt.Selection.init(sp.?, ep.?, s.rect)) catch screen.clearSelection();
            } else {
                screen.clearSelection();
            }
        } else {
            screen.clearSelection();
        }
        return false;
    }

    /// Repair check from the UI thread: output that stopped counts as a finished redraw.
    /// Returns true while the repair is still waiting. Caller holds the mutex.
    fn settleSelectionRepair(self: *Session) bool {
        if (self.sel_repair == null) return false;
        const quiet = (nowMs(self.io) - self.last_output_ms) >= sel_repair_quiet_ms;
        return self.applySelectionRepair(quiet);
    }

    /// Called every UI loop pass. Returns true while a selection repair waits for a redraw to end.
    pub fn tickSelectionRepair(self: *Session) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.settleSelectionRepair();
    }

    /// Feeds PTY output while keeping the selection on the cells the user picked. Caller holds the mutex.
    fn feedOutput(self: *Session, chunk: []const u8) void {
        const clears = chunkClearsDisplay(chunk) or clearSplitAcross(self.clear_tail[0..self.clear_tail_len], chunk);
        self.rememberClearTail(chunk);
        const snap = if (clears and self.sel_repair == null) self.snapshotSelection() else null;
        self.stream.nextSlice(chunk);

        if (self.sel_repair == null and (clears or self.selectionPinsErased())) {
            if (snap) |s| {
                self.sel_repair = s;
                // Hide the moved selection until the redraw finishes.
                self.terminal.screens.active.clearSelection();
            } else {
                self.dropSelectionState();
            }
        }
        if (self.sel_repair) |*r| {
            if (self.terminal.modes.get(.synchronized_output) or std.mem.indexOf(u8, chunk, "\x1b[?2026") != null) {
                r.saw_sync = true;
            }
            _ = self.applySelectionRepair(false);
        }
    }

    pub fn hasSelection(self: *Session) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = self.settleSelectionRepair();
        return self.terminal.screens.active.selection != null;
    }

    pub fn clearSelection(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.sel_repair = null;
        if (self.terminal.screens.active.selection != null) {
            self.terminal.screens.active.clearSelection();
            self.dirty.store(true, .release);
        }
    }

    pub fn resetSelectionGesture(self: *Session) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.sel_repair = null;
        self.sel_gesture.reset(&self.terminal);
    }

    /// Starts a tracked selection gesture (supports single click, double-click word, triple-click line).
    pub fn pressSelection(self: *Session, col: i32, row: i32, rel_x: f64, rel_y: f64, cell_w: f64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.sel_repair = null;
        const screen = self.terminal.screens.active;
        const max_x: u16 = if (screen.pages.cols > 0) screen.pages.cols - 1 else 0;
        const max_y: u16 = if (screen.pages.rows > 0) screen.pages.rows - 1 else 0;
        const x: u16 = @intCast(std.math.clamp(col, 0, @as(i32, max_x)));
        const y: u16 = @intCast(std.math.clamp(row, 0, @as(i32, max_y)));
        const pin = screen.pages.pin(.{ .viewport = .{ .x = x, .y = y } }) orelse return;

        const sel = self.sel_gesture.press(&self.terminal, .{
            .time = std.Io.Clock.awake.now(self.io),
            .pin = pin,
            .xpos = rel_x,
            .ypos = rel_y,
            .max_distance = @max(cell_w, 12.0),
            .repeat_interval = 450 * std.time.ns_per_ms,
            .word_boundary_codepoints = &word_boundary_codepoints,
        }) catch null;
        screen.select(sel) catch {};
        self.dirty.store(true, .release);
    }

    /// Updates the active tracked selection while dragging; returns the requested autoscroll direction.
    pub fn dragSelection(
        self: *Session,
        col: i32,
        row: i32,
        rel_x: f64,
        rel_y: f64,
        cell_w: u32,
        screen_h: u32,
        rectangle: bool,
    ) ghostty_vt.SelectionGesture.Autoscroll {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Mid-redraw the drag anchor is not on its text yet: keep the gesture as it is.
        if (self.settleSelectionRepair()) return self.sel_gesture.left_drag_autoscroll;
        const screen = self.terminal.screens.active;
        const max_x: u16 = if (screen.pages.cols > 0) screen.pages.cols - 1 else 0;
        const max_y: u16 = if (screen.pages.rows > 0) screen.pages.rows - 1 else 0;
        const x: u16 = @intCast(std.math.clamp(col, 0, @as(i32, max_x)));
        const y: u16 = @intCast(std.math.clamp(row, 0, @as(i32, max_y)));
        const pin = screen.pages.pin(.{ .viewport = .{ .x = x, .y = y } }) orelse return .none;

        if (self.sel_gesture.drag(&self.terminal, .{
            .pin = pin,
            .xpos = rel_x,
            .ypos = rel_y,
            .rectangle = rectangle,
            .word_boundary_codepoints = &word_boundary_codepoints,
            .geometry = .{
                .columns = screen.pages.cols,
                .cell_width = @max(@as(u32, 1), cell_w),
                .padding_left = 0,
                .screen_height = @max(@as(u32, 1), screen_h),
            },
        })) |sel| {
            screen.select(sel) catch {};
            self.dirty.store(true, .release);
        } else if (self.sel_gesture.left_click_behavior == .cell and screen.selection != null) {
            screen.clearSelection();
            self.dirty.store(true, .release);
        }
        return self.sel_gesture.left_drag_autoscroll;
    }

    /// Scrolls the viewport while dragging past the top or bottom edge and extends selection across scrollback.
    pub fn autoscrollSelectionTick(
        self: *Session,
        col: i32,
        row: i32,
        rel_x: f64,
        rel_y: f64,
        cell_w: u32,
        screen_h: u32,
        rectangle: bool,
        steps: usize,
    ) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.settleSelectionRepair()) return false;
        if (self.sel_gesture.left_drag_autoscroll == .none) return false;
        const screen = self.terminal.screens.active;
        const max_x: u16 = if (screen.pages.cols > 0) screen.pages.cols - 1 else 0;
        const max_y: u16 = if (screen.pages.rows > 0) screen.pages.rows - 1 else 0;
        const x: u16 = @intCast(std.math.clamp(col, 0, @as(i32, max_x)));
        const y: u16 = @intCast(std.math.clamp(row, 0, @as(i32, max_y)));

        var changed = false;
        var i: usize = 0;
        while (i < steps) : (i += 1) {
            if (self.sel_gesture.autoscrollTick(&self.terminal, .{
                .viewport = .{ .x = x, .y = y },
                .xpos = rel_x,
                .ypos = rel_y,
                .rectangle = rectangle,
                .word_boundary_codepoints = &word_boundary_codepoints,
                .geometry = .{
                    .columns = screen.pages.cols,
                    .cell_width = @max(@as(u32, 1), cell_w),
                    .padding_left = 0,
                    .screen_height = @max(@as(u32, 1), screen_h),
                },
            })) |sel| {
                screen.select(sel) catch {};
                changed = true;
            } else {
                break;
            }
        }
        if (changed) self.dirty.store(true, .release);
        return changed;
    }

    pub fn releaseSelection(self: *Session, col: i32, row: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = self.settleSelectionRepair();
        const screen = self.terminal.screens.active;
        const max_x: u16 = if (screen.pages.cols > 0) screen.pages.cols - 1 else 0;
        const max_y: u16 = if (screen.pages.rows > 0) screen.pages.rows - 1 else 0;
        const x: u16 = @intCast(std.math.clamp(col, 0, @as(i32, max_x)));
        const y: u16 = @intCast(std.math.clamp(row, 0, @as(i32, max_y)));
        const pin = screen.pages.pin(.{ .viewport = .{ .x = x, .y = y } });
        self.sel_gesture.release(&self.terminal, .{ .pin = pin });
    }

    /// Takes any pending OSC 52 / Kitty clipboard text written by a TUI (e.g. Claude Code).
    /// Caller owns the returned slice and must free it with `self.gpa`.
    pub fn takePendingClipboard(self: *Session) ?[:0]u8 {
        if (!self.has_pending_clipboard.load(.acquire)) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const txt = self.pending_clipboard;
        self.pending_clipboard = null;
        self.has_pending_clipboard.store(false, .release);
        return txt;
    }

    /// Extract tracked selection text using Ghostty's native Selection formatter
    /// (tracks scrollback pins across scrolling/output, unwraps soft-wrapped lines, trims trailing spaces).
    pub fn copySelectionText(self: *Session, gpa: std.mem.Allocator) !?[:0]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // A copy cannot wait: place the selection now, on the frame as it stands.
        _ = self.applySelectionRepair(true);

        const screen = self.terminal.screens.active;
        const sel = screen.selection orelse return null;
        const txt = try screen.selectionString(gpa, .{ .sel = sel, .trim = true });
        if (txt.len == 0) {
            gpa.free(txt);
            return null;
        }
        return txt;
    }

    pub const DetectedLink = struct {
        url: [:0]const u8,
        start_row: i32,
        start_col: i32,
        end_row: i32,
        end_col: i32,
    };

    pub const ImageTag = struct {
        id: u32,
        row: i32,
        start_col: i32,
        end_col: i32,
    };

    /// The `[Image #N]` that Claude Code printed under viewport cell `(col, row)`, if any.
    pub fn imageTagAtViewportCell(self: *Session, col: i32, row: i32) ?ImageTag {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const screen = self.terminal.screens.active;
        const cols: i32 = @intCast(screen.pages.cols);
        const rows: i32 = @intCast(screen.pages.rows);
        if (col < 0 or row < 0 or col >= cols or row >= rows) return null;

        const rp = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = @intCast(row) } }) orelse return null;
        const cells = rp.cells(.all);
        // One byte a cell, so a byte index is a column.
        var line_buf: [1024]u8 = undefined;
        const n = @min(cells.len, line_buf.len);
        for (cells[0..n], 0..) |cell, cx| {
            const cp = cell.codepoint();
            line_buf[cx] = if (cp >= 0x20 and cp < 0x7f) @intCast(cp) else ' ';
        }
        if (col >= n) return null;
        const tag = image_preview.findTag(line_buf[0..n], @intCast(col)) orelse return null;
        return .{ .id = tag.id, .row = row, .start_col = @intCast(tag.start), .end_col = @intCast(tag.end) };
    }

    /// Resolves either an OSC 8 hyperlink or a plain-text URL (even soft-wrapped across rows!)
    /// under viewport cell `(col, row)`. Strictly validates safe schemes (`http/https/mailto`).
    pub fn urlAtViewportCell(self: *Session, col: i32, row: i32, out_url: []u8) ?DetectedLink {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const screen = self.terminal.screens.active;
        const cols: i32 = @intCast(screen.pages.cols);
        const rows: i32 = @intCast(screen.pages.rows);
        if (cols <= 0 or rows <= 0 or col < 0 or row < 0 or col >= cols or row >= rows) return null;

        const target_pin = screen.pages.pin(.{ .viewport = .{
            .x = @intCast(col),
            .y = @intCast(row),
        } }) orelse return null;
        const rac = target_pin.rowAndCell();

        // 1. Native OSC 8 hyperlink on the hovered cell (Claude Code, gh, Vite, Deno, etc.)
        if (rac.cell.hyperlink) {
            const page = target_pin.node.page();
            if (page.lookupHyperlink(rac.cell)) |hl_id| {
                const uri = page.hyperlink_set.get(page.memory, hl_id).uri.slice(page.memory);
                if (url_detect.normalizeSafeUrl(uri, out_url)) |safe| {
                    const row_cells = target_pin.cells(.all);
                    var c0: usize = @intCast(col);
                    while (c0 > 0) {
                        const prev_c = &row_cells[c0 - 1];
                        if (!prev_c.hyperlink) break;
                        const pid = page.lookupHyperlink(prev_c) orelse break;
                        if (pid != hl_id) break;
                        c0 -= 1;
                    }
                    var c1: usize = @intCast(col);
                    while (c1 + 1 < row_cells.len) {
                        const next_c = &row_cells[c1 + 1];
                        if (!next_c.hyperlink) break;
                        const nid = page.lookupHyperlink(next_c) orelse break;
                        if (nid != hl_id) break;
                        c1 += 1;
                    }
                    return .{
                        .url = safe,
                        .start_row = row,
                        .start_col = @intCast(c0),
                        .end_row = row,
                        .end_col = @intCast(c1),
                    };
                }
            }
        }

        // 2. Plain-text URL across soft-wrapped logical rows (up to 4 rows up / 4 rows down)
        var first_row: i32 = row;
        var up_steps: usize = 0;
        while (first_row > 0 and up_steps < 4) : (up_steps += 1) {
            const rp = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = @intCast(first_row) } }) orelse break;
            if (!rp.rowAndCell().row.wrap_continuation) break;
            first_row -= 1;
        }
        var last_row: i32 = row;
        var dn_steps: usize = 0;
        while (last_row + 1 < rows and dn_steps < 4) : (dn_steps += 1) {
            const rp = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = @intCast(last_row) } }) orelse break;
            if (!rp.rowAndCell().row.wrap) break;
            last_row += 1;
        }

        var line_buf: [2048]u8 = undefined;
        var row_map: [2048]i32 = undefined;
        var col_map: [2048]i32 = undefined;
        var line_len: usize = 0;
        var target_idx: ?usize = null;

        var ry = first_row;
        while (ry <= last_row) : (ry += 1) {
            const rp = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = @intCast(ry) } }) orelse break;
            const cells = rp.cells(.all);
            for (cells, 0..) |cell, cx| {
                if (line_len >= line_buf.len) break;
                if (ry == row and @as(i32, @intCast(cx)) == col) {
                    target_idx = line_len;
                }
                const cp = cell.codepoint();
                const ch: u8 = if (cp >= 0x20 and cp < 0x7f) @intCast(cp) else ' ';
                line_buf[line_len] = ch;
                row_map[line_len] = ry;
                col_map[line_len] = @intCast(cx);
                line_len += 1;
            }
        }

        const idx = target_idx orelse return null;
        const span = url_detect.findUrlAtIndex(line_buf[0..line_len], idx) orelse return null;
        const safe = url_detect.normalizeSafeUrl(line_buf[span.start..span.end], out_url) orelse return null;
        return .{
            .url = safe,
            .start_row = row_map[span.start],
            .start_col = col_map[span.start],
            .end_row = row_map[span.end - 1],
            .end_col = col_map[span.end - 1],
        };
    }

    // ---- Ghostty VT Stream Effects Callbacks (called with `self.mutex` held) ----

    fn fromHandler(handler: *ghostty_vt.TerminalStream.Handler) *Session {
        return @alignCast(@fieldParentPtr("terminal", handler.terminal));
    }

    fn onWritePty(handler: *ghostty_vt.TerminalStream.Handler, data: []const u8) void {
        const self = fromHandler(handler);
        // Runs on the reader thread with the mutex held: never wait long for room.
        if (@hasDecl(pty_mod.Pty, "writeWithTimeout")) {
            self.pty.writeWithTimeout(data, 100) catch {};
        } else {
            self.pty.write(data) catch {};
        }
    }

    fn onBell(handler: *ghostty_vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        // Only Claude Code marks the tab unread.
        if (self.is_claude) self.unread = true;
    }

    fn onDesktopNotification(
        handler: *ghostty_vt.TerminalStream.Handler,
        notif: ghostty_vt.StreamAction.ShowDesktopNotification,
    ) void {
        const self = fromHandler(handler);
        const raw = if (notif.body.len > 0) notif.body else notif.title;
        // Command sent by the shell integration with the session secret. A wrong secret is
        // program output that imitates the integration: drop it without a notification.
        if (std.mem.startsWith(u8, raw, sanitize.trusted_cmd_prefix)) {
            if (sanitize.trustedCommand(raw, self.nonce[0..self.nonce_len])) |cmd| {
                const trimmed = std.mem.trim(u8, cmd, " \t");
                if (trimmed.len > 0 and trimmed.len <= self.trusted_cmd.len and !sanitize.hasControl(trimmed)) {
                    @memcpy(self.trusted_cmd[0..trimmed.len], trimmed);
                    self.trusted_cmd_len = trimmed.len;
                    self.has_trusted_cmd = true;
                }
            }
            return;
        }
        // Silent venv telemetry emitted by zarp.ps1 / zarp.zsh on prompt
        const venv_prefix = "__zarp_venv__:";
        if (std.mem.startsWith(u8, raw, venv_prefix)) {
            const vname = std.mem.trim(u8, raw[venv_prefix.len..], " \t\r\n");
            const vn = @min(vname.len, self.active_venv.len);
            @memcpy(self.active_venv[0..vn], vname[0..vn]);
            self.active_venv_len = vn;
            return;
        }

        // Only Claude Code shows a state, a dot or an OS notification. Another program that
        // asks for one is ignored.
        if (!self.is_claude) return;
        if (raw.len > 0) {
            self.setNotification(raw);
        }
        self.unread = true;
        self.status = .done;
        self.queueOsNotify(if (raw.len > 0) raw else "Needs your attention");
    }

    fn onColorScheme(_: *ghostty_vt.TerminalStream.Handler) ?ghostty_vt.device_status.ColorScheme {
        return .dark;
    }

    fn onDeviceAttributes(_: *ghostty_vt.TerminalStream.Handler) ghostty_vt.device_attributes.Attributes {
        return .{};
    }

    fn onSizeQuery(handler: *ghostty_vt.TerminalStream.Handler) ?ghostty_vt.size_report.Size {
        const self = fromHandler(handler);
        return .{
            .rows = self.rows,
            .columns = self.cols,
            .cell_width = @intCast(@max(@as(u32, 1), self.cell_w_px)),
            .cell_height = @intCast(@max(@as(u32, 1), self.cell_h_px)),
        };
    }

    fn onTitleChanged(handler: *ghostty_vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        if (self.terminal.getTitle()) |t| {
            self.setTitle(t);
        }
    }

    fn onPwdChanged(handler: *ghostty_vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        if (self.terminal.getPwd()) |pwd| {
            // A remote session (ssh) reports a path of another machine: it is not a local folder.
            if (!git_info.osc7IsLocal(pwd, g_host_name[0..g_host_name_len])) return;
            self.setCwd(pwd);
            // Force immediate git refresh & debounced workspace auto-save
            self.last_git_check_ms = 0;
            self.cwd_changed.store(true, .release);
        }
    }

    fn onProgressReport(
        handler: *ghostty_vt.TerminalStream.Handler,
        report: ghostty_vt.osc.Command.ProgressReport,
    ) void {
        const self = fromHandler(handler);
        // Only Claude Code shows a state in the tab: a build that reports progress does not.
        if (!self.is_claude) return;
        switch (report.state) {
            .set, .indeterminate => self.status = .running,
            .remove => {
                if (self.status == .running) {
                    self.status = .done;
                    self.unread = true;
                }
            },
            .@"error", .pause => {
                self.status = .waiting_input;
                self.unread = true;
            },
        }
    }

    fn onXtVersion(_: *ghostty_vt.TerminalStream.Handler) []const u8 {
        return "zarp 0.1.0";
    }

    fn onClipboardWrite(
        handler: *ghostty_vt.TerminalStream.Handler,
        write: ghostty_vt.clipboard.Write,
    ) void {
        const self = fromHandler(handler);
        const max_bytes: usize = 1024 * 1024;
        for (write.contents) |item| {
            if (item.mime.len == 0 or ghostty_vt.clipboard.isTextMime(item.mime)) {
                if (item.data.len == 0) {
                    write.reply(.{ .success = .{} });
                    return;
                }
                // Over the limit: refuse. Half a text in the clipboard is worse than none.
                if (item.data.len > max_bytes) {
                    write.reply(.io_error);
                    return;
                }
                const n = item.data.len;
                const buf = self.gpa.allocSentinel(u8, n, 0) catch {
                    write.reply(.io_error);
                    return;
                };
                for (item.data[0..n], 0..) |b, i| {
                    buf[i] = if (b == 0) ' ' else b;
                }
                if (self.pending_clipboard) |old| {
                    self.gpa.free(old);
                }
                self.pending_clipboard = buf;
                self.has_pending_clipboard.store(true, .release);
                write.reply(.{ .success = .{} });
                return;
            }
        }
        write.reply(.unsupported);
    }

    fn onProgramStatus(
        handler: *ghostty_vt.TerminalStream.Handler,
        report: ghostty_vt.osc.Command.ProgramStatus.Report,
    ) void {
        const self = fromHandler(handler);
        if (report.readOption(.app)) |app| {
            if (containsIgnoreCase(app, "claude")) self.is_claude = true;
        }
        // Only Claude Code shows a state in the tab. Reports of other programs are dropped.
        if (!self.is_claude) return;
        if (report.readOption(.msg)) |msg| {
            self.setNotification(msg);
        } else if (report.readOption(.title)) |title| {
            self.setNotification(title);
        }
        switch (report.state) {
            .working => self.status = .running,
            .done => {
                self.status = .done;
                self.unread = true;
                self.queueOsNotify(if (self.last_notification_len > 0) self.last_notification[0..self.last_notification_len] else "Done");
            },
            .blocked, .@"error" => {
                self.status = .waiting_input;
                self.unread = true;
                self.queueOsNotify(if (self.last_notification_len > 0) self.last_notification[0..self.last_notification_len] else "Waiting for input");
            },
            .idle, .clear => self.status = .idle,
        }
    }

    fn onSemanticPrompt(
        handler: *ghostty_vt.TerminalStream.Handler,
        sp: ghostty_vt.SemanticPrompt,
    ) void {
        const self = fromHandler(handler);
        const now = nowMs(self.io);
        switch (sp.kind) {
            .prompt_start => {
                self.at_prompt = false;
                self.is_claude = false;
                if (self.status == .running) {
                    self.status = .idle;
                }
            },
            .input_start => {
                self.at_prompt = true;
                self.is_claude = false;
                if (self.status == .running) {
                    self.status = .idle;
                }
            },
            .output_start => {
                self.at_prompt = false;
                // A command that starts is not "working": a dev server or Claude Code waiting
                // at its prompt runs for hours. Only Claude Code says it works (OSC 7501 or
                // OSC 9;4). A new command clears the state of the last one.
                self.status = .idle;
                self.cmd_start_ms = now;
                const raw_src = if (sp.command.len > 0)
                    sp.command
                else if (self.title_len > 0)
                    self.title[0..self.title_len]
                else
                    "";
                // Any program can print this mark. Only a command that came with the session
                // secret goes to history and "relaunch"; the rest is shown, never saved.
                var clean_buf: [256]u8 = undefined;
                var cmd_src: []const u8 = undefined;
                if (self.has_trusted_cmd) {
                    self.has_trusted_cmd = false;
                    const tn = self.trusted_cmd_len;
                    @memcpy(clean_buf[0..tn], self.trusted_cmd[0..tn]);
                    cmd_src = clean_buf[0..tn];
                    self.setLastCommand(cmd_src);
                    @memcpy(self.pending_history_cmd[0..tn], cmd_src);
                    self.pending_history_len = tn;
                    self.has_pending_history = true;
                } else {
                    cmd_src = sanitize.strip(raw_src, &clean_buf, .none);
                    if (cmd_src.len > 0) self.setDisplayCommand(cmd_src);
                }
                var rec: BlockRecord = .{};
                if (cmd_src.len > 0) rec.setCommand(cmd_src);
                if (self.blocks.items.len >= 64) {
                    _ = self.blocks.orderedRemove(0);
                }
                self.blocks.append(self.gpa, rec) catch {};
            },
            .command_end => {
                self.at_prompt = false;
                if (self.is_claude) {
                    self.is_claude = false;
                    if (self.title_len > 0 and std.mem.indexOf(u8, self.title[0..self.title_len], "\xe2\x9c\xb3") != null) {
                        self.title_len = 0;
                    }
                }
                if (sp.exit_code != null and sp.exit_code.? == 127) {
                    self.title_len = 0;
                    self.last_command_len = 0;
                }
                self.last_exit_code = sp.exit_code;
                const dur: u64 = if (self.cmd_start_ms > 0 and now >= self.cmd_start_ms)
                    @intCast(now - self.cmd_start_ms)
                else
                    0;
                self.last_duration_ms = dur;
                if (self.blocks.items.len > 0) {
                    const last = &self.blocks.items[self.blocks.items.len - 1];
                    last.exit_code = sp.exit_code;
                    last.duration_ms = dur;
                    last.finished = true;
                }
                // Only Claude Code shows a state, a dot or an OS notification, and a command
                // that ends was not Claude at work.
                self.status = .idle;
            },
            .invalid => {},
        }
    }

    fn onReset(handler: *ghostty_vt.TerminalStream.Handler) void {
        const self = fromHandler(handler);
        self.sel_gesture.reset(&self.terminal);
        self.status = .idle;
        self.blocks.clearRetainingCapacity();
    }
};

// This machine's host name, read once. OSC 7 reports with another host are remote paths.
var g_host_name: [256]u8 = undefined;
var g_host_name_len: usize = 0;
var g_host_name_ready: bool = false;

const host_c = if (builtin.os.tag != .windows) struct {
    extern "c" fn gethostname(name: [*]u8, len: usize) c_int;
} else struct {};

/// Call from the UI thread (session creation).
fn ensureLocalHostName() void {
    if (g_host_name_ready) return;
    g_host_name_ready = true;
    if (builtin.os.tag == .windows) return; // the PowerShell integration reports "localhost"
    var buf: [256]u8 = @splat(0);
    if (host_c.gethostname(&buf, buf.len - 1) != 0) return;
    const name = std.mem.sliceTo(&buf, 0);
    @memcpy(g_host_name[0..name.len], name);
    g_host_name_len = name.len;
}

pub fn nowMs(io: std.Io) i64 {
    const ts = std.Io.Clock.awake.now(io);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

pub fn isMeaningfulRelaunchCmd(cmd: []const u8) bool {
    if (cmd.len < 2) return false;
    const trivial = [_][]const u8{
        "cd", "cd ", "cls", "clear", "ls", "ls ", "dir", "dir ", "pwd", "exit", "history", "whoami",
    };
    for (trivial) |t| {
        if (t[t.len - 1] == ' ') {
            if (cmd.len >= t.len and std.ascii.eqlIgnoreCase(cmd[0..t.len], t)) return false;
        } else {
            if (std.ascii.eqlIgnoreCase(cmd, t)) return false;
        }
    }
    return true;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
