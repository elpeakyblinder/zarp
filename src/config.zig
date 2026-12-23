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
            // A group with no color of its own takes the tones of the theme.
            .neutral => theme.neutral,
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

/// The colors of one theme. `theme` holds the colors in use; `setTheme` changes them.
pub const ThemeColors = struct {
    // Surfaces
    app_bg: RGBA,
    term_bg: RGBA,
    sidebar_bg: RGBA,
    hairline: RGBA,
    hairline_strong: RGBA,
    pane_divider: RGBA,
    pane_focus_bar: RGBA,
    drag_insert_line: RGBA,

    // Text hierarchy
    text_primary: RGBA,
    text_secondary: RGBA,
    text_muted: RGBA,
    text_path: RGBA,

    // Status indicators & tooltips
    status_done_bg: RGBA,
    status_done_fg: RGBA,
    status_run_bg: RGBA,
    status_run_fg: RGBA,
    status_wait_bg: RGBA,
    status_wait_fg: RGBA,
    status_err_fg: RGBA,
    unread_dot: RGBA,
    claude_accent: RGBA,

    // Floating popovers (hover card, color picker)
    popover_bg: RGBA,
    popover_border: RGBA,

    // Bottom status bar
    statusbar_bg: RGBA,
    branch_gold: RGBA,

    // Selection & cursor
    selection_bg: RGBA,
    cursor_bg: RGBA,

    /// The row picked in a list (palettes, branch picker) and the relaunch chip.
    pick_bg: RGBA,
    pick_border: RGBA,

    /// The palette of a group with no color of its own.
    neutral: GroupColor.Palette,

    /// Default 16-color ANSI palette of the terminal.
    ansi_palette: [16]RGBA,
};

pub const ThemeId = enum(u8) {
    obsidian,
    terracotta,
    midnight,

    pub fn next(self: ThemeId) ThemeId {
        const n = std.enums.values(ThemeId).len;
        return @enumFromInt((@intFromEnum(self) + 1) % n);
    }

    /// An unknown or empty name gives the default theme.
    pub fn fromString(s: []const u8) ThemeId {
        return std.meta.stringToEnum(ThemeId, s) orelse .obsidian;
    }

    pub fn label(self: ThemeId) []const u8 {
        return switch (self) {
            .obsidian => "Obsidian",
            .terracotta => "Terracotta",
            .midnight => "Midnight",
        };
    }

    pub fn colors(self: ThemeId) *const ThemeColors {
        return switch (self) {
            .obsidian => &obsidian_theme,
            .terracotta => &terracotta_theme,
            .midnight => &midnight_theme,
        };
    }
};

/// The colors in use. Read and changed on the UI thread only.
pub var theme: ThemeColors = obsidian_theme;
pub var theme_id: ThemeId = .obsidian;

pub fn setTheme(id: ThemeId) void {
    theme_id = id;
    theme = id.colors().*;
}

/// Crisp matte-obsidian surfaces with cobalt accents. The first theme of Zarp.
const obsidian_theme: ThemeColors = .{
    .app_bg = .{ .r = 13, .g = 14, .b = 16 },
    .term_bg = .{ .r = 13, .g = 14, .b = 16 },
    .sidebar_bg = .{ .r = 18, .g = 19, .b = 22 },
    .hairline = .{ .r = 35, .g = 37, .b = 44 },
    .hairline_strong = .{ .r = 56, .g = 60, .b = 70 },
    .pane_divider = .{ .r = 38, .g = 40, .b = 48 },
    .pane_focus_bar = .{ .r = 96, .g = 156, .b = 244 },
    .drag_insert_line = .{ .r = 96, .g = 165, .b = 250 },

    .text_primary = .{ .r = 236, .g = 238, .b = 243 },
    .text_secondary = .{ .r = 166, .g = 171, .b = 184 },
    .text_muted = .{ .r = 108, .g = 113, .b = 128 },
    .text_path = .{ .r = 132, .g = 138, .b = 154 },

    .status_done_bg = .{ .r = 22, .g = 56, .b = 38 },
    .status_done_fg = .{ .r = 98, .g = 218, .b = 148 },
    .status_run_bg = .{ .r = 56, .g = 44, .b = 20 },
    .status_run_fg = .{ .r = 244, .g = 196, .b = 96 },
    .status_wait_bg = .{ .r = 52, .g = 32, .b = 74 },
    .status_wait_fg = .{ .r = 194, .g = 148, .b = 255 },
    .status_err_fg = .{ .r = 236, .g = 100, .b = 96 },
    .unread_dot = .{ .r = 82, .g = 156, .b = 255 },
    .claude_accent = .{ .r = 228, .g = 128, .b = 88 },

    .popover_bg = .{ .r = 23, .g = 24, .b = 28, .a = 252 },
    .popover_border = .{ .r = 58, .g = 61, .b = 72 },

    .statusbar_bg = .{ .r = 16, .g = 17, .b = 20 },
    .branch_gold = .{ .r = 232, .g = 190, .b = 102 },

    .selection_bg = .{ .r = 66, .g = 114, .b = 196, .a = 110 },
    .cursor_bg = .{ .r = 226, .g = 230, .b = 242, .a = 230 },

    .pick_bg = .{ .r = 43, .g = 66, .b = 104 },
    .pick_border = .{ .r = 96, .g = 156, .b = 244 },

    .neutral = .{
        .group_bg = .{ .r = 22, .g = 23, .b = 26 },
        .row_bg = .{ .r = 24, .g = 25, .b = 29 },
        .row_hover = .{ .r = 32, .g = 34, .b = 39 },
        .row_active = .{ .r = 40, .g = 43, .b = 50 },
        .divider = .{ .r = 33, .g = 35, .b = 41 },
        .border_active = .{ .r = 122, .g = 132, .b = 152 },
        .accent = .{ .r = 148, .g = 156, .b = 172 },
        .tag_bg = .{ .r = 44, .g = 47, .b = 56 },
    },

    .ansi_palette = .{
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
    },
};

/// Warm umber surfaces, cream text and terracotta accents.
const terracotta_theme: ThemeColors = .{
    .app_bg = .{ .r = 22, .g = 17, .b = 15 },
    .term_bg = .{ .r = 22, .g = 17, .b = 15 },
    .sidebar_bg = .{ .r = 28, .g = 22, .b = 19 },
    .hairline = .{ .r = 50, .g = 40, .b = 35 },
    .hairline_strong = .{ .r = 78, .g = 62, .b = 54 },
    .pane_divider = .{ .r = 54, .g = 43, .b = 37 },
    .pane_focus_bar = .{ .r = 217, .g = 119, .b = 87 },
    .drag_insert_line = .{ .r = 232, .g = 138, .b = 104 },

    .text_primary = .{ .r = 242, .g = 232, .b = 220 },
    .text_secondary = .{ .r = 186, .g = 170, .b = 156 },
    .text_muted = .{ .r = 132, .g = 116, .b = 104 },
    .text_path = .{ .r = 156, .g = 140, .b = 126 },

    .status_done_bg = .{ .r = 34, .g = 52, .b = 32 },
    .status_done_fg = .{ .r = 150, .g = 208, .b = 128 },
    .status_run_bg = .{ .r = 62, .g = 44, .b = 22 },
    .status_run_fg = .{ .r = 240, .g = 186, .b = 98 },
    .status_wait_bg = .{ .r = 60, .g = 34, .b = 54 },
    .status_wait_fg = .{ .r = 222, .g = 152, .b = 206 },
    .status_err_fg = .{ .r = 236, .g = 102, .b = 86 },
    .unread_dot = .{ .r = 232, .g = 138, .b = 104 },
    .claude_accent = .{ .r = 228, .g = 128, .b = 88 },

    .popover_bg = .{ .r = 33, .g = 26, .b = 23, .a = 252 },
    .popover_border = .{ .r = 82, .g = 65, .b = 56 },

    .statusbar_bg = .{ .r = 25, .g = 19, .b = 17 },
    .branch_gold = .{ .r = 230, .g = 186, .b = 112 },

    .selection_bg = .{ .r = 196, .g = 106, .b = 76, .a = 105 },
    .cursor_bg = .{ .r = 242, .g = 226, .b = 210, .a = 230 },

    .pick_bg = .{ .r = 94, .g = 50, .b = 36 },
    .pick_border = .{ .r = 217, .g = 119, .b = 87 },

    .neutral = .{
        .group_bg = .{ .r = 31, .g = 25, .b = 22 },
        .row_bg = .{ .r = 35, .g = 28, .b = 24 },
        .row_hover = .{ .r = 46, .g = 37, .b = 32 },
        .row_active = .{ .r = 60, .g = 47, .b = 40 },
        .divider = .{ .r = 48, .g = 39, .b = 34 },
        .border_active = .{ .r = 176, .g = 134, .b = 110 },
        .accent = .{ .r = 196, .g = 162, .b = 140 },
        .tag_bg = .{ .r = 64, .g = 50, .b = 42 },
    },

    .ansi_palette = .{
        .{ .r = 46, .g = 37, .b = 33 },
        .{ .r = 228, .g = 100, .b = 86 },
        .{ .r = 154, .g = 198, .b = 114 },
        .{ .r = 234, .g = 186, .b = 98 },
        .{ .r = 124, .g = 164, .b = 214 },
        .{ .r = 206, .g = 134, .b = 178 },
        .{ .r = 112, .g = 192, .b = 178 },
        .{ .r = 222, .g = 210, .b = 196 },
        .{ .r = 112, .g = 98, .b = 88 },
        .{ .r = 246, .g = 126, .b = 106 },
        .{ .r = 178, .g = 220, .b = 138 },
        .{ .r = 248, .g = 208, .b = 130 },
        .{ .r = 154, .g = 190, .b = 234 },
        .{ .r = 228, .g = 162, .b = 202 },
        .{ .r = 142, .g = 216, .b = 200 },
        .{ .r = 250, .g = 242, .b = 232 },
    },
};

/// Blue-black surfaces with periwinkle and violet accents.
const midnight_theme: ThemeColors = .{
    .app_bg = .{ .r = 11, .g = 13, .b = 22 },
    .term_bg = .{ .r = 11, .g = 13, .b = 22 },
    .sidebar_bg = .{ .r = 15, .g = 18, .b = 30 },
    .hairline = .{ .r = 31, .g = 36, .b = 56 },
    .hairline_strong = .{ .r = 50, .g = 58, .b = 88 },
    .pane_divider = .{ .r = 34, .g = 40, .b = 62 },
    .pane_focus_bar = .{ .r = 122, .g = 162, .b = 247 },
    .drag_insert_line = .{ .r = 130, .g = 170, .b = 255 },

    .text_primary = .{ .r = 222, .g = 228, .b = 248 },
    .text_secondary = .{ .r = 156, .g = 166, .b = 198 },
    .text_muted = .{ .r = 100, .g = 110, .b = 144 },
    .text_path = .{ .r = 124, .g = 134, .b = 170 },

    .status_done_bg = .{ .r = 20, .g = 50, .b = 44 },
    .status_done_fg = .{ .r = 110, .g = 214, .b = 170 },
    .status_run_bg = .{ .r = 54, .g = 44, .b = 24 },
    .status_run_fg = .{ .r = 240, .g = 196, .b = 110 },
    .status_wait_bg = .{ .r = 46, .g = 34, .b = 78 },
    .status_wait_fg = .{ .r = 178, .g = 150, .b = 255 },
    .status_err_fg = .{ .r = 240, .g = 108, .b = 120 },
    .unread_dot = .{ .r = 122, .g = 162, .b = 247 },
    .claude_accent = .{ .r = 228, .g = 128, .b = 88 },

    .popover_bg = .{ .r = 19, .g = 23, .b = 38, .a = 252 },
    .popover_border = .{ .r = 52, .g = 60, .b = 92 },

    .statusbar_bg = .{ .r = 13, .g = 16, .b = 26 },
    .branch_gold = .{ .r = 226, .g = 190, .b = 116 },

    .selection_bg = .{ .r = 82, .g = 110, .b = 200, .a = 110 },
    .cursor_bg = .{ .r = 214, .g = 222, .b = 250, .a = 230 },

    .pick_bg = .{ .r = 40, .g = 54, .b = 104 },
    .pick_border = .{ .r = 122, .g = 162, .b = 247 },

    .neutral = .{
        .group_bg = .{ .r = 19, .g = 22, .b = 36 },
        .row_bg = .{ .r = 22, .g = 26, .b = 42 },
        .row_hover = .{ .r = 30, .g = 35, .b = 56 },
        .row_active = .{ .r = 38, .g = 45, .b = 72 },
        .divider = .{ .r = 30, .g = 35, .b = 54 },
        .border_active = .{ .r = 112, .g = 128, .b = 176 },
        .accent = .{ .r = 140, .g = 154, .b = 196 },
        .tag_bg = .{ .r = 40, .g = 46, .b = 74 },
    },

    .ansi_palette = .{
        .{ .r = 30, .g = 34, .b = 52 },
        .{ .r = 240, .g = 108, .b = 120 },
        .{ .r = 140, .g = 210, .b = 140 },
        .{ .r = 232, .g = 196, .b = 120 },
        .{ .r = 122, .g = 162, .b = 247 },
        .{ .r = 180, .g = 146, .b = 250 },
        .{ .r = 110, .g = 206, .b = 230 },
        .{ .r = 196, .g = 204, .b = 232 },
        .{ .r = 80, .g = 90, .b = 126 },
        .{ .r = 255, .g = 132, .b = 144 },
        .{ .r = 164, .g = 230, .b = 160 },
        .{ .r = 246, .g = 214, .b = 146 },
        .{ .r = 150, .g = 184, .b = 255 },
        .{ .r = 202, .g = 172, .b = 255 },
        .{ .r = 140, .g = 224, .b = 244 },
        .{ .r = 236, .g = 240, .b = 252 },
    },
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

pub const default_sidebar_width: f32 = 248.0;
pub const min_sidebar_width: f32 = 160.0;
/// The sidebar takes at most this part of the window.
pub const max_sidebar_share: f32 = 0.40;

/// A width that the sidebar can have in a window of `window_w`, both before the display scale.
pub fn clampSidebarWidth(width: f32, window_w: f32) f32 {
    return @max(min_sidebar_width, @min(width, window_w * max_sidebar_share));
}

/// The nearest step of a tenth, so ten steps up and ten down give the same size.
pub fn clampSidebarZoom(zoom: f32) f32 {
    return @round(std.math.clamp(zoom, 0.7, 1.5) * 10.0) / 10.0;
}

pub const AppConfig = struct {
    /// Before the display scale. The user drags the right edge of the sidebar to change it.
    sidebar_width: f32 = default_sidebar_width,
    /// Size of the text and rows of the sidebar. The terminal has its own font size.
    sidebar_zoom: f32 = 1.0,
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
