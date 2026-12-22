const std = @import("std");

/// The longest link that Zarp opens. Login links of web services pass 2000 bytes.
pub const max_url_bytes = 4096;

/// Writes the character of a terminal cell, with its accents, for the search of a link. Returns
/// the length. A cell that cannot be part of a link gives a space: an empty one, a wide or
/// graphic character, a box drawing, punctuation that is not ASCII.
pub fn encodeCell(cp: u21, accents: []const u21, out: *[32]u8) usize {
    const letter = cp >= 0xC0 and cp < 0x2000 and cp != 0xD7 and cp != 0xF7;
    if (!(cp > 0x20 and cp < 0x7f) and !letter) {
        out[0] = ' ';
        return 1;
    }
    var n: usize = std.unicode.utf8Encode(cp, out) catch {
        out[0] = ' ';
        return 1;
    };
    for (accents) |a| {
        if (a < 0x300 or a > 0x36F or n + 4 > out.len) break;
        n += std.unicode.utf8Encode(a, out[n..]) catch break;
    }
    return n;
}

pub const UrlSpan = struct {
    start: usize,
    end: usize,
};

fn isUrlDelimiter(c: u8) bool {
    // Bytes from 0x80 on are letters here: see `encodeCell`.
    return c <= 0x20 or c == 0x7f or
        c == '"' or c == '\'' or c == '<' or c == '>' or
        c == '`' or c == '{' or c == '}' or c == '|' or
        c == '^' or c == '\\';
}

fn isTrailingJunk(c: u8) bool {
    return c == '.' or c == ',' or c == ';' or c == ':' or
        c == '!' or c == '?' or c == '\'' or c == '"' or
        c == '`' or c == '>' or c == '}' or c == ']';
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn looksLikeUrlToken(tok: []const u8) bool {
    if (startsWithIgnoreCase(tok, "https://") and tok.len > 8) return true;
    if (startsWithIgnoreCase(tok, "http://") and tok.len > 7) return true;
    if (startsWithIgnoreCase(tok, "www.") and tok.len > 5) {
        return std.mem.indexOfScalar(u8, tok[4..], '.') != null;
    }
    if (startsWithIgnoreCase(tok, "localhost:") and tok.len > 10 and std.ascii.isDigit(tok[10])) return true;
    if (startsWithIgnoreCase(tok, "127.0.0.1:") and tok.len > 10 and std.ascii.isDigit(tok[10])) return true;
    return false;
}

/// Finds a clickable URL span inside `line` that covers byte/column index `col`.
/// Handles surrounding brackets/parens cleanly (e.g. `(https://example.com)` and
/// `https://en.wikipedia.org/wiki/Zig_(programming_language)`).
pub fn findUrlAtIndex(line: []const u8, col: usize) ?UrlSpan {
    if (line.len == 0 or col >= line.len) return null;
    if (isUrlDelimiter(line[col])) return null;

    var start = col;
    while (start > 0 and !isUrlDelimiter(line[start - 1])) : (start -= 1) {}
    var end = col + 1;
    while (end < line.len and !isUrlDelimiter(line[end])) : (end += 1) {}

    // Trim opening wrappers like `(`, `[`, `(` before `http://...`
    while (start < end and (line[start] == '(' or line[start] == '[')) {
        if (looksLikeUrlToken(line[start..end])) break;
        start += 1;
    }

    // If token has a prefix like `url=https://...` or `->https://...`, advance to scheme start
    if (!looksLikeUrlToken(line[start..end])) {
        const sub = line[start..end];
        const scheme_off: ?usize =
            std.mem.indexOf(u8, sub, "https://") orelse
            std.mem.indexOf(u8, sub, "http://") orelse
            std.mem.indexOf(u8, sub, "www.") orelse
            std.mem.indexOf(u8, sub, "localhost:") orelse
            std.mem.indexOf(u8, sub, "127.0.0.1:");
        if (scheme_off) |off| {
            start += off;
        }
    }

    // Trim trailing punctuation while keeping balanced `)` for URLs like Wikipedia
    while (end > start) {
        const last = line[end - 1];
        if (last == ')') {
            var opens: usize = 0;
            var closes: usize = 0;
            for (line[start..end]) |ch| {
                if (ch == '(') opens += 1 else if (ch == ')') closes += 1;
            }
            if (closes > opens) {
                end -= 1;
                continue;
            }
            break;
        }
        if (isTrailingJunk(last)) {
            end -= 1;
            continue;
        }
        break;
    }

    if (col < start or col >= end) return null;
    if (!looksLikeUrlToken(line[start..end])) return null;
    return .{ .start = start, .end = end };
}

/// Validates and normalizes a URL to a null-terminated safe URI for `SDL_OpenURL`.
/// A byte outside ASCII is written as `%XX`, as a browser does.
/// Restricts strictly to `http://`, `https://`, and `mailto:` (never executes local binaries).
pub fn normalizeSafeUrl(raw: []const u8, out: []u8) ?[:0]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or out.len < 12) return null;

    for (trimmed) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return null;
    }

    var prefix: []const u8 = "";
    if (startsWithIgnoreCase(trimmed, "https://") or
        startsWithIgnoreCase(trimmed, "http://") or
        startsWithIgnoreCase(trimmed, "mailto:"))
    {
        prefix = "";
    } else if (startsWithIgnoreCase(trimmed, "www.")) {
        prefix = "https://";
    } else if (startsWithIgnoreCase(trimmed, "localhost:") or startsWithIgnoreCase(trimmed, "127.0.0.1:")) {
        prefix = "http://";
    } else {
        return null;
    }

    if (prefix.len + trimmed.len + 1 > out.len) return null;
    @memcpy(out[0..prefix.len], prefix);
    var n = prefix.len;
    for (trimmed) |ch| {
        if (ch < 0x80) {
            if (n + 2 > out.len) return null;
            out[n] = ch;
            n += 1;
        } else {
            if (n + 4 > out.len) return null;
            const hex = "0123456789ABCDEF";
            out[n..][0..3].* = .{ '%', hex[ch >> 4], hex[ch & 0xF] };
            n += 3;
        }
    }
    out[n] = 0;
    return out[0..n :0];
}
