//! Keeps a press back while the view of Claude Code scrolls.
//!
//! Claude Code reads the wheel at once and draws the scroll over the next frames. In a part that it
//! did not draw before, or on a busy computer, a frame can take half a second. It ties the start of
//! a selection to the text of its last frame, so a press in the middle of the scroll goes away with
//! that text, and the selection takes in every row in between. The press waits here, with what
//! follows it, until the view stands still.
//!
//! A picture that does not change is no proof of that: the next frame can be on its way. But a
//! program that prepares a frame does not read its input. So while a press waits, the program gets
//! the place of the pointer again and again. When it reads that in time, no frame is on its way.

const std = @import("std");
const mouse = @import("mouse.zig");

/// Rows that are compared. A taller screen is judged by its first ones.
pub const max_rows = 256;

/// A program with nothing to do reads what it gets much sooner than this.
const answer_ms: i64 = 15;
/// The view stands still when the program read so many times in a row in time, without a long move
/// in between.
const enough_answers = 3;
/// Where nobody can tell what the program read, only the time since the last wheel step or long
/// move counts. Few frames take longer than this.
const blind_wait_ms: i64 = 400;
/// Claude Code slows down before it stops. A move of so few rows is the last one, or new output.
const last_move_rows = 3;
/// No press waits longer than this after the last wheel step, however busy the program is and however
/// much new output moves the view.
const max_scroll_ms: i64 = 3000;

const long_ago: i64 = std.math.minInt(i64) / 2;

pub const MouseGate = struct {
    /// What the rows say in the last frame, and in the one that the user pressed on.
    rows: Rows = .{},
    pressed: Rows = .{},

    wheel_ms: i64 = long_ago,
    /// The last wheel step or long move.
    scrolled_ms: i64 = long_ago,
    /// When the program last got the place of the pointer. Null when a new count starts.
    asked_ms: ?i64 = null,
    answers: u8 = 0,

    waiting: [16]mouse.Event = undefined,
    waiting_len: usize = 0,

    /// The press that the program got last, and on which row. The rest of its drag goes `shift` rows
    /// further down than the pointer.
    down: bool = false,
    down_pos: mouse.Pos = .{},
    down_row: i32 = 0,
    shift: i32 = 0,

    /// Each row as a number that stands for its text. 0 is an empty row.
    const Rows = struct {
        text: [max_rows]u64 = undefined,
        len: usize = 0,

        fn set(self: *Rows, text: []const u64) void {
            self.len = @min(text.len, max_rows);
            @memcpy(self.text[0..self.len], text[0..self.len]);
        }

        fn slice(self: *const Rows) []const u64 {
            return self.text[0..self.len];
        }
    };

    /// The view can still scroll: `frame` wants to know each frame.
    pub fn watches(self: *const MouseGate, now: i64) bool {
        return now - self.wheel_ms < max_scroll_ms;
    }

    /// The program gets steps of the wheel. `rows` is the screen before them.
    pub fn wheel(self: *MouseGate, rows: []const u64, now: i64) void {
        if (!self.watches(now)) self.rows.set(rows);
        self.wheel_ms = now;
        self.scrolled_ms = now;
    }

    /// The program drew a frame.
    pub fn frame(self: *MouseGate, rows: []const u64, now: i64) void {
        // The program clears the screen and draws all of it again.
        if (std.mem.allEqual(u64, rows, 0)) return;
        if (isLongMove(self.rows.slice(), rows)) {
            self.scrolled_ms = now;
            self.asked_ms = null;
        }
        self.rows.set(rows);
    }

    /// Adds an event for the program. It comes out with `next`.
    pub fn add(self: *MouseGate, ev: mouse.Event, now: i64) void {
        if (self.isEmpty()) {
            if (ev.kind == .press and self.watches(now)) self.pressed = self.rows else self.pressed.len = 0;
            self.asked_ms = null;
        } else {
            // Of the way of the pointer only the end matters.
            const last = &self.waiting[self.waiting_len - 1];
            if (ev.kind == .motion and last.kind == .motion and last.code == ev.code) {
                last.* = ev;
                return;
            }
        }
        self.waiting[self.waiting_len] = ev;
        self.waiting_len += 1;
    }

    pub fn isEmpty(self: *const MouseGate) bool {
        return self.waiting_len == 0;
    }

    pub fn isFull(self: *const MouseGate) bool {
        return self.waiting_len == self.waiting.len;
    }

    /// A press waits, and its button is still down.
    pub fn dragWaits(self: *const MouseGate) bool {
        var down = false;
        for (self.waiting[0..self.waiting_len]) |ev| switch (ev.kind) {
            .press => down = true,
            .release => down = false,
            else => {},
        };
        return down;
    }

    /// The press that has to wait while the view scrolls. `step` tells for how long.
    pub fn held(self: *const MouseGate, now: i64) ?mouse.Event {
        if (self.isEmpty() or self.waiting[0].kind != .press or !self.watches(now)) return null;
        return self.waiting[0];
    }

    pub const Step = enum {
        wait,
        /// Send the place of the pointer, which the program knows. Then wait.
        ask,
        /// Send all that waits.
        send,
    };

    /// What to do now about the press that waits. `unread`: whether the program left something
    /// unread. Null when nobody can tell.
    pub fn step(self: *MouseGate, unread: ?bool, now: i64) Step {
        const late = unread orelse return if (now - self.scrolled_ms < blind_wait_ms) .wait else .send;
        if (self.asked_ms) |ms| {
            if (now - ms < answer_ms) return .wait;
            self.answers += 1;
        } else {
            self.answers = 0;
        }
        if (late) {
            self.asked_ms = null;
            return .wait;
        }
        if (self.answers >= enough_answers) return .send;
        self.asked_ms = now;
        return .ask;
    }

    /// The next event for the program, on the row where it belongs now. `cell_h` is the height of a
    /// row in the pixels that the program is told.
    pub fn next(self: *MouseGate, cell_h: u32) ?mouse.Event {
        if (self.isEmpty()) return null;
        var ev = self.waiting[0];
        if (ev.kind == .press) self.aim();
        self.waiting_len -= 1;
        std.mem.copyForwards(mouse.Event, self.waiting[0..self.waiting_len], self.waiting[1 .. self.waiting_len + 1]);

        if (!self.down) return ev;
        if (ev.kind == .release) self.down = false;
        // A click is a press and a release in one cell.
        const row = if (ev.pos.sameCell(self.down_pos)) self.down_row else ev.pos.row + self.shift;
        ev.pos = ev.pos.onRow(row, cell_h);
        return ev;
    }

    /// Finds the place for the press that is next, and for what follows it.
    ///
    /// A drag that ended while it waited goes to the text that the user dragged over. While the
    /// button is down the user sees the view as it is now: after a short move the press stays with
    /// its text, and after a long one it stays under the pointer.
    fn aim(self: *MouseGate) void {
        const pos = self.waiting[0].pos;
        var first = pos.row;
        var last = pos.row;
        const ended = for (self.waiting[0..self.waiting_len]) |ev| {
            first = @min(first, ev.pos.row);
            last = @max(last, ev.pos.row);
            if (ev.kind == .release) break true;
        } else false;
        self.down = true;
        self.down_pos = pos;
        if (ended) {
            self.shift = self.textShift(first, last) orelse 0;
            self.down_row = pos.row + self.shift;
        } else {
            self.shift = 0;
            const moved = self.textShift(pos.row, pos.row) orelse 0;
            self.down_row = if (@abs(moved) <= last_move_rows) pos.row + moved else pos.row;
        }
    }

    /// How many rows down the text went that was on these rows at the press. Null when it is not on
    /// screen as it was.
    fn textShift(self: *const MouseGate, first: i32, last: i32) ?i32 {
        const was = self.pressed.slice();
        const is = self.rows.slice();
        if (first < 0 or last >= was.len) return null;
        const from: usize = @intCast(first);
        const to: usize = @intCast(last + 1);
        // The rows around tell equal and empty rows apart.
        const top = from -| 3;
        const around = was[top..@min(to + 3, was.len)];
        var with_text: usize = 0;
        for (around) |text| with_text += @intFromBool(text != 0);

        var most: usize = 0;
        var shift: i32 = 0;
        var n: i32 = 0;
        while (n < is.len) : (n += 1) {
            for ([_]i32{ n, -n }) |d| {
                if (first + d < 0 or last + d >= is.len) continue;
                const at: usize = @intCast(first + d);
                if (!std.mem.eql(u64, was[from..to], is[at..][0 .. to - from])) continue;
                var equal: usize = 0;
                for (around, top..) |text, y| {
                    const row = @as(i32, @intCast(y)) + d;
                    if (text == 0 or row < 0 or row >= is.len) continue;
                    equal += @intFromBool(is[@intCast(row)] == text);
                }
                if (equal <= most) continue;
                most = equal;
                shift = d;
            }
        }
        return if (most > 0 and most * 2 >= with_text) shift else null;
    }

    /// The text is not where it was, nor a few rows away from there.
    fn isLongMove(before: []const u64, after: []const u64) bool {
        var with_text: usize = 0;
        for (after) |text| with_text += @intFromBool(text != 0);
        for (0..@min(last_move_rows + 1, before.len, after.len)) |n| {
            // The prompt and the lines around the text stay in place, and a spinner or a new word
            // changes a row or two. What most rows do is what the text does.
            const equal = @max(equalRows(before, after[n..]), equalRows(before[n..], after));
            if (equal * 2 >= with_text) return false;
        }
        return true;
    }

    /// Rows with the same text in the same place, up to the end of the shorter side.
    fn equalRows(a: []const u64, b: []const u64) usize {
        const len = @min(a.len, b.len);
        var n: usize = 0;
        for (a[0..len], b[0..len]) |x, y| n += @intFromBool(x == y and x != 0);
        return n;
    }
};
