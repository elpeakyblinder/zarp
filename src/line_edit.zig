const std = @import("std");

/// Caret and selection for a single-line text field stored in a fixed byte buffer.
/// Offsets are byte indexes that always sit on UTF-8 character boundaries.
/// `anchor == cursor` means there is no selection.
pub const State = struct {
    cursor: usize = 0,
    anchor: usize = 0,

    pub fn hasSelection(self: State) bool {
        return self.cursor != self.anchor;
    }

    pub fn selStart(self: State) usize {
        return @min(self.cursor, self.anchor);
    }

    pub fn selEnd(self: State) usize {
        return @max(self.cursor, self.anchor);
    }

    pub fn selectAll(self: *State, len: usize) void {
        self.anchor = 0;
        self.cursor = len;
    }

    pub fn clamp(self: *State, len: usize) void {
        self.cursor = @min(self.cursor, len);
        self.anchor = @min(self.anchor, len);
    }

    fn moveTo(self: *State, pos: usize, extend: bool) void {
        self.cursor = pos;
        if (!extend) self.anchor = pos;
    }

    /// Left/Right with no Shift collapse an existing selection to its edge, like text editors do.
    pub fn left(self: *State, buf: []const u8, word: bool, extend: bool) void {
        if (!extend and !word and self.hasSelection()) return self.moveTo(self.selStart(), false);
        self.moveTo(if (word) prevWord(buf, self.cursor) else prevChar(buf, self.cursor), extend);
    }

    pub fn right(self: *State, buf: []const u8, len: usize, word: bool, extend: bool) void {
        if (!extend and !word and self.hasSelection()) return self.moveTo(self.selEnd(), false);
        self.moveTo(if (word) nextWord(buf[0..len], self.cursor) else nextChar(buf[0..len], self.cursor), extend);
    }

    pub fn home(self: *State, extend: bool) void {
        self.moveTo(0, extend);
    }

    pub fn end(self: *State, len: usize, extend: bool) void {
        self.moveTo(len, extend);
    }

    /// Removes the selected bytes. Returns false when nothing was selected.
    pub fn deleteSelection(self: *State, buf: []u8, len: *usize) bool {
        if (!self.hasSelection()) return false;
        removeRange(buf, len, self.selStart(), self.selEnd());
        self.moveTo(self.selStart(), false);
        return true;
    }

    /// Backspace (or Ctrl+Backspace with `word`): delete the selection, else what is before the caret.
    pub fn deleteBackward(self: *State, buf: []u8, len: *usize, word: bool) void {
        if (self.deleteSelection(buf, len)) return;
        const from = if (word) prevWord(buf, self.cursor) else prevChar(buf, self.cursor);
        removeRange(buf, len, from, self.cursor);
        self.moveTo(from, false);
    }

    /// Delete (or Ctrl+Delete with `word`): delete the selection, else what is after the caret.
    pub fn deleteForward(self: *State, buf: []u8, len: *usize, word: bool) void {
        if (self.deleteSelection(buf, len)) return;
        const to = if (word) nextWord(buf[0..len.*], self.cursor) else nextChar(buf[0..len.*], self.cursor);
        removeRange(buf, len, self.cursor, to);
    }

    /// Deletes from the start of the field up to the caret (Cmd+Backspace on macOS).
    pub fn deleteToStart(self: *State, buf: []u8, len: *usize) void {
        if (self.deleteSelection(buf, len)) return;
        removeRange(buf, len, 0, self.cursor);
        self.moveTo(0, false);
    }

    /// Replaces the selection with `txt` at the caret. CR is dropped and LF becomes a space so the
    /// field stays one line. Text that does not fit is cut at a UTF-8 character boundary.
    pub fn insert(self: *State, buf: []u8, len: *usize, txt: []const u8) void {
        _ = self.deleteSelection(buf, len);
        var clean: [256]u8 = undefined;
        var clean_len: usize = 0;
        for (txt) |b| {
            if (clean_len >= clean.len) break;
            if (b == '\r') continue;
            clean[clean_len] = if (b == '\n' or b == '\t') ' ' else b;
            clean_len += 1;
        }
        var n = @min(clean_len, buf.len - len.*);
        while (n > 0 and n < clean_len and (clean[n] & 0xC0) == 0x80) n -= 1;
        if (n == 0) return;
        const at = self.cursor;
        std.mem.copyBackwards(u8, buf[at + n .. len.* + n], buf[at..len.*]);
        @memcpy(buf[at .. at + n], clean[0..n]);
        len.* += n;
        self.moveTo(at + n, false);
    }
};

fn removeRange(buf: []u8, len: *usize, from: usize, to: usize) void {
    if (to <= from) return;
    std.mem.copyForwards(u8, buf[from .. len.* - (to - from)], buf[to..len.*]);
    len.* -= to - from;
}

pub fn prevChar(buf: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var i = pos - 1;
    while (i > 0 and (buf[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

pub fn nextChar(buf: []const u8, pos: usize) usize {
    if (pos >= buf.len) return buf.len;
    var i = pos + 1;
    while (i < buf.len and (buf[i] & 0xC0) == 0x80) i += 1;
    return i;
}

/// Letters, digits, `_` and any non-ASCII byte (accents, ñ) count as part of a word.
fn isWordByte(b: u8) bool {
    return b >= 0x80 or std.ascii.isAlphanumeric(b) or b == '_';
}

pub fn prevWord(buf: []const u8, pos: usize) usize {
    var i = pos;
    while (i > 0 and !isWordByte(buf[i - 1])) i -= 1;
    while (i > 0 and isWordByte(buf[i - 1])) i -= 1;
    return i;
}

pub fn nextWord(buf: []const u8, pos: usize) usize {
    var i = pos;
    while (i < buf.len and !isWordByte(buf[i])) i += 1;
    while (i < buf.len and isWordByte(buf[i])) i += 1;
    return i;
}
