//! How Zarp recognizes Claude Code, and what Claude Code shows around its prompt.
//!
//! While the prompt holds an unsent message, a question of Claude Code takes no keys. Claude Code
//! says so in the last row of the question: "Send or clear your message to answer · ctrl+s to
//! stash". Ctrl+S puts the message aside, and "draft stashed" shows until it comes back.

const std = @import("std");

const row_max = 512;

/// True for a window title that Claude Code sets: "✳ Fix the login" or "Claude Code". A title
/// that only mentions it (a file name in vim) is not one.
pub fn isClaudeTitle(title: []const u8) bool {
    const mark = "\xe2\x9c\xb3"; // ✳ U+2733
    const t = std.mem.trim(u8, title, " ");
    return std.mem.startsWith(u8, t, mark) or std.mem.eql(u8, t, "Claude Code");
}

/// True for a command line that starts Claude Code. An alias or a script needs no entry here:
/// Claude Code also reports itself with OSC 7501.
pub fn isClaudeCommand(cmd: []const u8) bool {
    const runners = [_][]const u8{ "npx", "bunx", "pnpx", "npm", "pnpm", "yarn", "bun", "deno" };
    var words = std.mem.tokenizeAny(u8, cmd, " \t");
    var at_start = true;
    var by_runner = false;
    var in_quotes = false;
    while (words.next()) |word| {
        const quoted = in_quotes;
        for (word) |ch| {
            if (ch == '"' or ch == '\'') in_quotes = !in_quotes;
        }
        if (quoted) continue;
        if (std.mem.eql(u8, word, "&&") or std.mem.eql(u8, word, "||") or std.mem.eql(u8, word, ";")) {
            at_start = true;
            by_runner = false;
            continue;
        }
        const name = std.mem.trimEnd(u8, word, ";");
        if (by_runner and std.mem.indexOf(u8, name, "@anthropic-ai/claude-code") != null) return true;
        if (at_start) {
            // Settings in front of the command: `FOO=1 claude`, `env FOO=1 claude`.
            const is_setting = std.mem.indexOfScalar(u8, name, '=') != null;
            if (!is_setting and !std.mem.eql(u8, name, "env") and !std.mem.eql(u8, name, "command") and !std.mem.eql(u8, name, "exec")) {
                at_start = false;
                var base = name;
                if (std.mem.lastIndexOfAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
                for ([_][]const u8{ ".exe", ".cmd", ".ps1" }) |ext| {
                    if (std.ascii.endsWithIgnoreCase(base, ext)) base = base[0 .. base.len - ext.len];
                }
                if (std.mem.eql(u8, base, "claude")) return true;
                for (runners) |r| {
                    if (std.mem.eql(u8, base, r)) by_runner = true;
                }
            }
        }
        if (name.len < word.len) {
            at_start = true;
            by_runner = false;
        }
    }
    return false;
}

/// True when the question on screen waits for the unsent message to go away.
pub fn questionWaitsForDraft(screen: anytype) bool {
    var next_buf: [row_max]u8 = undefined;
    var next: []const u8 = "";
    var y = screen.pages.rows;
    while (y > 0) {
        y -= 1;
        var buf: [row_max]u8 = undefined;
        const row = rowText(screen, y, &buf);
        // The question has the keys already.
        if (std.mem.indexOf(u8, row, "to navigate") != null) return false;
        if (std.mem.startsWith(u8, row, "Send or clear your message")) {
            // A narrow pane wraps the text onto a second row.
            var joined: [row_max * 2 + 1]u8 = undefined;
            const text = std.fmt.bufPrint(&joined, "{s} {s}", .{ row, next }) catch return false;
            return std.mem.indexOf(u8, text, "ctrl+s to stash") != null;
        }
        @memcpy(next_buf[0..row.len], row);
        next = next_buf[0..row.len];
    }
    return false;
}

/// True when Claude Code shows that it keeps a stashed message.
pub fn draftIsStashed(screen: anytype) bool {
    var y = screen.pages.rows;
    while (y > 0) {
        y -= 1;
        var buf: [row_max]u8 = undefined;
        if (std.mem.eql(u8, rowText(screen, y, &buf), "draft stashed")) return true;
    }
    return false;
}

/// The text of a row of the active area without the spaces around it. A character outside ASCII
/// reads as a space.
fn rowText(screen: anytype, y: anytype, buf: *[row_max]u8) []const u8 {
    const pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return "";
    const cells = pin.cells(.all);
    const n = @min(cells.len, buf.len);
    for (cells[0..n], buf[0..n]) |cell, *ch| {
        const cp = cell.codepoint();
        ch.* = if (cp > 0x20 and cp < 0x7f) @intCast(cp) else ' ';
    }
    return std.mem.trim(u8, buf[0..n], " ");
}
