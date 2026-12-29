//! The place of the pointer as the program in a pane wants it: in cells, or in pixels (mode 1016).
//! A program that asked for pixels divides them by the size of a cell, so cells in their place put
//! every press at the top left of its screen. Claude Code asks for pixels while it shows something
//! that reacts to the pointer, as the `image-preview` plugin does on a message with an
//! `[Image #N]`.

const std = @import("std");
const ghostty_vt = @import("ghostty-vt");

/// What the mouse did, for a program that reads it.
pub const Event = struct {
    kind: Kind,
    /// The button, and the modifier keys that are held, as the report has them.
    code: u8,
    pos: Pos,

    pub const Kind = enum { press, release, motion, wheel };

    /// The report, or nothing when the old format has no room for the place.
    pub fn encode(self: Event, fmt: Format, buf: *[32]u8) []const u8 {
        const at = self.pos.report(fmt);
        if (fmt != .x10) {
            const suffix: u8 = if (self.kind == .release) 'm' else 'M';
            return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ self.code, at.x, at.y, suffix }) catch "";
        }
        if (at.x > 223 or at.y > 223) return "";
        // The old format does not tell which button went up.
        const code = if (self.kind == .release) self.code | 3 else self.code;
        buf[0..6].* = .{ 0x1b, '[', 'M', code + 32, @intCast(at.x + 32), @intCast(at.y + 32) };
        return buf[0..6];
    }
};

pub const Format = enum {
    /// Cells, in the old report that has no room for more than 223.
    x10,
    /// Cells (mode 1006).
    sgr,
    /// Pixels (mode 1016).
    sgr_pixels,
};

/// The program of `t` reads the mouse.
pub fn isRead(t: *const ghostty_vt.Terminal) bool {
    return t.modes.get(.mouse_event_x10) or t.modes.get(.mouse_event_normal) or
        t.modes.get(.mouse_event_button) or t.modes.get(.mouse_event_any);
}

/// The format that the program of `t` asked for last.
pub fn format(t: *const ghostty_vt.Terminal) Format {
    return switch (t.flags.mouse_format) {
        .sgr_pixels => .sgr_pixels,
        .sgr => .sgr,
        // The program turned its last format off, or Zarp does not send it. One that it asked for
        // before is still on: Claude Code goes from 1016 back to 1006 this way.
        else => if (t.modes.get(.mouse_format_sgr_pixels))
            .sgr_pixels
        else if (t.modes.get(.mouse_format_sgr))
            .sgr
        else
            .x10,
    };
}

/// A place on the screen of a program, from zero at the top left.
pub const Pos = struct {
    col: i32 = -1,
    row: i32 = -1,
    /// The pixel, where a cell has the size that the program is told: the drawn size, rounded.
    x: i32 = -1,
    y: i32 = -1,

    /// `x` and `y` are drawn pixels from the corner of the grid. A place outside of the grid
    /// becomes the nearest one in it.
    pub fn at(x: f32, y: f32, cell_w: f32, cell_h: f32, cols: u16, rows: u16) Pos {
        const h = axis(x, cell_w, cols);
        const v = axis(y, cell_h, rows);
        return .{ .col = h.cell, .row = v.cell, .x = h.pixel, .y = v.pixel };
    }

    fn axis(off: f32, size: f32, count: u16) struct { cell: i32, pixel: i32 } {
        const told: i32 = @max(1, @as(i32, @intFromFloat(@round(size))));
        const cells = off / size;
        const cell = std.math.clamp(@as(i32, @intFromFloat(@floor(cells))), 0, @as(i32, count) - 1);
        const inside = (cells - @as(f32, @floatFromInt(cell))) * @as(f32, @floatFromInt(told));
        return .{
            .cell = cell,
            .pixel = cell * told + std.math.clamp(@as(i32, @intFromFloat(@floor(inside))), 0, told - 1),
        };
    }

    pub fn sameCell(self: Pos, other: Pos) bool {
        return self.col == other.col and self.row == other.row;
    }

    /// The same place on another row. `cell_h` is the height that the program is told.
    pub fn onRow(self: Pos, row: i32, cell_h: u32) Pos {
        var pos = self;
        pos.row = row;
        pos.y += (row - self.row) * @as(i32, @intCast(cell_h));
        return pos;
    }

    /// The program wants to know of a move from `last` to here: to another cell, or to another
    /// pixel when it asked for pixels.
    pub fn movedFrom(self: Pos, last: Pos, fmt: Format) bool {
        return !self.sameCell(last) or (fmt == .sgr_pixels and (self.x != last.x or self.y != last.y));
    }

    /// The two numbers of a report: cells count from one, pixels from zero.
    pub fn report(self: Pos, fmt: Format) struct { x: u32, y: u32 } {
        return switch (fmt) {
            .x10, .sgr => .{ .x = @intCast(@max(0, self.col) + 1), .y = @intCast(@max(0, self.row) + 1) },
            .sgr_pixels => .{ .x = @intCast(@max(0, self.x)), .y = @intCast(@max(0, self.y)) },
        };
    }
};
