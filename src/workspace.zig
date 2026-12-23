const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const session_mod = @import("session.zig");
const history_mod = @import("history.zig");
const project_commands = @import("project_commands.zig");
const line_edit = @import("line_edit.zig");
const project_path = @import("project_path.zig");
const sanitize = @import("sanitize.zig");

pub const MAX_PANES: usize = 4;

pub const SplitDir = enum {
    horizontal, // side-by-side (left | right) — Ctrl+Space
    vertical,   // stacked (top / bottom) — Ctrl+Shift+Space

    pub fn fromString(s: []const u8) SplitDir {
        if (std.mem.eql(u8, s, "vertical")) return .vertical;
        return .horizontal;
    }

    pub fn name(self: SplitDir) []const u8 {
        return @tagName(self);
    }
};

pub const ProjectGroup = struct {
    id: u32,
    root_path: [512]u8 = undefined,
    root_path_len: usize = 0,
    color: config.GroupColor = .neutral,
    collapsed: bool = false,

    pub fn pathSlice(self: *const ProjectGroup) []const u8 {
        return self.root_path[0..self.root_path_len];
    }

    pub fn setPath(self: *ProjectGroup, s: []const u8) void {
        const p = sanitize.truncateUtf8(s, self.root_path.len);
        // `s` can be a part of the path that is replaced here.
        std.mem.copyForwards(u8, self.root_path[0..p.len], p);
        self.root_path_len = p.len;
    }
};

/// What a drop does to the group of the dragged tab.
pub const DropEffect = enum {
    join,
    take_out,
};

/// How a tab got its group.
pub const Placement = enum {
    /// The directory of the tab picks its group.
    auto,
    /// The user dropped the tab into the group: it stays there after `cd`.
    joined,
    /// The user took the tab out of a group: it has a group of its own until it is dropped into one.
    alone,
};

/// A Tab inside a ProjectGroup. Holds 1..MAX_PANES split terminal sessions sharing the same group.
pub const Tab = struct {
    id: u64,
    group_id: u32,
    gpa: std.mem.Allocator,

    custom_name: [96]u8 = undefined,
    custom_name_len: usize = 0,

    tag: [24]u8 = undefined,
    tag_len: usize = 0,

    color_override: ?config.GroupColor = null,
    placement: Placement = .auto,

    split_dir: SplitDir = .horizontal,
    panes: std.ArrayList(*session_mod.Session) = .empty,
    pane_weights: [MAX_PANES]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    active_pane_idx: usize = 0,

    pub fn deinit(self: *Tab) void {
        for (self.panes.items) |p| p.destroy();
        self.panes.deinit(self.gpa);
    }

    pub fn activePane(self: *Tab) ?*session_mod.Session {
        if (self.panes.items.len == 0) return null;
        if (self.active_pane_idx >= self.panes.items.len) {
            self.active_pane_idx = self.panes.items.len - 1;
        }
        return self.panes.items[self.active_pane_idx];
    }

    pub fn activePaneConst(self: *const Tab) ?*session_mod.Session {
        if (self.panes.items.len == 0) return null;
        const idx = @min(self.active_pane_idx, self.panes.items.len - 1);
        return self.panes.items[idx];
    }

    pub fn customNameSlice(self: *const Tab) []const u8 {
        return self.custom_name[0..self.custom_name_len];
    }

    pub fn setCustomName(self: *Tab, s: []const u8) void {
        const name = sanitize.truncateUtf8(std.mem.trim(u8, s, " \t\r\n"), self.custom_name.len);
        @memcpy(self.custom_name[0..name.len], name);
        self.custom_name_len = name.len;
    }

    pub fn tagSlice(self: *const Tab) []const u8 {
        return self.tag[0..self.tag_len];
    }

    pub fn setTag(self: *Tab, s: []const u8) void {
        const label = sanitize.truncateUtf8(std.mem.trim(u8, s, " \t\r\n"), self.tag.len);
        @memcpy(self.tag[0..label.len], label);
        self.tag_len = label.len;
    }

    /// Primary display title for the sidebar row (custom name wins, else active pane's title/cmd/folder).
    pub fn displayName(self: *const Tab, io: std.Io, out_buf: *[128]u8) []const u8 {
        if (self.custom_name_len > 0) {
            const n = @min(self.custom_name_len, out_buf.len);
            @memcpy(out_buf[0..n], self.custom_name[0..n]);
            return out_buf[0..n];
        }
        if (self.activePaneConst()) |p| {
            p.mutex.lockUncancelable(io);
            defer p.mutex.unlock(io);
            const dn = sanitize.truncateUtf8(p.displayName(), out_buf.len);
            @memcpy(out_buf[0..dn.len], dn);
            return out_buf[0..dn.len];
        }
        return "shell";
    }

    pub fn normalizeWeights(self: *Tab) void {
        const n = self.panes.items.len;
        if (n == 0) return;
        var sum: f32 = 0;
        for (0..n) |i| {
            self.pane_weights[i] = @max(0.12, self.pane_weights[i]);
            sum += self.pane_weights[i];
        }
        if (sum <= 0.001) {
            for (0..n) |i| self.pane_weights[i] = 1.0 / @as(f32, @floatFromInt(n));
        } else {
            for (0..n) |i| self.pane_weights[i] /= sum;
        }
    }
};

pub const InlineEditMode = enum {
    none,
    rename_tab,
    edit_tag,
};

pub const ColorPickerTarget = enum {
    none,
    group,
    tab,
};

pub const Workspace = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: config.AppConfig = .{},
    home_dir: []const u8,
    integration_script_path: []u8,
    state_file_path: []u8,
    state_tmp_path: []u8,
    state_bak_path: []u8,
    /// Held for as long as this process runs. Null in a second Zarp of the same user.
    state_lock: ?std.Io.File = null,
    /// Two processes would overwrite each other's tabs, so only the first one restores and saves.
    owns_state: bool = true,

    groups: std.ArrayList(ProjectGroup) = .empty,
    tabs: std.ArrayList(*Tab) = .empty,
    active_tab_id: u64 = 0,
    next_tab_id: u64 = 1,
    next_session_id: u64 = 1,
    next_group_id: u32 = 1,

    // Sidebar search & scroll
    search_query: [128]u8 = undefined,
    search_len: usize = 0,
    search_focused: bool = false,
    sidebar_scroll_y: f32 = 0,
    ensure_active_tab_visible: bool = false,
    hovered_tab_id: u64 = 0,
    hover_start_ms: i64 = 0,

    // Persistent per-project & global command history + Warp-style autocomplete
    history: history_mod.HistoryStore,
    commands: project_commands.ProjectCommandStore,
    ac_dismissed: bool = false,
    ac_selected_idx: usize = 0,
    ac_prefix: [256]u8 = undefined,
    ac_prefix_len: usize = 0,
    ac_cursor_at_end: bool = false,
    ac_suggestions: [5]history_mod.Suggestion = undefined,
    ac_is_pinned: [5]bool = .{ false, false, false, false, false },
    ac_count: usize = 0,

    // Ctrl+R Fuzzy History Picker Palette
    history_palette_open: bool = false,
    history_project_only: bool = false,
    history_query: [128]u8 = undefined,
    history_query_len: usize = 0,
    history_selected_idx: usize = 0,
    history_results: [10]history_mod.Suggestion = undefined,
    history_count: usize = 0,

    // Ctrl+P Project Commands & Memory Palette (Pinned + Auto-detected venv/FastAPI/pnpm/deno)
    cmd_palette_open: bool = false,
    cmd_query: [160]u8 = undefined,
    cmd_query_len: usize = 0,
    cmd_selected_idx: usize = 0,
    cmd_results: [12]project_commands.PaletteItem = undefined,
    cmd_count: usize = 0,

    // Warp-style Git Branch Switcher Popover (click branch in status bar or Ctrl+Shift+G / Cmd+G)
    branch_picker_open: bool = false,
    branch_query: [96]u8 = undefined,
    branch_query_len: usize = 0,
    branch_selected_idx: usize = 0,
    branch_scroll_offset: usize = 0,
    branch_all: [git_info.MAX_BRANCHES]git_info.BranchEntry = undefined,
    branch_all_count: usize = 0,
    branch_filtered: [git_info.MAX_BRANCHES]usize = undefined,
    branch_filtered_count: usize = 0,

    // Pending OS desktop notification drained by main loop
    pending_notify: bool = false,
    pending_notify_from_bg: bool = false,
    pending_notify_title: [96]u8 = undefined,
    pending_notify_title_len: usize = 0,
    pending_notify_body: [160]u8 = undefined,
    pending_notify_body_len: usize = 0,

    // Inline tab rename (`F2`) or tag edit (`F3`)
    edit_mode: InlineEditMode = .none,
    edit_tab_id: u64 = 0,
    edit_buf: [96]u8 = undefined,
    edit_len: usize = 0,
    edit_line: line_edit.State = .{},

    // Inline 7-color swatch popover
    color_picker_target: ColorPickerTarget = .none,
    color_picker_id: u64 = 0,
    color_picker_anchor_x: f32 = 0,
    color_picker_anchor_y: f32 = 0,

    // Drag-and-drop tab reordering state
    drag_candidate_tab_id: u64 = 0,
    drag_start_y: f32 = 0,
    dragging_tab_id: u64 = 0,
    drag_drop_target_tab_id: u64 = 0,
    drag_drop_after: bool = false,

    // Drag-and-drop group reordering state (whole group moves as one block)
    drag_candidate_group_id: u32 = 0,
    dragging_group_id: u32 = 0,
    drag_drop_target_group_id: u32 = 0,
    // What the drop does, for the ghost row: null when it only changes the order.
    drag_drop_effect: ?DropEffect = null,

    // Bulletproof debounced atomic auto-save
    state_dirty: bool = false,
    last_save_ms: i64 = 0,

    wakeup_fn: ?session_mod.WakeupFn = null,

    pub fn init(
        io: std.Io,
        gpa: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
        wakeup_fn: ?session_mod.WakeupFn,
    ) !Workspace {
        const home = config.AppConfig.homeDir(environ);
        const cfg_dir = try config.AppConfig.configDirPath(gpa, environ);
        defer gpa.free(cfg_dir);

        std.Io.Dir.cwd().createDirPath(io, cfg_dir) catch {};
        config.restrictToOwner(cfg_dir, 0o700);

        const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
        const script_name = if (builtin.os.tag == .windows) "zarp.ps1" else "zarp.zsh";
        const script_path = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ cfg_dir, sep, script_name });
        errdefer gpa.free(script_path);

        const script_bytes = if (builtin.os.tag == .windows)
            @embedFile("zarp_ps1")
        else
            @embedFile("zarp_zsh");
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = script_path,
            .data = script_bytes,
        }) catch {};

        // On macOS/Linux, also write transparent ZDOTDIR bootstrap files so Zsh loads
        // zarp.zsh automatically with ZERO manual edits to ~/.zshrc!
        if (builtin.os.tag != .windows) {
            if (std.fmt.allocPrint(gpa, "{s}/zsh", .{cfg_dir})) |zdir| {
                defer gpa.free(zdir);
                std.Io.Dir.cwd().createDirPath(io, zdir) catch {};

                // No .zlogin: .zshrc gives ZDOTDIR back, so zsh reads the one of the user itself.
                const zsh_files = [_]struct { name: []const u8, body: []const u8 }{
                    .{
                        .name = ".zshenv",
                        .body =
                        \\# Zarp points ZDOTDIR here, so that zsh loads its integration without a change in the files
                        \\# of the user. Those files still see the ZDOTDIR of the user, and can set it.
                        \\# The session secret leaves the environment before any other program can start.
                        \\typeset -g +x __zarp_nonce="${ZARP_NONCE:-}" __zarp_start_path="$PATH"
                        \\typeset -g +x __zarp_own_zdotdir="$ZDOTDIR" __zarp_user_zdotdir="${ZARP_ORIG_ZDOTDIR:-}"
                        \\typeset -g +x __zarp_zdotdir_flag=-x
                        \\unset ZARP_NONCE ZARP_ORIG_ZDOTDIR
                        \\__zarp_user_dir() {
                        \\  if [[ -n "$__zarp_user_zdotdir" ]]; then
                        \\    typeset -g "$__zarp_zdotdir_flag" ZDOTDIR="$__zarp_user_zdotdir"
                        \\  else
                        \\    unset ZDOTDIR
                        \\  fi
                        \\}
                        \\__zarp_own_dir() {
                        \\  __zarp_user_zdotdir="${ZDOTDIR:-}"
                        \\  __zarp_zdotdir_flag=+x
                        \\  [[ "${(t)ZDOTDIR:-}" == *export* ]] && __zarp_zdotdir_flag=-x
                        \\  typeset -g +x ZDOTDIR="$__zarp_own_zdotdir"
                        \\}
                        \\__zarp_user_dir
                        \\[[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
                        \\__zarp_own_dir
                        \\
                        ,
                    },
                    .{
                        .name = ".zprofile",
                        .body =
                        \\__zarp_user_dir
                        \\[[ -f "${ZDOTDIR:-$HOME}/.zprofile" ]] && source "${ZDOTDIR:-$HOME}/.zprofile"
                        \\__zarp_own_dir
                        \\
                        ,
                    },
                    .{
                        .name = ".zshrc",
                        .body =
                        \\# macOS sets HISTFILE from ZDOTDIR in /etc/zshrc: point it at the file of the user again.
                        \\[[ "${HISTFILE:-}" == "$ZDOTDIR/.zsh_history" ]] && HISTFILE="${__zarp_user_zdotdir:-$HOME}/.zsh_history"
                        \\__zarp_start_path+=":$PATH"
                        \\__zarp_user_dir
                        \\unset __zarp_own_zdotdir __zarp_user_zdotdir __zarp_zdotdir_flag
                        \\unfunction __zarp_user_dir __zarp_own_dir
                        \\[[ -f "${ZDOTDIR:-$HOME}/.zshrc" ]] && source "${ZDOTDIR:-$HOME}/.zshrc"
                        \\[[ -f "${ZARP_ZSH_INTEGRATION:-}" ]] && source "$ZARP_ZSH_INTEGRATION"
                        \\
                        ,
                    },
                };
                for (zsh_files) |zf| {
                    if (std.fmt.allocPrint(gpa, "{s}/{s}", .{ zdir, zf.name })) |fp| {
                        defer gpa.free(fp);
                        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fp, .data = zf.body }) catch {};
                    } else |_| {}
                }
            } else |_| {}
        }

        const state_path = try std.fmt.allocPrint(gpa, "{s}{s}workspace.json", .{ cfg_dir, sep });
        errdefer gpa.free(state_path);
        const tmp_path = try std.fmt.allocPrint(gpa, "{s}{s}workspace.json.tmp", .{ cfg_dir, sep });
        errdefer gpa.free(tmp_path);
        const bak_path = try std.fmt.allocPrint(gpa, "{s}{s}workspace.json.bak", .{ cfg_dir, sep });
        errdefer gpa.free(bak_path);

        var state_lock: ?std.Io.File = null;
        var owns_state = true;
        {
            const lock_path = try std.fmt.allocPrint(gpa, "{s}{s}workspace.lock", .{ cfg_dir, sep });
            defer gpa.free(lock_path);
            if (std.Io.Dir.cwd().createFile(io, lock_path, .{
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            })) |f| {
                state_lock = f;
            } else |err| {
                // Without a lock file (a read-only folder, a file system without locks) Zarp
                // works as the only process.
                if (err == error.WouldBlock) owns_state = false;
            }
        }
        errdefer if (state_lock) |f| f.close(io);

        var hist = try history_mod.HistoryStore.init(io, gpa, environ);
        errdefer hist.deinit();

        var cmds = try project_commands.ProjectCommandStore.init(io, gpa, environ);
        errdefer cmds.deinit();

        return .{
            .gpa = gpa,
            .io = io,
            .home_dir = home,
            .integration_script_path = script_path,
            .state_file_path = state_path,
            .state_tmp_path = tmp_path,
            .state_bak_path = bak_path,
            .state_lock = state_lock,
            .owns_state = owns_state,
            .history = hist,
            .commands = cmds,
            .wakeup_fn = wakeup_fn,
            .last_save_ms = session_mod.nowMs(io),
        };
    }

    pub fn deinit(self: *Workspace) void {
        // Save full live tabs BEFORE destroying any PTYs so closing never loses tabs!
        if (self.tabs.items.len > 0) {
            self.saveStateAtomic();
        }
        self.commands.deinit();
        self.history.deinit();
        // Signal every shell first so all reader threads wind down at the same time.
        for (self.tabs.items) |t| {
            for (t.panes.items) |p| p.beginClose();
        }
        for (self.tabs.items) |t| {
            t.deinit();
            self.gpa.destroy(t);
        }
        self.tabs.deinit(self.gpa);
        self.groups.deinit(self.gpa);
        self.gpa.free(self.integration_script_path);
        self.gpa.free(self.state_file_path);
        self.gpa.free(self.state_tmp_path);
        self.gpa.free(self.state_bak_path);
        if (self.state_lock) |f| f.close(self.io);
    }

    pub fn activeTab(self: *Workspace) ?*Tab {
        for (self.tabs.items) |t| {
            if (t.id == self.active_tab_id) return t;
        }
        if (self.tabs.items.len > 0) {
            self.active_tab_id = self.tabs.items[0].id;
            return self.tabs.items[0];
        }
        return null;
    }

    pub fn activeSession(self: *Workspace) ?*session_mod.Session {
        const tab = self.activeTab() orelse return null;
        return tab.activePane();
    }

    pub fn findTab(self: *Workspace, id: u64) ?*Tab {
        for (self.tabs.items) |t| {
            if (t.id == id) return t;
        }
        return null;
    }

    pub fn findGroup(self: *Workspace, group_id: u32) ?*ProjectGroup {
        for (self.groups.items) |*g| {
            if (g.id == group_id) return g;
        }
        return null;
    }

    pub fn effectiveColor(self: *const Workspace, tab: *const Tab) config.GroupColor {
        if (tab.color_override) |c| return c;
        for (self.groups.items) |g| {
            if (g.id == tab.group_id) return g.color;
        }
        return .neutral;
    }

    pub fn totalPaneCount(self: *const Workspace) usize {
        var total: usize = 0;
        for (self.tabs.items) |t| total += t.panes.items.len;
        return total;
    }

    pub fn findOrCreateGroup(self: *Workspace, raw_path: []const u8, preferred_color: ?config.GroupColor) !u32 {
        var norm_buf: [512]u8 = undefined;
        const norm_len = git_info.normalizePath(raw_path, &norm_buf);
        const norm = norm_buf[0..norm_len];

        const detected = git_info.detect(self.io, norm);
        const group_key = if (detected.is_repo and detected.repo_root_len > 0)
            detected.repoRootSlice()
        else
            norm;

        for (self.groups.items) |g| {
            if (git_info.pathsEqual(g.pathSlice(), group_key) and !self.isAloneGroup(g.id)) return g.id;
        }

        const gid = self.next_group_id;
        self.next_group_id += 1;

        var g: ProjectGroup = .{
            .id = gid,
            .color = preferred_color orelse if (self.groups.items.len == 0)
                .neutral
            else
                config.GroupColor.fromHash(group_key),
        };
        g.setPath(group_key);
        try self.groups.append(self.gpa, g);
        return gid;
    }

    /// Creates a brand-new standalone group (never merges into an existing group)
    /// and opens a fresh shell in `home_dir`, ready for the user to `cd` into any project.
    pub fn newGroupTab(self: *Workspace, cols: u16, rows: u16) !*Tab {
        const gid = self.next_group_id;
        self.next_group_id += 1;

        var g: ProjectGroup = .{
            .id = gid,
            .color = .neutral,
        };
        g.setPath(self.home_dir);
        try self.groups.append(self.gpa, g);

        return self.newTab(cols, rows, self.home_dir, "", "", "", gid, null, null, true);
    }

    pub fn newTab(
        self: *Workspace,
        cols: u16,
        rows: u16,
        cwd_opt: ?[]const u8,
        shell_override: []const u8,
        custom_name: []const u8,
        tag_label: []const u8,
        preferred_group_id: ?u32,
        preferred_group_color: ?config.GroupColor,
        tab_color_override: ?config.GroupColor,
        save_now: bool,
    ) !*Tab {
        var cwd_buf: [512]u8 = undefined;
        const cwd: []const u8 = if (cwd_opt) |c| blk: {
            if (c.len > 0) break :blk c;
            break :blk self.home_dir;
        } else if (self.activeSession()) |active| blk: {
            active.mutex.lockUncancelable(self.io);
            const n = active.cwd_len;
            @memcpy(cwd_buf[0..n], active.cwd[0..n]);
            active.mutex.unlock(self.io);
            break :blk if (n > 0) cwd_buf[0..n] else self.home_dir;
        } else self.home_dir;

        const gid = preferred_group_id orelse try self.findOrCreateGroup(cwd, preferred_group_color);

        const tid = self.next_tab_id;
        self.next_tab_id += 1;

        const tab = try self.gpa.create(Tab);
        errdefer self.gpa.destroy(tab);

        tab.* = .{
            .id = tid,
            .group_id = gid,
            .gpa = self.gpa,
            .color_override = tab_color_override,
        };
        if (custom_name.len > 0) tab.setCustomName(custom_name);
        if (tag_label.len > 0) tab.setTag(tag_label);

        const sid = self.next_session_id;
        self.next_session_id += 1;

        const sess = try session_mod.Session.create(self.io, self.gpa, .{
            .id = sid,
            .group_id = gid,
            .cols = cols,
            .rows = rows,
            .cwd = cwd,
            .shell_override = shell_override,
            .integration_script = self.integration_script_path,
            .cfg = &self.cfg,
            .wakeup_fn = self.wakeup_fn,
        });
        errdefer sess.destroy();

        try tab.panes.append(self.gpa, sess);
        tab.normalizeWeights();

        try self.tabs.append(self.gpa, tab);
        self.selectTab(tid);
        if (save_now) self.saveStateAtomic() else self.state_dirty = true;
        return tab;
    }

    /// Splits the active tab (`Ctrl+Space` horizontal, `Ctrl+Shift+Space` vertical)
    /// opening a sibling console in the exact same project folder and group!
    pub fn splitActiveTab(self: *Workspace, dir: SplitDir, cols: u16, rows: u16) !?*session_mod.Session {
        const tab = self.activeTab() orelse return null;
        if (tab.panes.items.len >= MAX_PANES) return null;

        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        if (tab.activePane()) |ap| {
            ap.mutex.lockUncancelable(self.io);
            cwd_len = ap.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], ap.cwd[0..cwd_len]);
            ap.mutex.unlock(self.io);
        }
        const cwd = if (cwd_len > 0) cwd_buf[0..cwd_len] else self.home_dir;

        // When going from 1 -> 2 panes, adopt the requested split direction
        if (tab.panes.items.len == 1) {
            tab.split_dir = dir;
        }

        const sid = self.next_session_id;
        self.next_session_id += 1;

        const child_cols: u16 = if (tab.split_dir == .horizontal) @max(@as(u16, 16), cols / 2) else cols;
        const child_rows: u16 = if (tab.split_dir == .vertical) @max(@as(u16, 4), rows / 2) else rows;

        const sess = try session_mod.Session.create(self.io, self.gpa, .{
            .id = sid,
            .group_id = tab.group_id,
            .cols = child_cols,
            .rows = child_rows,
            .cwd = cwd,
            .integration_script = self.integration_script_path,
            .cfg = &self.cfg,
            .wakeup_fn = self.wakeup_fn,
        });
        errdefer sess.destroy();

        const insert_at = @min(tab.active_pane_idx + 1, tab.panes.items.len);
        try tab.panes.insert(self.gpa, insert_at, sess);
        // Reset weights to equal distribution so new split opens cleanly at 50/50
        for (0..tab.panes.items.len) |i| {
            tab.pane_weights[i] = 1.0 / @as(f32, @floatFromInt(tab.panes.items.len));
        }
        tab.active_pane_idx = insert_at;
        self.saveStateAtomic();
        return sess;
    }

    /// Switches every surface and every open terminal to the next theme, and saves the choice.
    pub fn cycleTheme(self: *Workspace) void {
        config.setTheme(config.theme_id.next());
        for (self.tabs.items) |tab| {
            for (tab.panes.items) |p| p.applyTheme();
        }
        self.saveStateAtomic();
    }

    pub fn focusPaneIndex(self: *Workspace, idx: usize) void {
        const tab = self.activeTab() orelse return;
        if (idx < tab.panes.items.len) {
            tab.active_pane_idx = idx;
            const p = tab.panes.items[idx];
            p.mutex.lockUncancelable(self.io);
            p.unread = false;
            if (p.status == .done) p.status = .idle;
            p.mutex.unlock(self.io);
            p.dirty.store(true, .release);
        }
    }

    pub fn focusPaneDelta(self: *Workspace, delta: isize) void {
        const tab = self.activeTab() orelse return;
        const n = tab.panes.items.len;
        if (n <= 1) return;
        const cur: isize = @intCast(tab.active_pane_idx);
        const next_i: usize = @intCast(@mod(cur + delta, @as(isize, @intCast(n))));
        self.focusPaneIndex(next_i);
    }

    /// Closes a specific split pane by index; if it was the last pane, closes the tab.
    pub fn closePaneAt(self: *Workspace, tab_id: u64, pane_idx: usize) void {
        const tab = self.findTab(tab_id) orelse return;
        if (tab.panes.items.len <= 1) {
            self.closeTab(tab.id);
            return;
        }
        const idx = @min(pane_idx, tab.panes.items.len - 1);
        const sess = tab.panes.orderedRemove(idx);
        sess.destroy();
        // The panes after the closed one moved: the keyboard stays in the same pane.
        if (idx < tab.active_pane_idx) tab.active_pane_idx -= 1;
        if (tab.active_pane_idx >= tab.panes.items.len) {
            tab.active_pane_idx = tab.panes.items.len - 1;
        }
        for (0..tab.panes.items.len) |i| {
            tab.pane_weights[i] = 1.0 / @as(f32, @floatFromInt(tab.panes.items.len));
        }
        self.saveStateAtomic();
    }

    /// Closes ONLY the active split pane; if it was the last pane, closes the tab.
    pub fn closeActivePane(self: *Workspace) void {
        const tab = self.activeTab() orelse return;
        self.closePaneAt(tab.id, tab.active_pane_idx);
    }

    pub fn selectTab(self: *Workspace, id: u64) void {
        self.active_tab_id = id;
        self.ensure_active_tab_visible = true;
        self.ac_count = 0;
        self.ac_dismissed = false;
        self.branch_picker_open = false;
        if (self.findTab(id)) |t| {
            for (t.panes.items) |p| {
                p.mutex.lockUncancelable(self.io);
                p.unread = false;
                if (p.status == .done) p.status = .idle;
                p.mutex.unlock(self.io);
                p.dirty.store(true, .release);
            }
        }
        self.state_dirty = true;
    }

    pub fn closeTab(self: *Workspace, id: u64) void {
        var idx_opt: ?usize = null;
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == id) {
                idx_opt = i;
                break;
            }
        }
        const idx = idx_opt orelse return;
        const tab = self.tabs.orderedRemove(idx);
        const gid = tab.group_id;
        const was_joined = tab.placement == .joined;
        tab.deinit();
        self.gpa.destroy(tab);

        if (self.edit_tab_id == id) {
            self.edit_mode = .none;
            self.edit_tab_id = 0;
        }
        if (self.hovered_tab_id == id) self.hovered_tab_id = 0;
        if (self.color_picker_target == .tab and self.color_picker_id == id) {
            self.color_picker_target = .none;
        }

        self.settleGroup(gid, was_joined);

        if (self.active_tab_id == id) {
            if (self.tabs.items.len > 0) {
                const next_idx = if (idx < self.tabs.items.len) idx else self.tabs.items.len - 1;
                self.selectTab(self.tabs.items[next_idx].id);
            } else {
                self.active_tab_id = 0;
            }
        }
        if (self.tabs.items.len > 0) {
            self.saveStateAtomic();
        }
    }

    fn pruneEmptyGroup(self: *Workspace, gid: u32) void {
        for (self.tabs.items) |t| {
            if (t.group_id == gid) return;
        }
        for (self.groups.items, 0..) |g, gi| {
            if (g.id == gid) {
                _ = self.groups.orderedRemove(gi);
                if (self.color_picker_target == .group and self.color_picker_id == gid) {
                    self.color_picker_target = .none;
                }
                return;
            }
        }
    }

    /// Keeps a tab in the group of its folder after a `cd`:
    /// - a repo has its own group; a plain folder shared by several tabs keeps a tab that moves
    ///   into a subfolder, but a parent folder (`~/Desktop`) must not swallow the repos inside it;
    /// - a tab that the user dropped into a group stays there, and one that the user took out
    ///   stays out.
    fn followFolder(self: *Workspace, tab: *Tab) void {
        if (tab.placement == .joined) return;
        var buf: [512]u8 = undefined;
        const folder = self.tabFolder(tab, &buf);
        // A pane whose folder is not there now (a disk that is not connected) keeps its group.
        if (folder.path.len == 0 or folder.held) return;
        const g = self.findGroup(tab.group_id) orelse return;
        const tabs_in_group = self.groupTabCount(tab.group_id);
        // Another tab opened in the group of a tab that was alone: it is a common group now.
        if (tab.placement == .alone and tabs_in_group > 1) tab.placement = .auto;

        const header = g.pathSlice();
        if (git_info.pathsEqual(folder.path, header)) return;
        const header_is_home = git_info.pathsEqual(header, self.home_dir);
        if (tabs_in_group > 1 and !header_is_home and git_info.isSameOrSubPath(folder.path, header) and
            (!folder.in_repo or self.isUserMadeGroup(tab.group_id))) return;

        const gid = tab.group_id;
        if (tab.placement == .auto) {
            for (self.groups.items) |other| {
                if (other.id == gid or !git_info.pathsEqual(other.pathSlice(), folder.path)) continue;
                if (self.isAloneGroup(other.id)) continue;
                setTabGroup(tab, other.id);
                self.pruneEmptyGroup(gid);
                self.state_dirty = true;
                return;
            }
        }
        if (tabs_in_group == 1) {
            // The header follows its only tab and keeps its place and color.
            g.setPath(folder.path);
            if (header_is_home and g.color == .neutral) g.color = config.GroupColor.fromHash(folder.path);
        } else {
            const new_gid = self.findOrCreateGroup(folder.path, null) catch return;
            setTabGroup(tab, new_gid);
        }
        self.state_dirty = true;
    }

    /// Call after a tab left group `gid`. Drops the group when it is empty. The header of a group
    /// that the user made can name a folder above its tabs: when the tabs that are left share one
    /// folder, the header names that folder again and the directory picks their group again.
    fn settleGroup(self: *Workspace, gid: u32, was_joined: bool) void {
        self.pruneEmptyGroup(gid);
        const g = self.findGroup(gid) orelse return;
        var first_buf: [512]u8 = undefined;
        var first: []const u8 = "";
        var user_made = was_joined;
        for (self.tabs.items) |t| {
            if (t.group_id != gid) continue;
            if (t.placement == .joined) user_made = true;
            var buf: [512]u8 = undefined;
            const folder = self.tabFolder(t, &buf).path;
            if (folder.len == 0) return;
            if (first.len == 0) {
                @memcpy(first_buf[0..folder.len], folder);
                first = first_buf[0..folder.len];
            } else if (!git_info.pathsEqual(first, folder)) return;
        }
        if (!user_made) return;
        g.setPath(first);
        for (self.tabs.items) |t| {
            if (t.group_id == gid and t.placement == .joined) t.placement = .auto;
        }
    }

    const TabFolder = struct { path: []const u8, in_repo: bool, held: bool = false };

    /// The folder that places a tab: the root of the repo that its active pane is in, or else the
    /// directory of that pane.
    fn tabFolder(self: *Workspace, tab: *Tab, buf: *[512]u8) TabFolder {
        const p = tab.activePane() orelse return .{ .path = "", .in_repo = false };
        p.mutex.lockUncancelable(self.io);
        defer p.mutex.unlock(self.io);
        const in_repo = p.git.is_repo and p.git.repo_root_len > 0;
        const path = if (in_repo) p.git.repoRootSlice() else p.cwdSlice();
        const n = @min(path.len, buf.len);
        @memcpy(buf[0..n], path[0..n]);
        return .{ .path = buf[0..n], .in_repo = in_repo, .held = p.cwd_held };
    }

    pub fn groupTabCount(self: *const Workspace, gid: u32) usize {
        var n: usize = 0;
        for (self.tabs.items) |t| {
            if (t.group_id == gid) n += 1;
        }
        return n;
    }

    /// True for the group of a tab that the user took out of another group.
    fn isAloneGroup(self: *const Workspace, gid: u32) bool {
        for (self.tabs.items) |t| {
            if (t.group_id == gid and t.placement == .alone) return self.groupTabCount(gid) == 1;
        }
        return false;
    }

    /// True when the user dropped a tab into this group.
    fn isUserMadeGroup(self: *const Workspace, gid: u32) bool {
        for (self.tabs.items) |t| {
            if (t.group_id == gid and t.placement == .joined) return true;
        }
        return false;
    }

    /// True when `tab` can be dropped into group `gid`: a group holds the folders of one project.
    pub fn canJoin(self: *Workspace, tab: *Tab, gid: u32) bool {
        if (tab.group_id == gid) return true;
        const g = self.findGroup(gid) orelse return false;
        var buf: [512]u8 = undefined;
        const folder = self.tabFolder(tab, &buf).path;
        return folder.len > 0 and project_path.commonProject(g.pathSlice(), folder, self.home_dir) != null;
    }

    fn setTabGroup(tab: *Tab, gid: u32) void {
        tab.group_id = gid;
        for (tab.panes.items) |p| p.group_id = gid;
    }

    /// Puts `tab` into group `gid`. The header then names the folder that holds all its tabs.
    fn joinGroup(self: *Workspace, tab: *Tab, gid: u32) void {
        const g = self.findGroup(gid) orelse return;
        var buf: [512]u8 = undefined;
        const folder = self.tabFolder(tab, &buf).path;
        const same = git_info.pathsEqual(folder, g.pathSlice());
        if (project_path.commonProject(g.pathSlice(), folder, self.home_dir)) |common| g.setPath(common);
        for (self.tabs.items) |t| {
            if (t.group_id == gid and t.placement == .alone) t.placement = if (same) .auto else .joined;
        }
        const old_gid = tab.group_id;
        const was_joined = tab.placement == .joined;
        setTabGroup(tab, gid);
        tab.placement = if (same) .auto else .joined;
        self.settleGroup(old_gid, was_joined);
    }

    /// Drops `tab_id` before or after group `target_gid`, outside of it. A tab that shares its
    /// group is taken out and gets a group of its own; a tab alone in its group moves with it.
    pub fn placeTab(self: *Workspace, tab_id: u64, target_gid: u32, insert_after: bool) void {
        const tab = self.findTab(tab_id) orelse return;
        const old_gid = tab.group_id;
        if (self.groupTabCount(old_gid) <= 1) {
            self.moveGroup(old_gid, target_gid, insert_after);
            return;
        }
        var buf: [512]u8 = undefined;
        const folder = self.tabFolder(tab, &buf).path;
        const path = if (folder.len > 0) folder else self.home_dir;
        var g: ProjectGroup = .{
            .id = self.next_group_id,
            .color = if (git_info.pathsEqual(path, self.home_dir)) .neutral else config.GroupColor.fromHash(path),
        };
        g.setPath(path);
        var at: usize = self.groups.items.len;
        for (self.groups.items, 0..) |other, i| {
            if (other.id == target_gid) {
                at = if (insert_after) i + 1 else i;
                break;
            }
        }
        self.groups.insert(self.gpa, at, g) catch return;
        self.next_group_id += 1;

        const was_joined = tab.placement == .joined;
        setTabGroup(tab, g.id);
        tab.placement = .alone;
        self.settleGroup(old_gid, was_joined);
        self.saveStateAtomic();
    }

    /// Moves `dragged_tab_id` before or after `target_tab_id`. When the target is in another
    /// group of the same project the tab joins that group and stays there. A tab of another
    /// project goes next to the group.
    pub fn moveTab(
        self: *Workspace,
        dragged_tab_id: u64,
        target_tab_id: u64,
        insert_after: bool,
    ) void {
        if (dragged_tab_id == 0 or target_tab_id == 0 or dragged_tab_id == target_tab_id) return;
        const dragged = self.findTab(dragged_tab_id) orelse return;
        const target = self.findTab(target_tab_id) orelse return;
        const new_gid = target.group_id;
        if (!self.canJoin(dragged, new_gid)) {
            self.placeTab(dragged_tab_id, new_gid, insert_after);
            return;
        }

        var src_idx_opt: ?usize = null;
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == dragged_tab_id) {
                src_idx_opt = i;
                break;
            }
        }
        const src_idx = src_idx_opt orelse return;
        const tab = self.tabs.orderedRemove(src_idx);

        var dst_idx: usize = self.tabs.items.len;
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == target_tab_id) {
                dst_idx = if (insert_after) i + 1 else i;
                break;
            }
        }
        self.tabs.insert(self.gpa, @min(dst_idx, self.tabs.items.len), tab) catch {
            self.tabs.append(self.gpa, tab) catch {};
        };
        if (tab.group_id != new_gid) self.joinGroup(tab, new_gid);
        self.saveStateAtomic();
    }

    /// Moves a whole group (all its tabs) before or after `target_group_id`.
    pub fn moveGroup(self: *Workspace, dragged_group_id: u32, target_group_id: u32, insert_after: bool) void {
        if (dragged_group_id == 0 or target_group_id == 0 or dragged_group_id == target_group_id) return;
        if (self.findGroup(target_group_id) == null) return;

        var src_idx_opt: ?usize = null;
        for (self.groups.items, 0..) |g, i| {
            if (g.id == dragged_group_id) {
                src_idx_opt = i;
                break;
            }
        }
        const src_idx = src_idx_opt orelse return;
        const group = self.groups.orderedRemove(src_idx);

        var dst_idx: usize = self.groups.items.len;
        for (self.groups.items, 0..) |g, i| {
            if (g.id == target_group_id) {
                dst_idx = if (insert_after) i + 1 else i;
                break;
            }
        }
        self.groups.insert(self.gpa, @min(dst_idx, self.groups.items.len), group) catch {
            self.groups.append(self.gpa, group) catch {};
        };
        self.saveStateAtomic();
    }

    pub fn cycleNextTab(self: *Workspace, forward: bool) void {
        if (self.tabs.items.len <= 1) return;
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == self.active_tab_id) {
                const next_i = if (forward)
                    (i + 1) % self.tabs.items.len
                else if (i == 0)
                    self.tabs.items.len - 1
                else
                    i - 1;
                self.selectTab(self.tabs.items[next_i].id);
                return;
            }
        }
    }

    pub fn selectTabByIndex(self: *Workspace, zero_based: usize) void {
        if (zero_based < self.tabs.items.len) {
            self.selectTab(self.tabs.items[zero_based].id);
        }
    }

    pub fn setGroupColor(self: *Workspace, group_id: u32, col: config.GroupColor) void {
        if (self.findGroup(group_id)) |g| {
            g.color = col;
            self.saveStateAtomic();
        }
    }

    pub fn setTabColor(self: *Workspace, tab_id: u64, col: config.GroupColor) void {
        if (self.findTab(tab_id)) |t| {
            t.color_override = col;
            self.saveStateAtomic();
        }
    }

    pub fn toggleGroupCollapsed(self: *Workspace, group_id: u32) void {
        if (self.findGroup(group_id)) |g| {
            g.collapsed = !g.collapsed;
            self.saveStateAtomic();
        }
    }

    pub fn searchSlice(self: *const Workspace) []const u8 {
        return self.search_query[0..self.search_len];
    }

    pub fn matchesSearch(self: *const Workspace, tab: *const Tab) bool {
        const q = self.searchSlice();
        if (q.len == 0) return true;
        if (session_mod.containsIgnoreCase(tab.customNameSlice(), q)) return true;
        if (session_mod.containsIgnoreCase(tab.tagSlice(), q)) return true;
        for (tab.panes.items) |p| {
            if (session_mod.containsIgnoreCase(p.displayName(), q) or
                session_mod.containsIgnoreCase(p.cwdSlice(), q) or
                session_mod.containsIgnoreCase(p.git.branchSlice(), q) or
                session_mod.containsIgnoreCase(p.last_command[0..p.last_command_len], q))
            {
                return true;
            }
        }
        return false;
    }

    pub fn refreshHistoryPalette(self: *Workspace) void {
        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        if (self.activeSession()) |s| {
            s.mutex.lockUncancelable(self.io);
            cwd_len = s.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], s.cwd[0..cwd_len]);
            s.mutex.unlock(self.io);
        }
        self.history_count = self.history.query(
            self.history_query[0..self.history_query_len],
            cwd_buf[0..cwd_len],
            false,
            self.history_project_only,
            &self.history_results,
        );
        if (self.history_count == 0) {
            self.history_selected_idx = 0;
        } else if (self.history_selected_idx >= self.history_count) {
            self.history_selected_idx = self.history_count - 1;
        }
    }

    pub fn openBranchPicker(self: *Workspace) bool {
        const active = self.activeSession() orelse return false;
        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        var cur_buf: [96]u8 = undefined;
        var cur_len: usize = 0;
        var is_repo = false;
        {
            active.mutex.lockUncancelable(self.io);
            cwd_len = active.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], active.cwd[0..cwd_len]);
            is_repo = active.git.is_repo;
            const br = active.git.branchSlice();
            cur_len = @min(br.len, cur_buf.len);
            @memcpy(cur_buf[0..cur_len], br[0..cur_len]);
            active.mutex.unlock(self.io);
        }
        if (!is_repo) return false;

        self.branch_all_count = git_info.listLocalBranches(
            self.io,
            self.gpa,
            cwd_buf[0..cwd_len],
            cur_buf[0..cur_len],
            &self.branch_all,
        );
        self.branch_query_len = 0;
        self.branch_selected_idx = 0;
        self.branch_scroll_offset = 0;
        self.branch_picker_open = true;
        self.cmd_palette_open = false;
        self.history_palette_open = false;
        self.search_focused = false;
        self.edit_mode = .none;
        self.color_picker_target = .none;
        self.ac_dismissed = true;
        self.refreshBranchFilter();
        return true;
    }

    pub fn branchQueryTrimmed(self: *const Workspace) []const u8 {
        return std.mem.trim(u8, self.branch_query[0..self.branch_query_len], " \t\r\n");
    }

    pub fn branchCanCreate(self: *const Workspace) bool {
        const q = self.branchQueryTrimmed();
        if (!git_info.isValidBranchName(q)) return false;
        for (self.branch_all[0..self.branch_all_count]) |*b| {
            if (std.mem.eql(u8, b.slice(), q)) return false;
        }
        return true;
    }

    pub fn branchTotalRows(self: *const Workspace) usize {
        return self.branch_filtered_count + (if (self.branchCanCreate()) @as(usize, 1) else 0);
    }

    pub fn refreshBranchFilter(self: *Workspace) void {
        const q = self.branchQueryTrimmed();
        var n: usize = 0;
        for (0..self.branch_all_count) |i| {
            if (q.len == 0 or session_mod.containsIgnoreCase(self.branch_all[i].slice(), q)) {
                self.branch_filtered[n] = i;
                n += 1;
            }
        }
        self.branch_filtered_count = n;
        const total = self.branchTotalRows();
        if (total == 0) {
            self.branch_selected_idx = 0;
            self.branch_scroll_offset = 0;
        } else {
            if (self.branch_selected_idx >= total) self.branch_selected_idx = total - 1;
            self.ensureBranchSelectedVisible(8);
        }
    }

    pub fn ensureBranchSelectedVisible(self: *Workspace, visible_rows: usize) void {
        const total = self.branchTotalRows();
        if (total <= visible_rows) {
            self.branch_scroll_offset = 0;
            return;
        }
        if (self.branch_selected_idx < self.branch_scroll_offset) {
            self.branch_scroll_offset = self.branch_selected_idx;
        } else if (self.branch_selected_idx >= self.branch_scroll_offset + visible_rows) {
            self.branch_scroll_offset = self.branch_selected_idx - visible_rows + 1;
        }
        const max_off = total - visible_rows;
        if (self.branch_scroll_offset > max_off) self.branch_scroll_offset = max_off;
    }

    pub fn activeCwdCopy(self: *Workspace, out: []u8) []const u8 {
        const active = self.activeSession() orelse return "";
        active.mutex.lockUncancelable(self.io);
        defer active.mutex.unlock(self.io);
        const n = @min(active.cwd_len, out.len);
        @memcpy(out[0..n], active.cwd[0..n]);
        return out[0..n];
    }

    pub fn refreshCommandPalette(self: *Workspace) void {
        var cwd_buf: [512]u8 = undefined;
        const cwd = self.activeCwdCopy(&cwd_buf);
        const q = self.cmd_query[0..self.cmd_query_len];
        self.cmd_count = self.commands.queryPalette(cwd, q, &self.cmd_results);
        if (self.cmd_count == 0) {
            self.cmd_selected_idx = 0;
        } else if (self.cmd_selected_idx >= self.cmd_count) {
            self.cmd_selected_idx = self.cmd_count - 1;
        }
    }

    /// Pins whatever the user typed in `Ctrl+P` (`alias :: command` or plain `command`) to the active project.
    pub fn pinTypedCommand(self: *Workspace) bool {
        const q = std.mem.trim(u8, self.cmd_query[0..self.cmd_query_len], " \t\r\n");
        if (q.len == 0) return false;
        var cwd_buf: [512]u8 = undefined;
        const cwd = self.activeCwdCopy(&cwd_buf);
        if (std.mem.indexOf(u8, q, "::")) |sep| {
            const lbl = std.mem.trim(u8, q[0..sep], " \t");
            const cmd = std.mem.trim(u8, q[sep + 2 ..], " \t");
            if (cmd.len == 0) return false;
            self.commands.pin(cwd, lbl, cmd);
        } else {
            self.commands.pin(cwd, "", q);
        }
        self.cmd_query_len = 0;
        self.refreshCommandPalette();
        return true;
    }

    /// Periodic lightweight maintenance:
    /// - Flush newly executed commands into persistent per-project HistoryStore
    /// - Auto-close split panes whose shell exited cleanly (`exit` / `Ctrl+D`)
    /// - Zero-spawn `.git/HEAD` refresh
    /// - Sync single-tab group path when user `cd`s
    /// - Automatic debounced atomic save whenever CWD or tab state changed!
    pub fn tick(self: *Workspace) void {
        const now = session_mod.nowMs(self.io);
        const now_sec: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));

        // 1. Collect newly executed commands into HistoryStore + reap exited split panes
        var ti: usize = self.tabs.items.len;
        while (ti > 0) {
            ti -= 1;
            const tab = self.tabs.items[ti];
            var pi: usize = tab.panes.items.len;
            while (pi > 0) {
                pi -= 1;
                const p = tab.panes.items[pi];

                // Flush any newly executed command from OSC 133;C into history.tsv
                var cmd_buf: [session_mod.max_command_bytes]u8 = undefined;
                var cmd_len: usize = 0;
                var cwd_buf: [512]u8 = undefined;
                var cwd_len: usize = 0;
                var os_notify = false;
                var os_body_buf: [160]u8 = undefined;
                var os_body_len: usize = 0;
                var relaunch_dirty = false;
                p.mutex.lockUncancelable(self.io);
                if (p.has_pending_history) {
                    cmd_len = p.pending_history_len;
                    @memcpy(cmd_buf[0..cmd_len], p.pending_history_cmd[0..cmd_len]);
                    cwd_len = p.cwd_len;
                    @memcpy(cwd_buf[0..cwd_len], p.cwd[0..cwd_len]);
                    p.has_pending_history = false;
                }
                if (p.relaunch_cmd_dirty) {
                    relaunch_dirty = true;
                    p.relaunch_cmd_dirty = false;
                }
                if (p.pending_os_notify) {
                    os_notify = true;
                    os_body_len = p.pending_os_notify_body_len;
                    @memcpy(os_body_buf[0..os_body_len], p.pending_os_notify_body[0..os_body_len]);
                    p.pending_os_notify = false;
                }
                p.mutex.unlock(self.io);
                if (cmd_len > 0) {
                    self.history.record(cmd_buf[0..cmd_len], cwd_buf[0..cwd_len], now_sec);
                }
                if (relaunch_dirty) {
                    self.state_dirty = true;
                }
                if (os_notify) {
                    var tbuf: [96]u8 = undefined;
                    var nbuf: [128]u8 = undefined;
                    const tname = tab.displayName(self.io, &nbuf);
                    const title = std.fmt.bufPrint(&tbuf, "Zarp · {s}", .{tname}) catch "Zarp";
                    const tn = @min(title.len, self.pending_notify_title.len);
                    @memcpy(self.pending_notify_title[0..tn], title[0..tn]);
                    self.pending_notify_title_len = tn;
                    const bn = @min(os_body_len, self.pending_notify_body.len);
                    @memcpy(self.pending_notify_body[0..bn], os_body_buf[0..bn]);
                    self.pending_notify_body_len = bn;
                    self.pending_notify_from_bg = (tab.id != self.active_tab_id);
                    self.pending_notify = true;
                }

                // Auto-close exited split pane (when user runs `exit` inside a sub-pane)
                if (!p.alive.load(.acquire)) {
                    // A shell that ended before its first prompt keeps its tab: closing it at
                    // every start would empty the saved workspace.
                    p.mutex.lockUncancelable(self.io);
                    const keep = p.diedEarly();
                    p.mutex.unlock(self.io);
                    if (keep) continue;
                    if (tab.panes.items.len > 1) {
                        self.closePaneAt(tab.id, pi);
                    } else if (self.tabs.items.len > 1) {
                        self.closeTab(tab.id);
                        break;
                    }
                }
            }
        }

        // 2. Refresh git branches and sync single-tab group headers
        for (self.tabs.items) |tab| {
            const is_active = (tab.id == self.active_tab_id);
            const interval: i64 = if (is_active) 1500 else 5000;

            for (tab.panes.items) |p| {
                p.refreshGitIfStale(now, interval);
                if (p.cwd_changed.swap(false, .acq_rel)) {
                    self.state_dirty = true;
                }
                if (is_active and p.unread) {
                    p.mutex.lockUncancelable(self.io);
                    p.unread = false;
                    p.mutex.unlock(self.io);
                }
            }

            self.followFolder(tab);
        }

        // Keep active project's .venv + detected commands cache fresh (cached per directory, <1ms on switch)
        {
            var acwd_buf: [512]u8 = undefined;
            const acwd = self.activeCwdCopy(&acwd_buf);
            if (acwd.len > 0) _ = self.commands.ensureDetectedForDir(acwd);
        }
        // The rows of an open palette point into the stores that changed above.
        if (self.cmd_palette_open) self.refreshCommandPalette();
        if (self.history_palette_open) self.refreshHistoryPalette();

        // Periodic checkpoint: atomically persist changes within 3s so reboots/crashes never lose tabs!
        if (self.state_dirty and (now - self.last_save_ms) >= 3000) {
            self.saveStateAtomic();
        }
    }

    // ---- Bulletproof Atomic JSON Persistence (v2 schema + v1 backwards-compat) ----

    const SavedGroupV2 = struct {
        id: u32,
        root_path: []const u8,
        color: []const u8 = "neutral",
        collapsed: bool = false,
    };

    const SavedPaneV2 = struct {
        cwd: []const u8,
        weight: f32 = 1.0,
        last_cmd: []const u8 = "",
    };

    const SavedTabV2 = struct {
        group_id: u32 = 0,
        cwd: []const u8 = "", // v1 fallback
        name: []const u8 = "",
        tag: []const u8 = "",
        color: []const u8 = "", // v1 group color or v2 tab override
        manual_group: bool = false,
        alone: bool = false,
        active_pane: usize = 0,
        split_dir: []const u8 = "horizontal",
        panes: []SavedPaneV2 = &.{},
    };

    const SavedWorkspace = struct {
        version: u32 = 1,
        sidebar_visible: bool = true,
        sidebar_width: f32 = config.default_sidebar_width,
        sidebar_zoom: f32 = 1.0,
        term_font_size: f32 = 14.0,
        theme: []const u8 = "",
        active_tab_index: usize = 0,
        groups: []SavedGroupV2 = &.{},
        tabs: []SavedTabV2 = &.{},
    };

    /// Writes `workspace.json.tmp` -> backs up existing file to `.bak` -> atomically renames to `workspace.json`.
    pub fn saveStateAtomic(self: *Workspace) void {
        if (self.tabs.items.len == 0) return;
        if (!self.owns_state) {
            self.state_dirty = false;
            return;
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);

        var active_idx: usize = 0;
        for (self.tabs.items, 0..) |t, i| {
            if (t.id == self.active_tab_id) {
                active_idx = i;
                break;
            }
        }

        const header = std.fmt.allocPrint(
            self.gpa,
            "{{\n  \"version\": 2,\n  \"sidebar_visible\": {s},\n  \"sidebar_width\": {d:.1},\n  \"sidebar_zoom\": {d:.1},\n  \"term_font_size\": {d:.1},\n  \"theme\": \"{s}\",\n  \"active_tab_index\": {d},\n  \"groups\": [\n",
            .{ if (self.cfg.sidebar_visible) "true" else "false", self.cfg.sidebar_width, self.cfg.sidebar_zoom, self.cfg.term_font_size, @tagName(config.theme_id), active_idx },
        ) catch return;
        defer self.gpa.free(header);
        out.appendSlice(self.gpa, header) catch return;

        for (self.groups.items, 0..) |g, gi| {
            const gpre = std.fmt.allocPrint(self.gpa, "    {{\"id\": {d}, \"root_path\": ", .{g.id}) catch return;
            defer self.gpa.free(gpre);
            out.appendSlice(self.gpa, gpre) catch return;
            appendJsonString(&out, self.gpa, g.pathSlice()) catch return;
            out.appendSlice(self.gpa, ", \"color\": ") catch return;
            appendJsonString(&out, self.gpa, g.color.name()) catch return;
            out.appendSlice(self.gpa, if (g.collapsed) ", \"collapsed\": true}" else ", \"collapsed\": false}") catch return;
            out.appendSlice(self.gpa, if (gi + 1 < self.groups.items.len) ",\n" else "\n") catch return;
        }

        out.appendSlice(self.gpa, "  ],\n  \"tabs\": [\n") catch return;

        for (self.tabs.items, 0..) |t, ti| {
            const tpre = std.fmt.allocPrint(self.gpa, "    {{\"group_id\": {d}, \"name\": ", .{t.group_id}) catch return;
            defer self.gpa.free(tpre);
            out.appendSlice(self.gpa, tpre) catch return;
            appendJsonString(&out, self.gpa, t.customNameSlice()) catch return;
            out.appendSlice(self.gpa, ", \"tag\": ") catch return;
            appendJsonString(&out, self.gpa, t.tagSlice()) catch return;
            out.appendSlice(self.gpa, ", \"color\": ") catch return;
            appendJsonString(&out, self.gpa, if (t.color_override) |c| c.name() else "") catch return;
            switch (t.placement) {
                .auto => {},
                .joined => out.appendSlice(self.gpa, ", \"manual_group\": true") catch return,
                .alone => out.appendSlice(self.gpa, ", \"alone\": true") catch return,
            }
            if (t.active_pane_idx > 0) {
                const ap = std.fmt.allocPrint(self.gpa, ", \"active_pane\": {d}", .{t.active_pane_idx}) catch return;
                defer self.gpa.free(ap);
                out.appendSlice(self.gpa, ap) catch return;
            }
            out.appendSlice(self.gpa, ", \"split_dir\": ") catch return;
            appendJsonString(&out, self.gpa, t.split_dir.name()) catch return;
            out.appendSlice(self.gpa, ", \"panes\": [") catch return;

            for (t.panes.items, 0..) |p, pi| {
                p.mutex.lockUncancelable(self.io);
                const cwd = p.cwdSlice();
                const last_cmd = p.relaunchSlice();
                out.appendSlice(self.gpa, "{\"cwd\": ") catch {
                    p.mutex.unlock(self.io);
                    return;
                };
                appendJsonString(&out, self.gpa, cwd) catch {
                    p.mutex.unlock(self.io);
                    return;
                };
                if (last_cmd.len > 0) {
                    out.appendSlice(self.gpa, ", \"last_cmd\": ") catch {
                        p.mutex.unlock(self.io);
                        return;
                    };
                    appendJsonString(&out, self.gpa, last_cmd) catch {
                        p.mutex.unlock(self.io);
                        return;
                    };
                }
                p.mutex.unlock(self.io);

                const wt = std.fmt.allocPrint(self.gpa, ", \"weight\": {d:.3}}}", .{t.pane_weights[pi]}) catch return;
                defer self.gpa.free(wt);
                out.appendSlice(self.gpa, wt) catch return;
                if (pi + 1 < t.panes.items.len) out.appendSlice(self.gpa, ", ") catch return;
            }

            out.appendSlice(self.gpa, if (ti + 1 < self.tabs.items.len) "]},\n" else "]}\n") catch return;
        }

        out.appendSlice(self.gpa, "  ]\n}\n") catch return;

        // Step 1: Write completely to .tmp
        std.Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = self.state_tmp_path,
            .data = out.items,
        }) catch return;
        config.restrictToOwner(self.state_tmp_path, 0o600);

        // Step 2: Best-effort backup existing good workspace.json -> .bak
        if (std.Io.Dir.cwd().readFileAlloc(self.io, self.state_file_path, self.gpa, .limited(max_state_bytes))) |prev| {
            defer self.gpa.free(prev);
            if (prev.len > 10) {
                std.Io.Dir.cwd().writeFile(self.io, .{
                    .sub_path = self.state_bak_path,
                    .data = prev,
                }) catch {};
                config.restrictToOwner(self.state_bak_path, 0o600);
            }
        } else |_| {}

        // Step 3: Atomic replace workspace.json.tmp -> workspace.json
        std.Io.Dir.rename(.cwd(), self.state_tmp_path, .cwd(), self.state_file_path, self.io) catch {
            // Fallback direct write if rename across devices failed
            std.Io.Dir.cwd().writeFile(self.io, .{
                .sub_path = self.state_file_path,
                .data = out.items,
            }) catch return;
            config.restrictToOwner(self.state_file_path, 0o600);
        };

        self.state_dirty = false;
        self.last_save_ms = session_mod.nowMs(self.io);
    }

    const max_state_bytes = 4 * 1024 * 1024;

    fn loadSavedJson(self: *Workspace, path: []const u8) ?std.json.Parsed(SavedWorkspace) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_state_bytes)) catch return null;
        defer self.gpa.free(bytes);
        // Strip UTF-8 BOM if present (e.g. edited with PowerShell / Notepad)
        const clean = if (bytes.len >= 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF)
            bytes[3..]
        else
            bytes;
        return std.json.parseFromSlice(SavedWorkspace, self.gpa, clean, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch {
            if (!self.owns_state) return null;
            // Keep the unreadable file: the next save would overwrite it, and then the backup too.
            const kept = std.fmt.allocPrint(self.gpa, "{s}.corrupt", .{path}) catch return null;
            defer self.gpa.free(kept);
            std.Io.Dir.rename(.cwd(), path, .cwd(), kept, self.io) catch {};
            return null;
        };
    }

    pub fn restoreOrInitTabs(self: *Workspace, cols: u16, rows: u16) !void {
        const parsed_opt = self.loadSavedJson(self.state_file_path) orelse self.loadSavedJson(self.state_bak_path);

        if (parsed_opt) |parsed| restore: {
            defer parsed.deinit();
            const sv = parsed.value;
            self.cfg.sidebar_visible = sv.sidebar_visible;
            // The window can be smaller now than at the save: the layout limits the width again.
            self.cfg.sidebar_width = std.math.clamp(sv.sidebar_width, config.min_sidebar_width, 4096.0);
            self.cfg.sidebar_zoom = config.clampSidebarZoom(sv.sidebar_zoom);
            self.cfg.term_font_size = std.math.clamp(sv.term_font_size, 10.0, 28.0);
            // Before any session exists: each new terminal takes the theme's colors.
            config.setTheme(.fromString(sv.theme));
            // The tabs belong to the Zarp that already runs.
            if (!self.owns_state) break :restore;

            // Restore explicit v2 groups first preserving exact order, colors & collapsed state
            var group_id_map = std.AutoHashMapUnmanaged(u32, u32).empty;
            defer group_id_map.deinit(self.gpa);

            if (sv.version >= 2 and sv.groups.len > 0) {
                for (sv.groups) |sg| {
                    const gid = self.next_group_id;
                    self.next_group_id += 1;
                    var g: ProjectGroup = .{
                        .id = gid,
                        .color = config.GroupColor.fromString(sg.color),
                        .collapsed = sg.collapsed,
                    };
                    g.setPath(sg.root_path);
                    self.groups.append(self.gpa, g) catch continue;
                    group_id_map.put(self.gpa, sg.id, gid) catch {};
                }
            }

            for (sv.tabs) |st| {
                const mapped_gid: ?u32 = if (sv.version >= 2 and st.group_id != 0)
                    group_id_map.get(st.group_id)
                else
                    null;

                const tab_color_ovr: ?config.GroupColor = if (sv.version >= 2 and st.color.len > 0)
                    config.GroupColor.fromString(st.color)
                else
                    null;
                const grp_col_v1: ?config.GroupColor = if (sv.version < 2 and st.color.len > 0)
                    config.GroupColor.fromString(st.color)
                else
                    null;

                const first_cwd: []const u8 = if (st.panes.len > 0 and st.panes[0].cwd.len > 0)
                    st.panes[0].cwd
                else if (st.cwd.len > 0)
                    st.cwd
                else
                    self.home_dir;

                const tab = self.newTab(
                    cols,
                    rows,
                    first_cwd,
                    "",
                    st.name,
                    st.tag,
                    mapped_gid,
                    grp_col_v1,
                    tab_color_ovr,
                    false,
                ) catch continue;

                if (mapped_gid != null) {
                    tab.placement = if (st.manual_group) .joined else if (st.alone) .alone else .auto;
                }
                tab.split_dir = SplitDir.fromString(st.split_dir);
                if (st.panes.len > 0) {
                    tab.pane_weights[0] = st.panes[0].weight;
                    if (st.panes[0].last_cmd.len > 0 and tab.panes.items.len > 0) {
                        const p0 = tab.panes.items[0];
                        p0.mutex.lockUncancelable(self.io);
                        p0.setSavedRelaunch(st.panes[0].last_cmd);
                        p0.mutex.unlock(self.io);
                    }
                }

                // Restore additional split panes (panes 1..N)
                if (st.panes.len > 1) {
                    var pi: usize = 1;
                    while (pi < @min(st.panes.len, MAX_PANES)) : (pi += 1) {
                        const pane_cwd = if (st.panes[pi].cwd.len > 0) st.panes[pi].cwd else first_cwd;
                        const sid = self.next_session_id;
                        self.next_session_id += 1;
                        const child_cols: u16 = if (tab.split_dir == .horizontal) @max(@as(u16, 16), cols / 2) else cols;
                        const child_rows: u16 = if (tab.split_dir == .vertical) @max(@as(u16, 4), rows / 2) else rows;
                        const sess = session_mod.Session.create(self.io, self.gpa, .{
                            .id = sid,
                            .group_id = tab.group_id,
                            .cols = child_cols,
                            .rows = child_rows,
                            .cwd = pane_cwd,
                            .integration_script = self.integration_script_path,
                            .saved_relaunch_cmd = st.panes[pi].last_cmd,
                            .cfg = &self.cfg,
                            .wakeup_fn = self.wakeup_fn,
                        }) catch continue;
                        tab.panes.append(self.gpa, sess) catch {
                            sess.destroy();
                            continue;
                        };
                        tab.pane_weights[tab.panes.items.len - 1] = st.panes[pi].weight;
                    }
                    tab.normalizeWeights();
                }
                tab.active_pane_idx = @min(st.active_pane, tab.panes.items.len - 1);
            }

            // Prune any saved groups that ended up empty
            var gi: usize = self.groups.items.len;
            while (gi > 0) {
                gi -= 1;
                self.pruneEmptyGroup(self.groups.items[gi].id);
            }

            if (self.tabs.items.len > 0) {
                const idx = @min(sv.active_tab_index, self.tabs.items.len - 1);
                self.selectTab(self.tabs.items[idx].id);
            }
        }

        if (self.tabs.items.len == 0) {
            var cwd_buf: [512]u8 = undefined;
            const cur_len = std.process.currentPath(self.io, &cwd_buf) catch 0;
            const start_dir = if (cur_len > 0) cwd_buf[0..cur_len] else self.home_dir;
            _ = try self.newTab(cols, rows, start_dir, "", "", "", null, .neutral, null, true);
        }
    }
};

fn appendJsonString(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            // One invalid byte would make the whole file unreadable.
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const end = @min(i + len, s.len);
            if (std.unicode.utf8ValidateSlice(s[i..end])) {
                try out.appendSlice(gpa, s[i..end]);
                i = end;
            } else {
                try out.appendSlice(gpa, "\xef\xbf\xbd");
                i += 1;
            }
            continue;
        }
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => if (c >= 0x20) try out.append(gpa, c),
        }
        i += 1;
    }
    try out.append(gpa, '"');
}
