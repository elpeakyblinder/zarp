const std = @import("std");
const builtin = @import("builtin");

pub const RGBA = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn withAlpha(self: RGBA, a: u8) RGBA {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = a };
    }

    pub fn blend(bg: RGBA, fg: RGBA, t: f32) RGBA {
        const clamped = std.math.clamp(t, 0.0, 1.0);
        const inv = 1.0 - clamped;
        return .{
            .r = @intFromFloat(@as(f32, @floatFromInt(bg.r)) * inv + @as(f32, @floatFromInt(fg.r)) * clamped),
            .g = @intFromFloat(@as(f32, @floatFromInt(bg.g)) * inv + @as(f32, @floatFromInt(fg.g)) * clamped),
            .b = @intFromFloat(@as(f32, @floatFromInt(bg.b)) * inv + @as(f32, @floatFromInt(fg.b)) * clamped),
            .a = 255,
        };
    }
};

/// Architectural low-saturation color themes for project groups & tab color overrides (Warp-inspired).
pub const GroupColor = enum(u8) {
    neutral = 0,
    crimson = 1,
    cobalt = 2,
    emerald = 3,
    amber = 4,
    violet = 5,
    teal = 6,

    pub const all = [_]GroupColor{ .neutral, .crimson, .cobalt, .emerald, .amber, .violet, .teal };

    pub fn next(self: GroupColor) GroupColor {
        return @enumFromInt((@intFromEnum(self) + 1) % 7);
    }

    pub fn fromHash(str: []const u8) GroupColor {
        var h: u32 = 2166136261;
        for (str) |c| {
            h ^= c;
            h *%= 16777619;
        }
        return @enumFromInt(@as(u8, @intCast((h % 6) + 1)));
    }

    pub const Palette = struct {
        group_bg: RGBA,
        row_bg: RGBA,
        row_hover: RGBA,
        row_active: RGBA,
        divider: RGBA,
        border_active: RGBA,
        accent: RGBA,
        tag_bg: RGBA,
    };

    pub fn palette(self: GroupColor) Palette {
        return switch (self) {
            .neutral => .{
                .group_bg = .{ .r = 22, .g = 23, .b = 26 },
                .row_bg = .{ .r = 24, .g = 25, .b = 29 },
                .row_hover = .{ .r = 32, .g = 34, .b = 39 },
                .row_active = .{ .r = 40, .g = 43, .b = 50 },
                .divider = .{ .r = 33, .g = 35, .b = 41 },
                .border_active = .{ .r = 122, .g = 132, .b = 152 },
                .accent = .{ .r = 148, .g = 156, .b = 172 },
                .tag_bg = .{ .r = 44, .g = 47, .b = 56 },
            },
            .crimson => .{
                .group_bg = .{ .r = 46, .g = 21, .b = 22 },
                .row_bg = .{ .r = 54, .g = 24, .b = 25 },
                .row_hover = .{ .r = 74, .g = 30, .b = 31 },
                .row_active = .{ .r = 108, .g = 36, .b = 36 },
                .divider = .{ .r = 68, .g = 30, .b = 31 },
                .border_active = .{ .r = 222, .g = 90, .b = 84 },
                .accent = .{ .r = 236, .g = 106, .b = 98 },
                .tag_bg = .{ .r = 90, .g = 34, .b = 34 },
            },
            .cobalt => .{
                .group_bg = .{ .r = 21, .g = 30, .b = 46 },
                .row_bg = .{ .r = 25, .g = 36, .b = 56 },
                .row_hover = .{ .r = 33, .g = 48, .b = 76 },
                .row_active = .{ .r = 43, .g = 66, .b = 104 },
                .divider = .{ .r = 34, .g = 49, .b = 74 },
                .border_active = .{ .r = 96, .g = 156, .b = 244 },
                .accent = .{ .r = 114, .g = 174, .b = 255 },
                .tag_bg = .{ .r = 36, .g = 56, .b = 92 },
            },
            .emerald => .{
                .group_bg = .{ .r = 19, .g = 38, .b = 28 },
                .row_bg = .{ .r = 23, .g = 46, .b = 34 },
                .row_hover = .{ .r = 30, .g = 62, .b = 45 },
                .row_active = .{ .r = 37, .g = 80, .b = 56 },
                .divider = .{ .r = 31, .g = 58, .b = 43 },
                .border_active = .{ .r = 74, .g = 198, .b = 132 },
                .accent = .{ .r = 92, .g = 216, .b = 148 },
                .tag_bg = .{ .r = 32, .g = 68, .b = 48 },
            },
            .amber => .{
                .group_bg = .{ .r = 44, .g = 34, .b = 18 },
                .row_bg = .{ .r = 54, .g = 41, .b = 21 },
                .row_hover = .{ .r = 70, .g = 54, .b = 26 },
                .row_active = .{ .r = 92, .g = 70, .b = 32 },
                .divider = .{ .r = 68, .g = 52, .b = 26 },
                .border_active = .{ .r = 232, .g = 180, .b = 76 },
                .accent = .{ .r = 244, .g = 196, .b = 96 },
                .tag_bg = .{ .r = 78, .g = 58, .b = 26 },
            },
            .violet => .{
                .group_bg = .{ .r = 33, .g = 24, .b = 48 },
                .row_bg = .{ .r = 40, .g = 29, .b = 58 },
                .row_hover = .{ .r = 54, .g = 38, .b = 78 },
                .row_active = .{ .r = 70, .g = 48, .b = 102 },
                .divider = .{ .r = 52, .g = 38, .b = 74 },
                .border_active = .{ .r = 166, .g = 122, .b = 246 },
                .accent = .{ .r = 184, .g = 148, .b = 255 },
                .tag_bg = .{ .r = 60, .g = 42, .b = 90 },
            },
            .teal => .{
                .group_bg = .{ .r = 18, .g = 38, .b = 43 },
                .row_bg = .{ .r = 22, .g = 46, .b = 52 },
                .row_hover = .{ .r = 29, .g = 62, .b = 70 },
                .row_active = .{ .r = 36, .g = 80, .b = 90 },
                .divider = .{ .r = 30, .g = 58, .b = 65 },
                .border_active = .{ .r = 76, .g = 200, .b = 214 },
                .accent = .{ .r = 98, .g = 218, .b = 232 },
                .tag_bg = .{ .r = 30, .g = 68, .b = 76 },
            },
        };
    }

    pub fn fromString(s: []const u8) GroupColor {
        return std.meta.stringToEnum(GroupColor, s) orelse .neutral;
    }

    pub fn name(self: GroupColor) []const u8 {
        return @tagName(self);
    }
};

pub const Theme = struct {
    // Crisp architectural matte-obsidian surfaces (linear, sharp, high-density)
    pub const app_bg = RGBA{ .r = 13, .g = 14, .b = 16 };
    pub const term_bg = RGBA{ .r = 13, .g = 14, .b = 16 };
    pub const sidebar_bg = RGBA{ .r = 18, .g = 19, .b = 22 };
    pub const hairline = RGBA{ .r = 35, .g = 37, .b = 44 };
    pub const hairline_strong = RGBA{ .r = 56, .g = 60, .b = 70 };
    pub const pane_divider = RGBA{ .r = 38, .g = 40, .b = 48 };
    pub const pane_focus_bar = RGBA{ .r = 96, .g = 156, .b = 244 };
    pub const drag_insert_line = RGBA{ .r = 96, .g = 165, .b = 250 };

    // Text hierarchy
    pub const text_primary = RGBA{ .r = 236, .g = 238, .b = 243 };
    pub const text_secondary = RGBA{ .r = 166, .g = 171, .b = 184 };
    pub const text_muted = RGBA{ .r = 108, .g = 113, .b = 128 };
    pub const text_path = RGBA{ .r = 132, .g = 138, .b = 154 };

    // Status indicators & tooltips
    pub const status_done_bg = RGBA{ .r = 22, .g = 56, .b = 38 };
    pub const status_done_fg = RGBA{ .r = 98, .g = 218, .b = 148 };
    pub const status_run_bg = RGBA{ .r = 56, .g = 44, .b = 20 };
    pub const status_run_fg = RGBA{ .r = 244, .g = 196, .b = 96 };
    pub const status_wait_bg = RGBA{ .r = 52, .g = 32, .b = 74 };
    pub const status_wait_fg = RGBA{ .r = 194, .g = 148, .b = 255 };
    pub const status_err_fg = RGBA{ .r = 236, .g = 100, .b = 96 };
    pub const unread_dot = RGBA{ .r = 82, .g = 156, .b = 255 };
    pub const claude_accent = RGBA{ .r = 228, .g = 128, .b = 88 };

    // Floating Popovers (Hover Tooltip & Color Picker)
    pub const popover_bg = RGBA{ .r = 23, .g = 24, .b = 28, .a = 252 };
    pub const popover_border = RGBA{ .r = 58, .g = 61, .b = 72 };

    // Flat 24px Bottom Engineering Bar
    pub const statusbar_bg = RGBA{ .r = 16, .g = 17, .b = 20 };
    pub const branch_gold = RGBA{ .r = 232, .g = 190, .b = 102 };

    // Selection & Cursor
    pub const selection_bg = RGBA{ .r = 66, .g = 114, .b = 196, .a = 110 };
    pub const cursor_bg = RGBA{ .r = 226, .g = 230, .b = 242, .a = 230 };

    // Default 16-color ANSI palette
    pub const ansi_palette: [16]RGBA = .{
        .{ .r = 34, .g = 36, .b = 44 },
        .{ .r = 235, .g = 94, .b = 94 },
        .{ .r = 98, .g = 209, .b = 140 },
        .{ .r = 238, .g = 196, .b = 102 },
        .{ .r = 104, .g = 166, .b = 248 },
        .{ .r = 186, .g = 136, .b = 248 },
        .{ .r = 92, .g = 210, .b = 216 },
        .{ .r = 212, .g = 216, .b = 226 },
        .{ .r = 92, .g = 96, .b = 112 },
        .{ .r = 248, .g = 122, .b = 122 },
        .{ .r = 128, .g = 232, .b = 168 },
        .{ .r = 250, .g = 216, .b = 132 },
        .{ .r = 138, .g = 190, .b = 255 },
        .{ .r = 208, .g = 168, .b = 255 },
        .{ .r = 126, .g = 232, .b = 238 },
        .{ .r = 245, .g = 247, .b = 252 },
    };
};

const posix_c = if (builtin.os.tag != .windows) struct {
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
} else struct {};

/// Leaves a file (0o600) or folder (0o700) readable by its owner only. History and saved
/// state hold commands and paths, sometimes credentials. On Windows the folder is inside the
/// user profile, which other accounts cannot read.
pub fn restrictToOwner(path: []const u8, mode: c_uint) void {
    if (builtin.os.tag == .windows) return;
    var buf: [1024]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = posix_c.chmod(@ptrCast(&buf), mode);
}

/// Stack of the threads Zarp starts. Zig's default is 16 MiB, and on Windows the whole of it is
/// committed when the thread starts: 16 MB of commit charge a pane for a stack that uses a few
/// kilobytes. 1 MiB is the size Windows gives a thread by default.
pub const worker_stack_size = 1024 * 1024;

pub const AppConfig = struct {
    sidebar_width: f32 = 248.0,
    sidebar_visible: bool = true,
    term_font_size: f32 = 14.0,
    ui_font_size: f32 = 12.5,
    /// Per-pane scrollback memory budget (2 MB * 20 panes = 40 MB hard ceiling).
    max_scrollback_bytes: usize = 2 * 1024 * 1024,
    max_scrollback_lines: usize = 6000,
    default_shell: []const u8 = "",

    pub fn configDirPath(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]u8 {
        if (builtin.os.tag == .windows) {
            const base = environ.get("APPDATA") orelse environ.get("USERPROFILE") orelse ".";
            return std.fmt.allocPrint(gpa, "{s}\\zarp", .{base});
        } else {
            const home = environ.get("HOME") orelse ".";
            return std.fmt.allocPrint(gpa, "{s}/.config/zarp", .{home});
        }
    }

    pub fn homeDir(environ: *const std.process.Environ.Map) []const u8 {
        if (builtin.os.tag == .windows) {
            return environ.get("USERPROFILE") orelse "C:\\";
        } else {
            return environ.get("HOME") orelse "/";
        }
    }
};
