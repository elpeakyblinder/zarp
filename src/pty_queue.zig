//! Bytes on their way to the program in a tab. A program that is busy does not read its input:
//! the system then takes about 1 KB and refuses the rest. The rest waits here, in order, so no
//! thread of Zarp ever waits for the program.

const std = @import("std");

pub const paste_start = "\x1b[200~";
pub const paste_end = "\x1b[201~";

/// Replies to terminal queries that may wait at once. A program that prints thousands of queries
/// and reads none of the answers loses the later answers.
pub const max_reply_bytes: usize = 64 * 1024;

/// Memory kept after the queue drains. A big paste gives the rest back.
const keep_capacity: usize = 64 * 1024;

pub const Kind = enum {
    /// Typed or pasted text, a key, a mouse button.
    input,
    paste_start,
    paste_end,
    /// Answer of the terminal to a query of the program.
    reply,
    /// Mouse motion or wheel. Only the last one matters while the program is busy.
    event,
};

/// True for Ctrl+C, as a byte or in the keyboard protocol that Claude Code turns on.
pub fn isInterrupt(data: []const u8) bool {
    return std.mem.eql(u8, data, "\x03") or std.mem.eql(u8, data, "\x1b[99;5u");
}

/// FIFO of whole units: nothing lands inside a unit, and no reply lands inside a paste.
/// The owner provides the lock.
pub const PendingInput = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// Bytes at the start of `bytes` that were sent already.
    head: usize = 0,
    units: std.ArrayList(Unit) = .empty,
    unit_head: usize = 0,
    reply_bytes: usize = 0,
    /// Replies that arrived between the start and the end of a paste. They go after it.
    held_replies: std.ArrayList(u8) = .empty,
    /// A paste is being added: its start is in, its end is not.
    paste_open: bool = false,
    /// The program got the start of a paste and not its end.
    paste_sent: bool = false,

    const Unit = struct { kind: Kind, len: usize, left: usize };

    pub fn deinit(self: *PendingInput, gpa: std.mem.Allocator) void {
        self.bytes.deinit(gpa);
        self.units.deinit(gpa);
        self.held_replies.deinit(gpa);
        self.* = .{};
    }

    pub fn isEmpty(self: *const PendingInput) bool {
        return self.head >= self.bytes.items.len;
    }

    /// The bytes to send next.
    pub fn pending(self: *const PendingInput) []const u8 {
        return self.bytes.items[self.head..];
    }

    /// Adds what the user typed, pasted or clicked.
    pub fn addInput(self: *PendingInput, gpa: std.mem.Allocator, data: []const u8) !void {
        if (data.len == 0) return;
        const kind: Kind = if (std.mem.eql(u8, data, paste_start))
            .paste_start
        else if (std.mem.eql(u8, data, paste_end))
            .paste_end
        else
            .input;
        try self.push(gpa, kind, data);
        switch (kind) {
            .paste_start => self.paste_open = true,
            .paste_end => {
                self.paste_open = false;
                try self.releaseHeld(gpa);
            },
            else => {},
        }
    }

    /// Adds an answer to a query. Over the limit the whole answer is dropped, never a part.
    pub fn addReply(self: *PendingInput, gpa: std.mem.Allocator, data: []const u8) !void {
        if (data.len == 0) return;
        if (self.reply_bytes + data.len > max_reply_bytes) return error.TooManyReplies;
        if (self.paste_open) {
            try self.held_replies.appendSlice(gpa, data);
        } else {
            try self.push(gpa, .reply, data);
        }
        self.reply_bytes += data.len;
    }

    /// Adds a mouse motion or a wheel step. It takes the place of one that still waits at the
    /// end of the queue, so a busy program gets the last position and not a backlog.
    pub fn addEvent(self: *PendingInput, gpa: std.mem.Allocator, data: []const u8) !void {
        if (data.len == 0) return;
        if (self.units.items.len > self.unit_head) {
            const last = self.units.items[self.units.items.len - 1];
            if (last.kind == .event and last.left == last.len) {
                self.bytes.shrinkRetainingCapacity(self.bytes.items.len - last.len);
                _ = self.units.pop();
            }
        }
        try self.push(gpa, .event, data);
    }

    fn push(self: *PendingInput, gpa: std.mem.Allocator, kind: Kind, data: []const u8) !void {
        try self.units.ensureUnusedCapacity(gpa, 1);
        try self.bytes.appendSlice(gpa, data);
        self.units.appendAssumeCapacity(.{ .kind = kind, .len = data.len, .left = data.len });
    }

    fn releaseHeld(self: *PendingInput, gpa: std.mem.Allocator) !void {
        if (self.held_replies.items.len == 0) return;
        try self.push(gpa, .reply, self.held_replies.items);
        self.held_replies.clearRetainingCapacity();
    }

    /// Records that the first `n` pending bytes were sent.
    pub fn consume(self: *PendingInput, gpa: std.mem.Allocator, n: usize) void {
        self.head += n;
        var rest = n;
        while (rest > 0 and self.unit_head < self.units.items.len) {
            const u = &self.units.items[self.unit_head];
            const take = @min(rest, u.left);
            u.left -= take;
            rest -= take;
            if (u.kind == .reply) self.reply_bytes -= take;
            if (u.left > 0) break;
            switch (u.kind) {
                .paste_start => self.paste_sent = true,
                .paste_end => self.paste_sent = false,
                else => {},
            }
            self.unit_head += 1;
        }
        self.compact(gpa);
    }

    fn compact(self: *PendingInput, gpa: std.mem.Allocator) void {
        if (self.isEmpty()) {
            self.head = 0;
            self.unit_head = 0;
            if (self.bytes.capacity > keep_capacity) self.bytes.clearAndFree(gpa) else self.bytes.clearRetainingCapacity();
            if (self.units.capacity > 1024) self.units.clearAndFree(gpa) else self.units.clearRetainingCapacity();
            return;
        }
        if (self.head > keep_capacity and self.head > self.bytes.items.len / 2) {
            const left = self.bytes.items.len - self.head;
            std.mem.copyForwards(u8, self.bytes.items[0..left], self.bytes.items[self.head..]);
            self.bytes.shrinkRetainingCapacity(left);
            self.head = 0;
        }
        if (self.unit_head > 1024) {
            const left = self.units.items.len - self.unit_head;
            std.mem.copyForwards(Unit, self.units.items[0..left], self.units.items[self.unit_head..]);
            self.units.shrinkRetainingCapacity(left);
            self.unit_head = 0;
        }
    }

    /// Forgets everything that waits.
    pub fn clear(self: *PendingInput, gpa: std.mem.Allocator) void {
        self.bytes.clearAndFree(gpa);
        self.units.clearAndFree(gpa);
        self.held_replies.clearAndFree(gpa);
        self.head = 0;
        self.unit_head = 0;
        self.reply_bytes = 0;
        self.paste_open = false;
        self.paste_sent = false;
    }

    /// Ctrl+C while input waits: the user wants the program to stop, not to get the rest of a
    /// paste first. Drops the input that waits. A unit that was sent in part ends well: an escape
    /// sequence whole, a text at a character, and a paste with its end mark. Replies stay.
    pub fn cancelInput(self: *PendingInput, gpa: std.mem.Allocator) !void {
        var kept: PendingInput = .{ .paste_sent = self.paste_sent, .reply_bytes = 0 };
        errdefer kept.deinit(gpa);
        var open = self.paste_sent;
        var off = self.head;
        for (self.units.items[self.unit_head..], 0..) |u, i| {
            const data = self.bytes.items[off .. off + u.left];
            off += u.left;
            if (i == 0 and u.left < u.len) {
                const rest = if (u.kind != .input or u.len <= 32) data else blk: {
                    var n: usize = 0;
                    while (n < data.len and n < 3 and data[n] & 0xC0 == 0x80) n += 1;
                    break :blk data[0..n];
                };
                if (rest.len > 0) try kept.push(gpa, u.kind, rest);
                if (u.kind == .paste_start) open = true;
                if (u.kind == .paste_end) open = false;
            }
            // The end mark goes before the first reply, which must not land inside the paste.
            if (i == 0 and open) try kept.push(gpa, .paste_end, paste_end);
            if (u.kind == .reply and !(i == 0 and u.left < u.len)) try kept.push(gpa, .reply, data);
        }
        if (self.held_replies.items.len > 0) try kept.push(gpa, .reply, self.held_replies.items);
        for (kept.units.items) |u| {
            if (u.kind == .reply) kept.reply_bytes += u.left;
        }
        self.deinit(gpa);
        self.* = kept;
    }
};
