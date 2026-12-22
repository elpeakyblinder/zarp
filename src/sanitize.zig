//! Control-byte filtering for text that Zarp writes to the shell as if the user typed it.
//! Program output, the clipboard, saved state and file names are not typed by the user: a
//! carriage return in them runs a command, and ESC can close bracketed paste.

const std = @import("std");

pub const Keep = enum {
    /// Drop every control byte (single-line command text).
    none,
    /// Keep tab, line feed and carriage return (pasted text).
    whitespace,
};

/// Length of the control sequence at `text[i]`, or 0 when the byte is ordinary text.
/// Covers C0 (0x00-0x1F), DEL and C1 (U+0080-U+009F, encoded as 0xC2 0x80-0x9F).
fn controlLen(text: []const u8, i: usize, keep: Keep) usize {
    const b = text[i];
    if (b < 0x20) {
        if (keep == .whitespace and (b == '\t' or b == '\n' or b == '\r')) return 0;
        return 1;
    }
    if (b == 0x7f) return 1;
    if (b == 0xC2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9F) return 2;
    return 0;
}

/// True when `text` holds any control byte.
pub fn hasControl(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (controlLen(text, i, .none) != 0) return true;
    }
    return false;
}

/// Returns the next run of `text` without control bytes, starting at `pos.*`, and moves `pos.*`
/// past it. Returns null at the end of `text`.
pub fn nextRun(text: []const u8, pos: *usize, keep: Keep) ?[]const u8 {
    var i = pos.*;
    while (i < text.len) {
        const n = controlLen(text, i, keep);
        if (n == 0) break;
        i += n;
    }
    if (i >= text.len) {
        pos.* = text.len;
        return null;
    }
    const start = i;
    while (i < text.len and controlLen(text, i, keep) == 0) i += 1;
    pos.* = i;
    return text[start..i];
}

/// Copies `src` into `out` without control bytes. Stops when `out` is full.
pub fn strip(src: []const u8, out: []u8, keep: Keep) []const u8 {
    var n: usize = 0;
    var pos: usize = 0;
    while (nextRun(src, &pos, keep)) |run| {
        const take = @min(run.len, out.len - n);
        @memcpy(out[n .. n + take], run[0..take]);
        n += take;
        if (take < run.len) break;
    }
    return out[0..n];
}

/// The longest start of `s` that fits in `max` bytes and does not cut a UTF-8 character in two.
pub fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

/// Prefix of the private OSC 9 message that carries the command the user ran.
pub const trusted_cmd_prefix = "__zarp_cmd__:";

/// Returns the command in `body` ("__zarp_cmd__:<nonce>:<command>") when its nonce is the
/// session's. Any program can print an OSC 133 "command started" mark, so the shell
/// integration proves each command with a secret that only it and Zarp know.
pub fn trustedCommand(body: []const u8, nonce: []const u8) ?[]const u8 {
    if (nonce.len == 0) return null;
    if (!std.mem.startsWith(u8, body, trusted_cmd_prefix)) return null;
    const rest = body[trusted_cmd_prefix.len..];
    if (rest.len <= nonce.len or rest[nonce.len] != ':') return null;
    var diff: u8 = 0;
    for (rest[0..nonce.len], nonce) |a, b| diff |= a ^ b;
    if (diff != 0) return null;
    return rest[nonce.len + 1 ..];
}

const secret_markers = [_][]const u8{
    "password", "passwd",        "secret",      "token", "api_key",     "apikey", "api-key",
    "bearer ",  "authorization", "private_key", "ghp_",  "github_pat_", "akia",   "-----begin",
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// True when a command line probably holds a credential. Such commands stay out of the
/// history file, which is plain text.
pub fn looksLikeSecret(cmd: []const u8) bool {
    for (secret_markers) |m| {
        if (containsIgnoreCase(cmd, m)) return true;
    }
    // "sk-..." API keys, only at the start of a word ("task-runner" is not a key).
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, cmd, i, "sk-")) |at| : (i = at + 1) {
        if (at == 0) return true;
        switch (cmd[at - 1]) {
            ' ', '=', '"', '\'', ':' => return true,
            else => {},
        }
    }
    return false;
}

pub const ShellKind = enum { posix, windows };

fn isPlainPathByte(b: u8, kind: ShellKind) bool {
    if (b >= 0x80) return true; // UTF-8 text; the quote look-alikes are handled by the caller
    if (std.ascii.isAlphanumeric(b)) return true;
    return switch (b) {
        '/', '.', '_', '-', '+' => true,
        '\\', ':' => kind == .windows,
        else => false,
    };
}

/// U+2018..U+201B: PowerShell reads them as single quotes. U+201C..U+201E: as double quotes.
fn smartQuoteAt(path: []const u8, i: usize) enum { none, single, double } {
    if (i + 2 >= path.len or path[i] != 0xE2 or path[i + 1] != 0x80) return .none;
    return switch (path[i + 2]) {
        0x98...0x9B => .single,
        0x9C...0x9E => .double,
        else => .none,
    };
}

/// Writes a dropped file path into `out` as one literal shell argument. A name such as
/// `a;rm -rf x` or `$(cmd)` must reach the shell as text, not as code. Control bytes are
/// dropped. Returns null when `out` is too small.
pub fn quotePath(path: []const u8, out: []u8, kind: ShellKind) ?[]const u8 {
    var clean_buf: [4096]u8 = undefined;
    if (path.len > clean_buf.len) return null;
    const p = strip(path, &clean_buf, .none);

    var n: usize = 0;
    const put = struct {
        fn f(o: []u8, len: *usize, bytes: []const u8) bool {
            if (len.* + bytes.len > o.len) return false;
            @memcpy(o[len.* .. len.* + bytes.len], bytes);
            len.* += bytes.len;
            return true;
        }
    }.f;

    if (kind == .posix) {
        // Backslash before every byte that a shell could read as syntax.
        for (p, 0..) |b, i| {
            const plain = isPlainPathByte(b, kind) and !(i == 0 and (b == '-' or b == '+'));
            if (!plain and !put(out, &n, "\\")) return null;
            if (!put(out, &n, &.{b})) return null;
        }
        return out[0..n];
    }

    var needs_quotes = false;
    var needs_single = false;
    for (p, 0..) |b, i| {
        if (!isPlainPathByte(b, kind)) needs_quotes = true;
        if (b == '$' or b == '`') needs_single = true;
        switch (smartQuoteAt(p, i)) {
            .double => needs_single = true,
            .single => needs_quotes = true,
            .none => {},
        }
    }
    if (!needs_quotes and !needs_single) {
        if (!put(out, &n, p)) return null;
        return out[0..n];
    }
    if (!needs_single) {
        // Inside "..." only `$`, the backtick and double quotes are special, and none is here.
        if (!put(out, &n, "\"") or !put(out, &n, p) or !put(out, &n, "\"")) return null;
        return out[0..n];
    }
    // '...' is literal in PowerShell; a quote inside it is written twice.
    if (!put(out, &n, "'")) return null;
    var i: usize = 0;
    while (i < p.len) {
        if (p[i] == '\'') {
            if (!put(out, &n, "''")) return null;
            i += 1;
        } else if (smartQuoteAt(p, i) == .single) {
            if (!put(out, &n, p[i .. i + 3]) or !put(out, &n, p[i .. i + 3])) return null;
            i += 3;
        } else {
            if (!put(out, &n, p[i .. i + 1])) return null;
            i += 1;
        }
    }
    if (!put(out, &n, "'")) return null;
    return out[0..n];
}
