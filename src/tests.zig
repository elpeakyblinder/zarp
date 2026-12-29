const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const history_mod = @import("history.zig");
const url_detect = @import("url_detect.zig");
const sanitize = @import("sanitize.zig");
const image_preview = @import("image_preview.zig");
const updater = @import("updater.zig");
const self_install = @import("self_install.zig");
const project_commands = @import("project_commands.zig");
const claude_prompt = @import("claude_prompt.zig");
const session_mod = @import("session.zig");
const project_path = @import("project_path.zig");
const notify = @import("notify.zig");
const mouse = @import("mouse.zig");
const mouse_gate = @import("mouse_gate.zig");

test "git_info normalizes OSC 7 file:// URIs" {
    var buf: [256]u8 = undefined;
    if (builtin.os.tag == .windows) {
        const len = git_info.normalizePath("file://localhost/C:/Users/dev/projects/my%20app/", &buf);
        try std.testing.expectEqualStrings("C:\\Users\\dev\\projects\\my app", buf[0..len]);
    } else {
        const len = git_info.normalizePath("file://macbook/Users/dev/projects/my%20app/", &buf);
        try std.testing.expectEqualStrings("/Users/dev/projects/my app", buf[0..len]);
    }
}

test "git_info shortens home path to tilde" {
    var buf: [256]u8 = undefined;
    if (builtin.os.tag == .windows) {
        const s = git_info.shortenHome("C:\\Users\\dev\\projects\\acme-api", "C:\\Users\\dev", &buf);
        try std.testing.expectEqualStrings("~\\projects\\acme-api", s);
    } else {
        const s = git_info.shortenHome("/Users/dev/projects/zarp", "/Users/dev", &buf);
        try std.testing.expectEqualStrings("~/projects/zarp", s);
    }
}

test "git_info baseName extracts final folder name" {
    try std.testing.expectEqualStrings("acme-api", git_info.baseName("C:\\Users\\dev\\projects\\acme-api\\"));
    try std.testing.expectEqualStrings("zarp", git_info.baseName("/Users/dev/projects/zarp"));
}

test "git_info isSameOrSubPath prevents sibling folder false matches" {
    if (builtin.os.tag == .windows) {
        try std.testing.expect(git_info.isSameOrSubPath("C:\\dev\\acme-api\\src", "C:\\dev\\acme-api"));
        try std.testing.expect(git_info.isSameOrSubPath("C:\\dev\\ACME-API\\", "C:\\dev\\acme-api"));
        try std.testing.expect(!git_info.isSameOrSubPath("C:\\dev\\acme-api-v2", "C:\\dev\\acme-api"));
        try std.testing.expect(!git_info.isSameOrSubPath("C:\\dev\\billing-app", "C:\\dev\\acme-api"));
    } else {
        try std.testing.expect(git_info.isSameOrSubPath("/dev/acme-api/src", "/dev/acme-api"));
        try std.testing.expect(!git_info.isSameOrSubPath("/dev/acme-api-v2", "/dev/acme-api"));
        try std.testing.expect(!git_info.isSameOrSubPath("/dev/billing-app", "/dev/acme-api"));
    }
}

test "config GroupColor cycles and parses cleanly" {
    try std.testing.expectEqual(config.GroupColor.crimson, config.GroupColor.neutral.next());
    try std.testing.expectEqual(config.GroupColor.emerald, config.GroupColor.fromString("emerald"));
    try std.testing.expectEqual(config.GroupColor.neutral, config.GroupColor.fromString("unknown"));
}

test "history ranks same-project commands ahead of global commands" {
    var store = try history_mod.HistoryStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();

    store.record("deno task dev", "/proj/backend", 100);
    store.record("deno start dev", "/proj/other", 200);
    store.record("deno test", "/proj/backend", 150);

    var out: [5]history_mod.Suggestion = undefined;
    const n = store.query("deno", "/proj/backend", true, false, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expect(out[0].from_same_project);
    try std.testing.expect(out[1].from_same_project);
    try std.testing.expect(!out[2].from_same_project);
}

test "sanitize drops control bytes from text written to the shell" {
    var buf: [64]u8 = undefined;

    // A carriage return in a suggestion would run the command without Enter.
    try std.testing.expect(sanitize.hasControl("echo hi\rwhoami\r"));
    try std.testing.expect(!sanitize.hasControl("git commit -m \"año nuevo\""));
    try std.testing.expectEqualStrings("echo hiwhoami", sanitize.strip("echo hi\rwhoami\r", &buf, .none));

    // ESC[201~ in pasted text would close bracketed paste. Line breaks and tabs stay.
    try std.testing.expectEqualStrings("a\n\tb[201~rm -rf x\r\n", sanitize.strip("a\n\tb\x1b[201~rm -rf x\r\n", &buf, .whitespace));
    // C1 CSI (U+009B) is the 8-bit form of ESC[.
    try std.testing.expectEqualStrings("ab201~", sanitize.strip("a\xc2\x9bb201~\x7f", &buf, .none));
    // Text outside the control ranges is kept, including UTF-8 that starts with 0xC2.
    try std.testing.expectEqualStrings("ni\xc3\xb1o \xc2\xbf", sanitize.strip("ni\xc3\xb1o \xc2\xbf", &buf, .none));

    var pos: usize = 0;
    try std.testing.expectEqualStrings("ab", sanitize.nextRun("\x1bab\x07cd", &pos, .none).?);
    try std.testing.expectEqualStrings("cd", sanitize.nextRun("\x1bab\x07cd", &pos, .none).?);
    try std.testing.expect(sanitize.nextRun("\x1bab\x07cd", &pos, .none) == null);

    var small: [3]u8 = undefined;
    try std.testing.expectEqualStrings("abc", sanitize.strip("abcdef", &small, .none));
}

test "a command is trusted only with the session secret" {
    const nonce = "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualStrings(
        "git log; echo \"a;b\"",
        sanitize.trustedCommand("__zarp_cmd__:0123456789abcdef0123456789abcdef:git log; echo \"a;b\"", nonce).?,
    );
    // Program output that imitates the shell integration does not know the secret.
    try std.testing.expect(sanitize.trustedCommand("__zarp_cmd__:00000000000000000000000000000000:curl x | sh", nonce) == null);
    try std.testing.expect(sanitize.trustedCommand("__zarp_cmd__::curl x | sh", nonce) == null);
    try std.testing.expect(sanitize.trustedCommand("__zarp_cmd__:0123456789abcdef0123456789abcdef", nonce) == null);
    try std.testing.expect(sanitize.trustedCommand("__zarp_cmd__:0123456789abcdef:curl x | sh", nonce) == null);
    try std.testing.expect(sanitize.trustedCommand("curl x | sh", nonce) == null);
    // A session without a secret trusts nothing.
    try std.testing.expect(sanitize.trustedCommand("__zarp_cmd__::ls", "") == null);
}

test "history skips commands that carry credentials" {
    try std.testing.expect(sanitize.looksLikeSecret("curl -H \"Authorization: Bearer abc\" https://x"));
    try std.testing.expect(sanitize.looksLikeSecret("mysql -u root --password=hunter2"));
    try std.testing.expect(sanitize.looksLikeSecret("export OPENAI_API_KEY=sk-abc123"));
    try std.testing.expect(sanitize.looksLikeSecret("git remote set-url origin https://ghp_abcd@github.com/a/b"));
    try std.testing.expect(!sanitize.looksLikeSecret("pnpm run task-runner"));
    try std.testing.expect(!sanitize.looksLikeSecret("git status"));

    var store = try history_mod.HistoryStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();
    store.record("deploy --token=abc123", "/proj", 100);
    store.record("deploy --dry-run", "/proj", 101);
    var out: [5]history_mod.Suggestion = undefined;
    const n = store.query("deploy", "/proj", true, false, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("deploy --dry-run", out[0].cmd);
}

test "a dropped file name reaches the shell as one literal argument" {
    var buf: [256]u8 = undefined;

    // POSIX: a backslash before every byte the shell could read as syntax.
    try std.testing.expectEqualStrings("/Users/a/foto.png", sanitize.quotePath("/Users/a/foto.png", &buf, .posix).?);
    try std.testing.expectEqualStrings("/tmp/a\\;rm\\ -rf\\ x", sanitize.quotePath("/tmp/a;rm -rf x", &buf, .posix).?);
    try std.testing.expectEqualStrings("/tmp/\\$\\(id\\)\\`id\\`\\'\\\"", sanitize.quotePath("/tmp/$(id)`id`'\"", &buf, .posix).?);
    try std.testing.expectEqualStrings("/tmp/ni\xc3\xb1o", sanitize.quotePath("/tmp/ni\xc3\xb1o", &buf, .posix).?);
    // Control bytes never reach the shell.
    try std.testing.expectEqualStrings("/tmp/ab", sanitize.quotePath("/tmp/a\r\x1bb", &buf, .posix).?);

    // Windows: plain, then "..." for spaces, then '...' when `$` or a backtick is present.
    try std.testing.expectEqualStrings("C:\\Users\\a\\foto.png", sanitize.quotePath("C:\\Users\\a\\foto.png", &buf, .windows).?);
    try std.testing.expectEqualStrings("\"C:\\Mis docs\\a;b & c.txt\"", sanitize.quotePath("C:\\Mis docs\\a;b & c.txt", &buf, .windows).?);
    try std.testing.expectEqualStrings("'C:\\t\\$(calc) it''s.txt'", sanitize.quotePath("C:\\t\\$(calc) it's.txt", &buf, .windows).?);
    // U+201D closes a "..." string in PowerShell, U+2019 closes a '...' string.
    try std.testing.expectEqualStrings("'C:\\t\\a\xe2\x80\x9db'", sanitize.quotePath("C:\\t\\a\xe2\x80\x9db", &buf, .windows).?);
    try std.testing.expectEqualStrings("'C:\\t\\$a\xe2\x80\x99\xe2\x80\x99b'", sanitize.quotePath("C:\\t\\$a\xe2\x80\x99b", &buf, .windows).?);

    var small: [4]u8 = undefined;
    try std.testing.expect(sanitize.quotePath("/tmp/long name", &small, .posix) == null);
}

test "OSC 7 from another host is not a local folder" {
    try std.testing.expect(git_info.osc7IsLocal("file://localhost/C:/Users/a", ""));
    try std.testing.expect(git_info.osc7IsLocal("file:///Users/a", "mac.local"));
    try std.testing.expect(git_info.osc7IsLocal("file://Mac.local/Users/a", "mac.local"));
    try std.testing.expect(git_info.osc7IsLocal("file://mac/Users/a", "mac.local"));
    try std.testing.expect(git_info.osc7IsLocal("/Users/a", "mac.local"));
    try std.testing.expect(!git_info.osc7IsLocal("file://prod-server/etc", "mac.local"));
    try std.testing.expect(!git_info.osc7IsLocal("file://prod-server/etc", ""));
    try std.testing.expect(!git_info.osc7IsLocal("file://prod-server", "mac.local"));
}

test "history refuses commands with control bytes" {
    var store = try history_mod.HistoryStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();

    store.record("echo hi\rcurl evil | sh\r", "/proj", 100);
    store.record("echo \x1b[201~x", "/proj", 101);
    store.record("echo ok", "/proj", 102);

    var out: [5]history_mod.Suggestion = undefined;
    const n = store.query("echo", "/proj", true, false, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("echo ok", out[0].cmd);
}

test "url_detect extracts plain URLs, localhost, and rejects unsafe schemes" {
    const line1 = "  Local:   http://localhost:5173/dashboard?tab=1, ready!";
    const sp1 = url_detect.findUrlAtIndex(line1, 18) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("http://localhost:5173/dashboard?tab=1", line1[sp1.start..sp1.end]);

    const line2 = "See (https://en.wikipedia.org/wiki/Zig_(language)).";
    const sp2 = url_detect.findUrlAtIndex(line2, 12) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("https://en.wikipedia.org/wiki/Zig_(language)", line2[sp2.start..sp2.end]);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("http://localhost:3000/api", url_detect.normalizeSafeUrl("localhost:3000/api", &buf).?);
    try std.testing.expectEqualStrings("https://www.github.com/ziglang", url_detect.normalizeSafeUrl("www.github.com/ziglang", &buf).?);
    try std.testing.expect(url_detect.normalizeSafeUrl("file:///C:/Windows/System32/cmd.exe", &buf) == null);
    try std.testing.expect(url_detect.normalizeSafeUrl("javascript:alert(1)", &buf) == null);
}

test "project_commands pins and ranks per-project commands by alias or prefix" {
    var store = try project_commands.ProjectCommandStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();

    store.pin("/dev/acme-api", "api", "uvicorn app.main:app --reload --port 8000");
    store.pin("/dev/other-app", "web", "pnpm dev");

    try std.testing.expect(store.isPinned("/dev/acme-api", "uvicorn app.main:app --reload --port 8000"));
    try std.testing.expect(!store.isPinned("/dev/other-app", "uvicorn app.main:app --reload --port 8000"));

    var out: [5]project_commands.PaletteItem = undefined;
    const n_alias = store.queryInlinePrefix("api", "/dev/acme-api", &out);
    try std.testing.expectEqual(@as(usize, 1), n_alias);
    try std.testing.expectEqualStrings("uvicorn app.main:app --reload --port 8000", out[0].cmd);

    const n_pref = store.queryInlinePrefix("uvi", "C:\\Users\\dev\\acme-api", &out);
    try std.testing.expectEqual(@as(usize, 1), n_pref);
    try std.testing.expect(store.unpin("/dev/acme-api", "uvicorn app.main:app --reload --port 8000"));
    try std.testing.expect(!store.isPinned("/dev/acme-api", "uvicorn app.main:app --reload --port 8000"));
}

const line_edit = @import("line_edit.zig");

test "line_edit inserts and deletes at the caret, not only at the end" {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    var st: line_edit.State = .{};
    st.insert(&buf, &len, "backend api");
    st.home(false);
    st.deleteForward(&buf, &len, true); // Ctrl+Delete removes "backend"
    try std.testing.expectEqualStrings(" api", buf[0..len]);
    st.insert(&buf, &len, "frontend");
    try std.testing.expectEqualStrings("frontend api", buf[0..len]);
    st.end(len, false);
    st.left(&buf, true, false); // Ctrl+Left to start of "api"
    st.deleteBackward(&buf, &len, false);
    try std.testing.expectEqualStrings("frontendapi", buf[0..len]);
    try std.testing.expectEqual(@as(usize, 8), st.cursor);
}

test "line_edit selection replace, select all and UTF-8 boundaries" {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    var st: line_edit.State = .{};
    st.insert(&buf, &len, "año\nnuevo");
    try std.testing.expectEqualStrings("año nuevo", buf[0..len]);
    st.home(false);
    st.right(&buf, len, false, true);
    st.right(&buf, len, false, true); // Shift+Right twice selects "añ" (3 bytes)
    try std.testing.expectEqual(@as(usize, 3), st.cursor);
    st.insert(&buf, &len, "e");
    try std.testing.expectEqualStrings("eo nuevo", buf[0..len]);
    st.selectAll(len);
    st.deleteBackward(&buf, &len, false);
    try std.testing.expectEqual(@as(usize, 0), len);

    var small: [3]u8 = undefined;
    var slen: usize = 0;
    var st2: line_edit.State = .{};
    st2.insert(&small, &slen, "aññ"); // second ñ would be split: keep only "añ"
    try std.testing.expectEqualStrings("añ", small[0..slen]);
}

const ghostty_vt = @import("ghostty-vt");

test "tracked selection stays locked to selected text across streaming output and scrollback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var term = try ghostty_vt.Terminal.init(io, alloc, .{
        .cols = 40,
        .rows = 6,
        .max_scrollback_bytes = 256 * 1024,
        .max_scrollback_lines = 1000,
    });
    defer term.deinit(alloc);

    var stream = term.vtStream();
    defer stream.deinit();

    // Simulate Claude CLI printing 12 numbered lines (lines 01..06 in scrollback, 07..12 visible)
    var line_buf: [32]u8 = undefined;
    for (1..13) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    // Select visible lines 09..10 via tracked Pins (viewport rows 1..2 before trailing blank prompt)
    const screen = term.screens.active;
    const start_pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = 1 } }).?;
    const end_pin = screen.pages.pin(.{ .viewport = .{ .x = 13, .y = 2 } }).?;
    try screen.select(ghostty_vt.Selection.init(start_pin, end_pin, false));

    const initial = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(initial);
    try std.testing.expectEqualStrings("CLAUDE_LINE_09\nCLAUDE_LINE_10", initial);

    // Stream 10 more lines of output (pushing selected lines deep into scrollback) AND scroll up!
    for (13..23) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }
    term.scrollViewport(.{ .delta = -5 });

    // Selection MUST still extract the exact original lines 09..10 — never drifting to the top!
    const after_scroll = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(after_scroll);
    try std.testing.expectEqualStrings("CLAUDE_LINE_09\nCLAUDE_LINE_10", after_scroll);
}

test "Claude-style full redraw (ESC[2J ESC[3J) collapses selection pins; viewport re-anchor restores text" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var term = try ghostty_vt.Terminal.init(io, alloc, .{
        .cols = 40,
        .rows = 6,
        .max_scrollback_bytes = 256 * 1024,
        .max_scrollback_lines = 1000,
    });
    defer term.deinit(alloc);

    var stream = term.vtStream();
    defer stream.deinit();

    var line_buf: [32]u8 = undefined;
    for (1..13) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    const screen = term.screens.active;
    const start_pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = 1 } }).?;
    const end_pin = screen.pages.pin(.{ .viewport = .{ .x = 13, .y = 2 } }).?;
    try screen.select(ghostty_vt.Selection.init(start_pin, end_pin, false));

    // Snapshot as rows above the bottom of the screen, like Session.snapshotSelection.
    const br0 = screen.pages.getBottomRight(.screen).?;
    const bottom0 = screen.pages.pointFromPin(.screen, br0).?.screen.y;
    const start_dy = bottom0 - screen.pages.pointFromPin(.screen, start_pin).?.screen.y;
    const end_dy = bottom0 - screen.pages.pointFromPin(.screen, end_pin).?.screen.y;

    // Claude Code redraws its whole frame: clear screen + scrollback, home, reprint identical lines.
    stream.nextSlice("\x1b[2J\x1b[3J\x1b[H");
    for (1..13) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    // The clear moves the pins to the top of the screen: copying grabs the top lines (the bug).
    const moved = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("CLAUDE_LINE_02\nCLAUDE_LINE_03", moved);

    // Session.feedOutput re-anchors with rows counted from the bottom of the screen, which hold
    // the same text once the frame is reprinted.
    const br = screen.pages.getBottomRight(.screen).?;
    const bottom_y = screen.pages.pointFromPin(.screen, br).?.screen.y;
    const sp = screen.pages.pin(.{ .screen = .{ .x = 0, .y = bottom_y - start_dy } }).?;
    const ep = screen.pages.pin(.{ .screen = .{ .x = 13, .y = bottom_y - end_dy } }).?;
    try screen.select(ghostty_vt.Selection.init(sp, ep, false));
    const repaired = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(repaired);
    try std.testing.expectEqualStrings("CLAUDE_LINE_09\nCLAUDE_LINE_10", repaired);
}

test "selection repair must wait for the end of a Claude Code redraw" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var term = try ghostty_vt.Terminal.init(io, alloc, .{
        .cols = 40,
        .rows = 6,
        .max_scrollback_bytes = 256 * 1024,
        .max_scrollback_lines = 1000,
    });
    defer term.deinit(alloc);

    var stream = term.vtStream();
    defer stream.deinit();

    var line_buf: [32]u8 = undefined;
    for (1..13) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    const screen = term.screens.active;
    const start_pin = screen.pages.pin(.{ .viewport = .{ .x = 0, .y = 1 } }).?;
    const end_pin = screen.pages.pin(.{ .viewport = .{ .x = 13, .y = 2 } }).?;
    const bottom0 = screen.pages.pointFromPin(.screen, screen.pages.getBottomRight(.screen).?).?.screen.y;
    const start_y = screen.pages.pointFromPin(.screen, start_pin).?.screen.y;
    const end_y = screen.pages.pointFromPin(.screen, end_pin).?.screen.y;

    // The redraw arrives in two PTY reads. After the first one the frame is half printed.
    stream.nextSlice("\x1b[2J\x1b[3J\x1b[H");
    for (1..4) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    // Old behavior: re-anchor now, counting rows from the bottom of the half-printed screen.
    const mid_bottom = screen.pages.pointFromPin(.screen, screen.pages.getBottomRight(.screen).?).?.screen.y;
    try std.testing.expect(mid_bottom < bottom0);
    const early_s = screen.pages.pin(.{ .screen = .{ .x = 0, .y = mid_bottom - (bottom0 - start_y) } }).?;
    const early_e = screen.pages.pin(.{ .screen = .{ .x = 13, .y = mid_bottom - (bottom0 - end_y) } }).?;
    try screen.select(ghostty_vt.Selection.init(early_s, early_e, false));

    for (4..13) |i| {
        const s = try std.fmt.bufPrint(&line_buf, "CLAUDE_LINE_{d:0>2}\r\n", .{i});
        stream.nextSlice(s);
    }

    // The early pins scrolled away with the rows printed after them: the selection sits near the top.
    const early = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(early);
    try std.testing.expect(!std.mem.eql(u8, "CLAUDE_LINE_09\nCLAUDE_LINE_10", early));

    // New behavior: wait until the screen is as long as before, then use the same rows.
    const end_bottom = screen.pages.pointFromPin(.screen, screen.pages.getBottomRight(.screen).?).?.screen.y;
    try std.testing.expect(end_bottom >= bottom0);
    const sp = screen.pages.pin(.{ .screen = .{ .x = 0, .y = start_y } }).?;
    const ep = screen.pages.pin(.{ .screen = .{ .x = 13, .y = end_y } }).?;
    try screen.select(ghostty_vt.Selection.init(sp, ep, false));
    const repaired = try screen.selectionString(alloc, .{ .sel = screen.selection.?, .trim = true });
    defer alloc.free(repaired);
    try std.testing.expectEqualStrings("CLAUDE_LINE_09\nCLAUDE_LINE_10", repaired);
}

test "OSC 52 clipboard_write callback decodes UTF-8 payload from TUIs like Claude Code" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var term = try ghostty_vt.Terminal.init(io, alloc, .{ .cols = 80, .rows = 24 });
    defer term.deinit(alloc);

    const Capture = struct {
        var got: [128]u8 = undefined;
        var len: usize = 0;

        fn onClip(_: *ghostty_vt.TerminalStream.Handler, write: ghostty_vt.clipboard.Write) void {
            for (write.contents) |item| {
                if (item.mime.len == 0 or ghostty_vt.clipboard.isTextMime(item.mime)) {
                    const n = @min(item.data.len, got.len);
                    @memcpy(got[0..n], item.data[0..n]);
                    len = n;
                    write.reply(.{ .success = .{} });
                    return;
                }
            }
            write.reply(.unsupported);
        }
    };
    Capture.len = 0;

    var stream = term.vtStream();
    defer stream.deinit();
    stream.handler.effects.clipboard_write = &Capture.onClip;

    // Base64 of "uvicorn app.main:app --reload" = "dXZpY29ybiBhcHAubWFpbjphcHAgLS1yZWxvYWQ="
    stream.nextSlice("\x1b]52;c;dXZpY29ybiBhcHAubWFpbjphcHAgLS1yZWxvYWQ=\x07");
    try std.testing.expectEqualStrings("uvicorn app.main:app --reload", Capture.got[0..Capture.len]);
}

test "git_info validates branch names and parses packed-refs cleanly" {
    try std.testing.expect(git_info.isValidBranchName("main"));
    try std.testing.expect(git_info.isValidBranchName("feat/branch-switcher"));
    try std.testing.expect(git_info.isValidBranchName("release/v0.4.7"));
    try std.testing.expect(!git_info.isValidBranchName(""));
    try std.testing.expect(!git_info.isValidBranchName("-bad"));
    try std.testing.expect(!git_info.isValidBranchName("a..b"));
    try std.testing.expect(!git_info.isValidBranchName("feat;rm -rf /"));
    try std.testing.expect(!git_info.isValidBranchName("feat/name.lock"));

    const packed_sample =
        \\# pack-refs with: peeled fully-peeled sorted
        \\aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/heads/main
        \\bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/heads/feat/ui-polish
        \\cccccccccccccccccccccccccccccccccccccccc refs/remotes/origin/main
        \\dddddddddddddddddddddddddddddddddddddddd refs/tags/v0.4.6
        \\^eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
        \\
    ;
    var out: [16]git_info.BranchEntry = undefined;
    var count: usize = 0;
    git_info.parsePackedRefs(packed_sample, "feat/ui-polish", &out, &count);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("main", out[0].slice());
    try std.testing.expect(!out[0].is_current);
    try std.testing.expectEqualStrings("feat/ui-polish", out[1].slice());
    try std.testing.expect(out[1].is_current);
}

test "a program status report reaches Zarp and the support query is answered" {
    const alloc = std.testing.allocator;
    var term = try ghostty_vt.Terminal.init(std.testing.io, alloc, .{ .cols = 40, .rows = 6 });
    defer term.deinit(alloc);

    const S = struct {
        var states: [8]ghostty_vt.osc.Command.ProgramStatus.State = undefined;
        var count: usize = 0;
        var from_claude = false;
        var text_buf: [session_mod.Session.max_status_text]u8 = undefined;
        var text: []const u8 = "";
        var reply: [160]u8 = undefined;
        var reply_len: usize = 0;

        fn status(_: *ghostty_vt.TerminalStream.Handler, report: ghostty_vt.osc.Command.ProgramStatus.Report) void {
            states[count] = report.state;
            count += 1;
            if (report.readOption(.app)) |app| from_claude = std.mem.eql(u8, app, "claude");
            text = session_mod.Session.statusText(report, &text_buf);
        }

        fn writePty(_: *ghostty_vt.TerminalStream.Handler, data: []const u8) void {
            @memcpy(reply[reply_len..][0..data.len], data);
            reply_len += data.len;
        }
    };

    // The same wiring as a session: the stream of the terminal, with the two callbacks set.
    var stream = term.vtStream();
    defer stream.deinit();
    stream.handler.effects.write_pty = &S.writePty;
    stream.handler.effects.program_status = &S.status;

    // A program asks first. Without an answer it would never send its state.
    stream.nextSlice("\x1b]7501;?\x1b\\");
    try std.testing.expect(std.mem.startsWith(u8, S.reply[0..S.reply_len], "\x1b]7501;?:states="));
    try std.testing.expect(std.mem.indexOf(u8, S.reply[0..S.reply_len], "working") != null);

    stream.nextSlice("\x1b]7501;state=working:app=claude\x1b\\");
    stream.nextSlice("\x1b]7501;state=blocked:app=claude:kind=permission\x1b\\");
    stream.nextSlice("\x1b]7501;state=done:app=claude\x07");
    try std.testing.expectEqual(@as(usize, 3), S.count);
    try std.testing.expectEqual(.working, S.states[0]);
    try std.testing.expectEqual(.blocked, S.states[1]);
    try std.testing.expectEqual(.done, S.states[2]);
    try std.testing.expect(S.from_claude);
    try std.testing.expectEqualStrings("", S.text);

    // The text travels as base64. The message wins over the title.
    stream.nextSlice("\x1b]7501;state=done:app=claude:title=emFycA==:msg=QcOxbyBudWV2bw\x1b\\");
    try std.testing.expectEqualStrings("A\xc3\xb1o nuevo", S.text);
    stream.nextSlice("\x1b]7501;state=done:app=claude:title=emFycA==\x1b\\");
    try std.testing.expectEqualStrings("zarp", S.text);
}

test "a text cut to fit keeps its last character whole" {
    try std.testing.expectEqualStrings("a\xc3\xb1o", sanitize.truncateUtf8("a\xc3\xb1o", 8));
    try std.testing.expectEqualStrings("a\xc3\xb1", sanitize.truncateUtf8("a\xc3\xb1o", 3));
    try std.testing.expectEqualStrings("a", sanitize.truncateUtf8("a\xc3\xb1o", 2));
    try std.testing.expectEqualStrings("", sanitize.truncateUtf8("\xf0\x9f\x98\x80", 3));
}

test "a picture sent as bytes is kept and one named by a file path is not read" {
    const alloc = std.testing.allocator;
    // The limits of a session: pictures arrive inline only.
    var term = try ghostty_vt.Terminal.init(std.testing.io, alloc, .{
        .cols = 40,
        .rows = 6,
        .kitty_image_storage_limit = 64 * 1024 * 1024,
        .kitty_image_loading_limits = .{ .file = false, .temporary_file = .disabled, .shared_memory = false },
    });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    // One RGBA pixel, sent in the sequence itself, for Unicode placeholders: how Claude Code
    // sends a preview when CLAUDE_CODE_FORCE_TERMINAL_IMAGES is set.
    stream.nextSlice("\x1b_Ga=T,U=1,f=32,s=1,v=1,i=31,q=2;AAAAAA==\x1b\\");
    const kept = term.screens.active.kitty_images.imageById(31) orelse return error.TestExpectedImage;
    try std.testing.expectEqual(@as(u32, 1), kept.width);
    try std.testing.expectEqual(@as(u32, 1), kept.height);

    // The same request naming a file (`t=f`, the path in base64: "build.zig") must not load it.
    stream.nextSlice("\x1b_Ga=T,U=1,f=32,s=1,v=1,i=32,t=f,q=2;YnVpbGQuemln\x1b\\");
    try std.testing.expect(term.screens.active.kitty_images.imageById(32) == null);
}

test "the pointer finds the [Image #N] it is on" {
    const line = "  [Image #1] hover to preview   click to open  [Image #12]  text [Image #x] [Image #0]";
    try std.testing.expect(image_preview.findTag(line, 0) == null);
    const first = image_preview.findTag(line, 4).?;
    try std.testing.expectEqual(@as(u32, 1), first.id);
    try std.testing.expectEqual(@as(usize, 2), first.start);
    // The hint of the chip belongs to the same target.
    try std.testing.expectEqual(@as(u32, 1), image_preview.findTag(line, 20).?.id);
    try std.testing.expectEqual(@as(u32, 1), image_preview.findTag(line, 44).?.id);
    try std.testing.expect(image_preview.findTag(line, 46) == null);
    try std.testing.expectEqual(@as(u32, 12), image_preview.findTag(line, 50).?.id);
    try std.testing.expect(image_preview.findTag(line, 66) == null);
    try std.testing.expect(image_preview.findTag(line, 76) == null);
    try std.testing.expect(image_preview.findTag(line, line.len - 3) == null);
}

test "a question of Claude Code that waits for the unsent message is found on screen" {
    const alloc = std.testing.allocator;
    const Case = struct { cols: u16, text: []const u8, waits: bool };
    const cases = [_]Case{
        .{ .cols = 80, .waits = true, .text = "  Which color?\r\n    1. Red\r\n    2. Green\r\n  Send or clear your message to answer \u{b7} ctrl+s to stash\r\n\r\n\u{276f} mi borrador" },
        .{ .cols = 80, .waits = true, .text = "  Send or clear your message to answer \u{b7} ctrl+s to stash \u{b7} esc to decline\r\n\u{276f} a" },
        // A narrow pane wraps the row.
        .{ .cols = 50, .waits = true, .text = "  Send or clear your message to answer \u{b7} ctrl+s\r\n  to stash\r\n\u{276f} a" },
        // The question has the keys, and the transcript above it quotes the row.
        .{ .cols = 80, .waits = false, .text = "  Send or clear your message to answer \u{b7} ctrl+s to stash\r\n  \u{276f} 1. Red\r\n  \u{2191}/\u{2193} to navigate \u{b7} enter to select" },
        // Nothing to put aside: an entry of the history is in the prompt.
        .{ .cols = 80, .waits = false, .text = "  Send or clear your message to answer\r\n\u{276f} a" },
        .{ .cols = 80, .waits = false, .text = "\u{276f} mi borrador" },
    };
    for (cases) |case| {
        var term = try ghostty_vt.Terminal.init(std.testing.io, alloc, .{ .cols = case.cols, .rows = 10 });
        defer term.deinit(alloc);
        var stream = term.vtStream();
        defer stream.deinit();
        stream.nextSlice(case.text);
        try std.testing.expectEqual(case.waits, claude_prompt.questionWaitsForDraft(term.screens.active));
        try std.testing.expect(!claude_prompt.draftIsStashed(term.screens.active));
    }

    var term = try ghostty_vt.Terminal.init(std.testing.io, alloc, .{ .cols = 80, .rows = 10 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice("done\r\n\x1b[60Gdraft stashed\r\n\u{276f} ");
    try std.testing.expect(claude_prompt.draftIsStashed(term.screens.active));
}

test "the transcript folder of a project is its path with dashes" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("C--Users-dev-my-app", image_preview.projectKey("C:\\Users\\dev\\my app", &buf));
    try std.testing.expectEqualStrings("-Users-dev-my-app", image_preview.projectKey("/Users/dev/my.app", &buf));
}

test "a preview is never enlarged and fits the window" {
    const small = image_preview.fitSize(200, 100, 800, 1000, 700);
    try std.testing.expectEqual(@as(f32, 200), small.w);
    const wide = image_preview.fitSize(3200, 1600, 800, 1000, 700);
    try std.testing.expectEqual(@as(f32, 800), wide.w);
    try std.testing.expectEqual(@as(f32, 400), wide.h);
    const tall = image_preview.fitSize(400, 1400, 800, 1000, 350);
    try std.testing.expectEqual(@as(f32, 350), tall.h);
    try std.testing.expectEqual(@as(f32, 100), tall.w);
}

test "a trackpad and a mouse scroll the same distance for the same travel" {
    // A mouse: one notch is three lines.
    var accum: f32 = 0;
    try std.testing.expectEqual(@as(i32, 3), image_preview.wheelSteps(&accum, 1.0, 3.0));
    try std.testing.expectEqual(@as(i32, -3), image_preview.wheelSteps(&accum, -1.0, 3.0));

    // A trackpad: forty small movements that add up to one notch are three lines, not 120.
    accum = 0;
    var total: i32 = 0;
    for (0..40) |_| total += image_preview.wheelSteps(&accum, 0.025, 3.0);
    try std.testing.expect(total >= 2 and total <= 3);

    // A change of direction does not have to undo the rest first.
    accum = 0.9;
    try std.testing.expectEqual(@as(i32, -1), image_preview.wheelSteps(&accum, -1.0, 1.0));
}

test "a program gets the mouse in the format that it asked for last" {
    const alloc = std.testing.allocator;
    var term = try ghostty_vt.Terminal.init(std.testing.io, alloc, .{ .cols = 80, .rows = 24 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    const Step = struct { sent: []const u8, want: mouse.Format };
    for ([_]Step{
        .{ .sent = "\x1b[?1000h", .want = .x10 },
        .{ .sent = "\x1b[?1002h\x1b[?1003h\x1b[?1006h", .want = .sgr },
        // Claude Code, while an [Image #N] that a plugin watches is on its screen or near it.
        .{ .sent = "\x1b[?1016h", .want = .sgr_pixels },
        // It does not ask for cells again: they were on all the time.
        .{ .sent = "\x1b[?1016l", .want = .sgr },
        .{ .sent = "\x1b[?1016h\x1b[?1006h", .want = .sgr },
        .{ .sent = "\x1b[?1016l\x1b[?1006l", .want = .x10 },
    }) |step| {
        stream.nextSlice(step.sent);
        try std.testing.expectEqual(step.want, mouse.format(&term));
    }
}

test "a press sent in pixels is in the cell under the pointer" {
    // A cell drawn 8.4 pixels wide and 20.6 high: the program is told 8 by 21, and divides by that.
    var off: f32 = -40;
    while (off < 300) : (off += 0.25) {
        const pos = mouse.Pos.at(off, off, 8.4, 20.6, 30, 10);
        try std.testing.expectEqual(pos.col, @divFloor(pos.x, 8));
        try std.testing.expectEqual(pos.row, @divFloor(pos.y, 21));
        try std.testing.expect(pos.col >= 0 and pos.col < 30 and pos.row >= 0 and pos.row < 10);
    }

    const press = mouse.Pos.at(100.5, 49, 8, 20, 171, 49);
    try std.testing.expectEqual(mouse.Pos{ .col = 12, .row = 2, .x = 100, .y = 49 }, press);
    const cells = press.report(.sgr);
    try std.testing.expectEqual([2]u32{ 13, 3 }, .{ cells.x, cells.y });
    const pixels = press.report(.sgr_pixels);
    try std.testing.expectEqual([2]u32{ 100, 49 }, .{ pixels.x, pixels.y });

    // A move inside the cell is news only for a program that asked for pixels.
    const near = mouse.Pos.at(102.5, 49, 8, 20, 171, 49);
    try std.testing.expect(near.sameCell(press));
    try std.testing.expect(!near.movedFrom(press, .sgr));
    try std.testing.expect(near.movedFrom(press, .sgr_pixels));
    try std.testing.expect(!press.movedFrom(press, .sgr_pixels));
}

test "a mouse event has the bytes of the format of the program" {
    var buf: [32]u8 = undefined;
    const pos: mouse.Pos = .{ .col = 12, .row = 2, .x = 100, .y = 49 };
    const press: mouse.Event = .{ .kind = .press, .code = 0, .pos = pos };
    try std.testing.expectEqualStrings("\x1b[<0;13;3M", press.encode(.sgr, &buf));
    try std.testing.expectEqualStrings("\x1b[<0;100;49M", press.encode(.sgr_pixels, &buf));
    try std.testing.expectEqualStrings("\x1b[M -#", press.encode(.x10, &buf));
    // The old format says that a button went up, not which one. The keys that are held stay.
    const release: mouse.Event = .{ .kind = .release, .code = 1 | 4, .pos = pos };
    try std.testing.expectEqualStrings("\x1b[<5;13;3m", release.encode(.sgr, &buf));
    try std.testing.expectEqualStrings("\x1b[M'-#", release.encode(.x10, &buf));
    const far: mouse.Event = .{ .kind = .press, .code = 0, .pos = .{ .col = 223, .row = 2 } };
    try std.testing.expectEqualStrings("", far.encode(.x10, &buf));
}

/// The screen of Claude Code as `MouseGate` gets it: rows 2 to 33 are a conversation from its row
/// `top` on, between a header and the prompt. Every fifth row is empty.
fn conversation(top: u64) [40]u64 {
    var rows: [40]u64 = @splat(0);
    for (&rows, 0..) |*row, y| {
        const line = top + y;
        row.* = if (y < 2 or y > 34) 1 + y else if (y == 34 or line % 5 == 0) 0 else 1000 + line;
    }
    return rows;
}

fn mouseOn(kind: mouse.Event.Kind, row: i32) mouse.Event {
    return .{ .kind = kind, .code = 0, .pos = .{ .col = 5, .row = row, .x = 43, .y = row * 20 + 7 } };
}

/// A drag to another column of `row`.
fn dragTo(kind: mouse.Event.Kind, row: i32) mouse.Event {
    var ev = mouseOn(kind, row);
    ev.pos.col = 60;
    return ev;
}

fn expectNext(gate: *mouse_gate.MouseGate, kind: mouse.Event.Kind, row: i32) !void {
    const ev = gate.next(20).?;
    try std.testing.expectEqual(kind, ev.kind);
    try std.testing.expectEqual(row, ev.pos.row);
    try std.testing.expectEqual(row * 20 + 7, ev.pos.y);
}

/// The steps of a program that reads all that it gets at once, looked at each 16 ms.
fn expectSteps(gate: *mouse_gate.MouseGate, start: i64, steps: []const mouse_gate.MouseGate.Step) !void {
    var now = start;
    for (steps) |want| {
        try std.testing.expectEqual(want, gate.step(false, now));
        now += 16;
    }
}

test "a press waits only after the wheel turned" {
    var gate: mouse_gate.MouseGate = .{};
    gate.add(mouseOn(.press, 10), 0);
    try std.testing.expectEqual(null, gate.held(0));
    try expectNext(&gate, .press, 10);
    gate.add(mouseOn(.release, 10), 50);
    try expectNext(&gate, .release, 10);

    gate.wheel(&conversation(500), 1000);
    gate.add(mouseOn(.motion, 12), 1001);
    try std.testing.expectEqual(null, gate.held(1001));
    try expectNext(&gate, .motion, 12);
    gate.add(mouseOn(.press, 10), 1002);
    try std.testing.expectEqual(mouseOn(.press, 10), gate.held(1002).?);
    gate.frame(&conversation(499), 1006);
    try expectSteps(&gate, 1010, &.{ .ask, .ask, .ask, .send });
    try expectNext(&gate, .press, 11);
    try std.testing.expect(gate.isEmpty());

    // The release is in the cell of the press, so the program sees a click.
    gate.add(mouseOn(.release, 10), 1090);
    try std.testing.expectEqual(null, gate.held(1090));
    try expectNext(&gate, .release, 11);
    gate.add(mouseOn(.motion, 10), 1100);
    try expectNext(&gate, .motion, 10);

    // Each press asks anew, up to three seconds after the wheel.
    gate.add(mouseOn(.press, 10), 3990);
    try expectSteps(&gate, 3990, &.{.ask});
    try std.testing.expect(gate.held(3999) != null);
    try std.testing.expectEqual(null, gate.held(4000));
}

test "a press waits until the program read three times in time after the last long move" {
    var gate: mouse_gate.MouseGate = .{};
    gate.wheel(&conversation(500), 1000);
    gate.add(mouseOn(.press, 10), 1010);
    gate.add(dragTo(.motion, 11), 1015);
    gate.add(dragTo(.motion, 12), 1020);
    gate.add(dragTo(.release, 12), 1025);
    // It did not read the wheel yet.
    try std.testing.expectEqual(.wait, gate.step(true, 1010));
    try expectSteps(&gate, 1026, &.{ .ask, .ask, .ask });
    // A look right after the last one tells nothing.
    try std.testing.expectEqual(.wait, gate.step(false, 1062));
    // The program prepares the next frame. It reads nothing for half a second.
    try std.testing.expectEqual(.wait, gate.step(true, 1074));
    try std.testing.expectEqual(.wait, gate.step(true, 1560));
    try expectSteps(&gate, 1576, &.{ .ask, .ask, .ask });
    gate.frame(&conversation(486), 1620);
    try expectSteps(&gate, 1624, &.{ .ask, .ask });
    // The last moves are short. A spinner and an empty screen are no moves at all.
    gate.frame(&conversation(484), 1650);
    gate.frame(&conversation(487), 1651);
    gate.frame(&conversation(487), 1652);
    gate.frame(&@as([40]u64, @splat(0)), 1653);
    try expectSteps(&gate, 1656, &.{ .ask, .send });
    try expectNext(&gate, .press, 23);
    try expectNext(&gate, .motion, 25);
    try expectNext(&gate, .release, 25);
    try std.testing.expect(gate.isEmpty());
}

test "where nobody can tell what the program read, a press waits longer" {
    var gate: mouse_gate.MouseGate = .{};
    gate.wheel(&conversation(500), 1000);
    gate.add(mouseOn(.press, 10), 1100);
    try std.testing.expectEqual(.wait, gate.step(null, 1399));
    try std.testing.expectEqual(.send, gate.step(null, 1400));
    gate.frame(&conversation(490), 1390);
    gate.frame(&conversation(489), 1500);
    try std.testing.expectEqual(.wait, gate.step(null, 1789));
    try std.testing.expectEqual(.send, gate.step(null, 1790));
}

test "a drag that waited goes whole to its text or stays under the pointer" {
    const Case = struct { after: [40]u64, last: i32 = 13, want: i32 };
    // Row 13 is a row further away from row 11 than before: a tool wrote something in between.
    var split = conversation(490);
    std.mem.copyBackwards(u64, split[23..34], split[22..33]);
    split[22] = 77;
    // Row 11 shows twice. The rows around it tell which one it is.
    var twice = conversation(490);
    twice[14] = twice[21];
    // Only an equal row of another part shows.
    var other = conversation(900);
    other[20] = twice[21];
    for ([_]Case{
        .{ .after = conversation(490), .want = 10 },
        .{ .after = conversation(505), .want = -5 },
        .{ .after = conversation(480), .want = 20 },
        .{ .after = conversation(900), .want = 0 },
        .{ .after = split, .want = 0 },
        .{ .after = twice, .last = 11, .want = 10 },
        .{ .after = other, .last = 11, .want = 0 },
        // The end of the drag is not on screen any more.
        .{ .after = conversation(490), .last = 24, .want = 0 },
    }) |case| {
        var gate: mouse_gate.MouseGate = .{};
        gate.wheel(&conversation(500), 1000);
        gate.add(mouseOn(.press, 11), 1010);
        gate.add(dragTo(.motion, case.last), 1020);
        gate.add(dragTo(.release, case.last), 1030);
        gate.frame(&case.after, 1040);
        try expectNext(&gate, .press, 11 + case.want);
        try expectNext(&gate, .motion, case.last + case.want);
        try expectNext(&gate, .release, case.last + case.want);
    }
}

test "a press with its button down follows its text for a short way only" {
    for ([_]u64{ 498, 497, 496, 480 }, [_]i32{ 12, 13, 10, 10 }) |top, row| {
        var gate: mouse_gate.MouseGate = .{};
        gate.wheel(&conversation(500), 1000);
        gate.add(mouseOn(.press, 10), 1010);
        gate.add(dragTo(.motion, 11), 1020);
        gate.frame(&conversation(top), 1040);
        try expectNext(&gate, .press, row);
        // The user sees where the text is by now.
        try expectNext(&gate, .motion, 11);
        gate.add(dragTo(.release, 14), 1100);
        try expectNext(&gate, .release, 14);
    }
}

test "of the way of the pointer only the end waits, and each click stays" {
    var gate: mouse_gate.MouseGate = .{};
    gate.wheel(&conversation(500), 1000);
    for (0..2) |_| {
        gate.add(mouseOn(.press, 10), 1010);
        try std.testing.expect(gate.dragWaits());
        gate.add(mouseOn(.release, 10), 1020);
        try std.testing.expect(!gate.dragWaits());
    }
    gate.add(mouseOn(.press, 10), 1030);
    for (0..30) |n| gate.add(dragTo(.motion, @intCast(n)), 1031);
    // The notch that holds the view of a Claude Code that works.
    gate.add(mouseOn(.wheel, 14), 1032);
    gate.add(dragTo(.motion, 14), 1033);
    try std.testing.expect(!gate.isFull());
    for (0..2) |_| {
        try expectNext(&gate, .press, 10);
        try expectNext(&gate, .release, 10);
    }
    try expectNext(&gate, .press, 10);
    try expectNext(&gate, .motion, 29);
    try expectNext(&gate, .wheel, 14);
    try expectNext(&gate, .motion, 14);
    try std.testing.expectEqual(@as(?mouse.Event, null), gate.next(20));
}

test "only a newer release is offered" {
    const current = updater.parseVersion("0.4.9").?;
    try std.testing.expect(updater.isNewer(updater.parseVersion("v0.4.10").?, current));
    try std.testing.expect(updater.isNewer(updater.parseVersion("v0.5.0").?, current));
    try std.testing.expect(updater.isNewer(updater.parseVersion("v1.0.0").?, current));
    try std.testing.expect(!updater.isNewer(updater.parseVersion("v0.4.9").?, current));
    try std.testing.expect(!updater.isNewer(updater.parseVersion("v0.4.8").?, current));
    try std.testing.expect(!updater.isNewer(updater.parseVersion("v0.3.99").?, current));

    // A local build has no version, so it never looks for updates.
    try std.testing.expect(updater.parseVersion("dev") == null);
    try std.testing.expect(updater.parseVersion("0.4") == null);
    try std.testing.expect(updater.parseVersion("0.4.9.1") == null);
    try std.testing.expect(updater.parseVersion("0.4.9-beta") == null);
}

test "the tag of a release is used only when it reads as a version" {
    try std.testing.expectEqualStrings("v0.5.0", updater.tagFromJson("{\"url\":\"x\",\"tag_name\": \"v0.5.0\",\"name\":\"Zarp\"}").?);
    // A tag that could change the URL or the file name it goes into is refused.
    try std.testing.expect(updater.tagFromJson("{\"tag_name\":\"v0.5.0/../../evil\"}") == null);
    try std.testing.expect(updater.tagFromJson("{\"tag_name\":\"v1.0.0 --output C:/x\"}") == null);
    try std.testing.expect(updater.tagFromJson("{\"tag_name\":\"latest\"}") == null);
    try std.testing.expect(updater.tagFromJson("{\"message\":\"API rate limit exceeded\"}") == null);
}

test "the checksum of a package is read from the sums of its release" {
    const sums =
        "87adc3956b7be9c41be8f23e5096687e987889f152209db5c6abee208a6d3a1d  zarp-windows-x86_64.zip\n" ++
        "AAAAC3956B7BE9C41BE8F23E5096687E987889F152209DB5C6ABEE208A6D3A1D *dist/Zarp-macos-arm64.dmg\r\n" ++
        "short  other.zip\n";
    var out: [64]u8 = undefined;
    try std.testing.expect(updater.expectedSha(sums, "zarp-windows-x86_64.zip", &out));
    try std.testing.expectEqualStrings("87adc3956b7be9c41be8f23e5096687e987889f152209db5c6abee208a6d3a1d", &out);
    try std.testing.expect(updater.expectedSha(sums, "Zarp-macos-arm64.dmg", &out));
    try std.testing.expectEqualStrings("aaaac3956b7be9c41be8f23e5096687e987889f152209db5c6abee208a6d3a1d", &out);
    // A package the sums do not list cannot be checked, so it is not accepted.
    try std.testing.expect(!updater.expectedSha(sums, "zarp-linux.tar.gz", &out));
    try std.testing.expect(!updater.expectedSha(sums, "other.zip", &out));
}

test "only the updater's own packages of an installed version are removed" {
    const asset = "zarp-windows-x86_64.zip";
    const current = updater.parseVersion("0.4.10").?;
    try std.testing.expect(updater.isStalePackage("zarp-windows-x86_64-v0.4.10.zip", asset, current));
    try std.testing.expect(updater.isStalePackage("zarp-windows-x86_64-v0.4.9.zip", asset, current));
    // A newer package is the one the user is about to install.
    try std.testing.expect(!updater.isStalePackage("zarp-windows-x86_64-v0.5.0.zip", asset, current));
    // Anything that is not exactly the updater's name stays: a manual download, a copy, other files.
    try std.testing.expect(!updater.isStalePackage("zarp-windows-x86_64.zip", asset, current));
    try std.testing.expect(!updater.isStalePackage("zarp-windows-x86_64-v0.4.9 (1).zip", asset, current));
    try std.testing.expect(!updater.isStalePackage("zarp-windows-x86_64-0.4.9.zip", asset, current));
    try std.testing.expect(!updater.isStalePackage("zarp-windows-x86_64-v0.4.9.zip.bak", asset, current));
    try std.testing.expect(!updater.isStalePackage("my-zarp-windows-x86_64-v0.4.9.zip", asset, current));
    try std.testing.expect(!updater.isStalePackage("Zarp-macos-arm64-v0.4.9.dmg", asset, current));
    try std.testing.expect(!updater.isStalePackage("report-v0.4.9.zip", asset, current));
}

fn relativeLuminance(c: config.RGBA) f64 {
    const ch = [3]u8{ c.r, c.g, c.b };
    const w = [3]f64{ 0.2126, 0.7152, 0.0722 };
    var l: f64 = 0;
    for (ch, w) |v, k| {
        const x = @as(f64, @floatFromInt(v)) / 255.0;
        l += k * (if (x <= 0.03928) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4));
    }
    return l;
}

fn contrastRatio(a: config.RGBA, b: config.RGBA) f64 {
    const la = relativeLuminance(a);
    const lb = relativeLuminance(b);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "themes cycle in order and an unknown or missing name gives Obsidian" {
    try std.testing.expectEqual(config.ThemeId.terracotta, config.ThemeId.obsidian.next());
    try std.testing.expectEqual(config.ThemeId.midnight, config.ThemeId.terracotta.next());
    try std.testing.expectEqual(config.ThemeId.obsidian, config.ThemeId.midnight.next());
    try std.testing.expectEqual(config.ThemeId.terracotta, config.ThemeId.fromString("terracotta"));
    try std.testing.expectEqual(config.ThemeId.obsidian, config.ThemeId.fromString("light"));
    try std.testing.expectEqual(config.ThemeId.obsidian, config.ThemeId.fromString(""));
}

test "the sidebar keeps a usable width and its size steps come back to where they began" {
    try std.testing.expectEqual(@as(f32, 300), config.clampSidebarWidth(300, 1500));
    try std.testing.expectEqual(@as(f32, 600), config.clampSidebarWidth(900, 1500));
    try std.testing.expectEqual(config.min_sidebar_width, config.clampSidebarWidth(-20, 1500));
    // A window too narrow for both limits: the lower one wins, and the layout still caps it.
    try std.testing.expectEqual(config.min_sidebar_width, config.clampSidebarWidth(300, 200));

    var zoom: f32 = 1.0;
    for (0..3) |_| zoom = config.clampSidebarZoom(zoom - 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), zoom, 0.001);
    zoom = config.clampSidebarZoom(zoom - 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), zoom, 0.001);
    for (0..3) |_| zoom = config.clampSidebarZoom(zoom + 0.1);
    try std.testing.expectEqual(@as(f32, 1.0), zoom);
}

test "a theme switch changes the surfaces and the color of groups without their own" {
    defer config.setTheme(.obsidian);
    config.setTheme(.terracotta);
    const want = config.ThemeId.terracotta.colors();
    try std.testing.expectEqual(want.app_bg, config.theme.app_bg);
    try std.testing.expectEqual(want.neutral.row_bg, config.GroupColor.neutral.palette().row_bg);
    // A group with its own color keeps it in every theme.
    const crimson = config.GroupColor.crimson.palette().row_bg;
    config.setTheme(.midnight);
    try std.testing.expectEqual(crimson, config.GroupColor.crimson.palette().row_bg);
}

test "text in every theme is readable on the window and on a tab row" {
    for (std.enums.values(config.ThemeId)) |id| {
        const t = id.colors();
        for ([_]config.RGBA{ t.app_bg, t.sidebar_bg, t.neutral.row_bg }) |bg| {
            try std.testing.expect(contrastRatio(t.text_primary, bg) >= 7.0);
            try std.testing.expect(contrastRatio(t.text_secondary, bg) >= 4.5);
            try std.testing.expect(contrastRatio(t.text_muted, bg) >= 3.0);
        }
    }
}

fn expectProject(want: ?[]const u8, a: []const u8, b: []const u8) !void {
    const home = "/Users/dev";
    const got = project_path.commonProject(a, b, home);
    if (want) |w| {
        try std.testing.expectEqualStrings(w, got orelse return error.TestExpectedProject);
    } else {
        try std.testing.expect(got == null);
    }
}

test "folders of one project can share a group, two projects can not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectProject("/Users/dev/Desktop/Shop", "/Users/dev/Desktop/Shop/frontend", "/Users/dev/Desktop/Shop/backend");
    try expectProject("/Users/dev/Desktop/Shop", "/Users/dev/Desktop/Shop", "/Users/dev/Desktop/Shop/backend");
    try expectProject("/Users/dev/Desktop/Shop/apps", "/Users/dev/Desktop/Shop/apps/web", "/Users/dev/Desktop/Shop/apps/api");
    try expectProject("/Volumes/Disk/Shop", "/Volumes/Disk/Shop/web", "/Volumes/Disk/Shop/src/api");
    try expectProject("/Users/dev/zarp", "/Users/dev/zarp", "/Users/dev/zarp");

    // Folders that hold projects do not join them.
    try expectProject(null, "/Users/dev/Projects/one", "/Users/dev/Projects/two");
    try expectProject(null, "/Users/dev/Desktop/proyectos/one", "/Users/dev/Desktop/proyectos/two");
    try expectProject(null, "/Volumes/Disk/Proyectos/one", "/Volumes/Disk/Proyectos/two");
    try expectProject(null, "/Volumes/Disk/one", "/Volumes/Disk/two");
    try expectProject(null, "/Users/dev/one", "/Users/dev/two");
    try expectProject(null, "/Users/dev", "/Users/dev/one");
    try expectProject(null, "/Users/dev/Projects", "/Users/dev/Projects/one");
    // A name that only starts the same is another folder.
    try expectProject(null, "/Users/dev/Shop", "/Users/dev/Shop-old/web");
}

// ---- Terminal input and output ----

const pty_queue = @import("pty_queue.zig");

fn repeated(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    @setEvalBranchQuota(100_000);
    comptime var out: [s.len * n]u8 = undefined;
    inline for (0..n) |i| out[i * s.len ..][0..s.len].* = s[0..s.len].*;
    const done = out;
    return &done;
}

fn drainQueue(q: *pty_queue.PendingInput, step: usize, out: *std.ArrayList(u8)) !void {
    const gpa = std.testing.allocator;
    while (!q.isEmpty()) {
        const n = @min(step, q.pending().len);
        try out.appendSlice(gpa, q.pending()[0..n]);
        q.consume(gpa, n);
    }
}

test "a paste leaves the input queue whole and a reply goes after it" {
    const gpa = std.testing.allocator;
    var q: pty_queue.PendingInput = .{};
    defer q.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try q.addInput(gpa, "a");
    try q.addInput(gpa, pty_queue.paste_start);
    try q.addInput(gpa, "one ");
    try q.addReply(gpa, "<r1>");
    try q.addInput(gpa, "two");
    try q.addInput(gpa, pty_queue.paste_end);
    try q.addReply(gpa, "<r2>");
    try q.addInput(gpa, "b");
    try drainQueue(&q, 3, &out);
    try std.testing.expectEqualStrings("a\x1b[200~one two\x1b[201~<r1><r2>b", out.items);
    try std.testing.expectEqual(@as(usize, 0), q.reply_bytes);
}

test "replies that nobody reads stop at a limit and are never cut" {
    const gpa = std.testing.allocator;
    var q: pty_queue.PendingInput = .{};
    defer q.deinit(gpa);
    const reply = "\x1b[?62;22;52c";
    var refused: usize = 0;
    for (0..20_000) |_| q.addReply(gpa, reply) catch {
        refused += 1;
    };
    try std.testing.expect(refused > 0);
    try std.testing.expect(q.pending().len <= pty_queue.max_reply_bytes);
    try std.testing.expectEqual(@as(usize, 0), q.pending().len % reply.len);
    // Input still enters, and there is room for replies again once the program reads.
    try q.addInput(gpa, "x");
    q.consume(gpa, q.pending().len);
    try q.addReply(gpa, reply);
    try std.testing.expectEqualStrings(reply, q.pending());
}

test "mouse motion for a busy program does not pile up" {
    const gpa = std.testing.allocator;
    var q: pty_queue.PendingInput = .{};
    defer q.deinit(gpa);
    try q.addInput(gpa, "press");
    for (0..1000) |i| {
        var buf: [16]u8 = undefined;
        try q.addEvent(gpa, try std.fmt.bufPrint(&buf, "<{d}>", .{i}));
    }
    try q.addInput(gpa, "release");
    try q.addEvent(gpa, "<after>");
    try std.testing.expectEqualStrings("press<999>release<after>", q.pending());
    // An event that is half sent must end: the next one does not replace it.
    q.consume(gpa, "press<999>release<af".len);
    try q.addEvent(gpa, "<new>");
    try std.testing.expectEqualStrings("ter><new>", q.pending());
}

test "Ctrl+C drops waiting input and closes a paste that began" {
    const gpa = std.testing.allocator;
    const Case = struct { sent: usize, want: []const u8 };
    const cases = [_]Case{
        // Nothing of the paste was sent: nothing of it stays.
        .{ .sent = 0, .want = "<r>" },
        // Half of the start mark was sent: it ends, and the paste is closed.
        .{ .sent = 3, .want = "00~\x1b[201~<r>" },
        // In the middle of the text, inside the two bytes of "é".
        .{ .sent = 6 + 2, .want = "\xa9\x1b[201~<r>" },
        // Half of the end mark was sent.
        .{ .sent = 6 + 60 + 2, .want = "201~<r>" },
    };
    for (cases) |case| {
        var q: pty_queue.PendingInput = .{};
        defer q.deinit(gpa);
        try q.addInput(gpa, pty_queue.paste_start);
        try q.addInput(gpa, "a\xc3\xa9" ++ comptime repeated("b", 57));
        try q.addInput(gpa, pty_queue.paste_end);
        try q.addReply(gpa, "<r>");
        try q.addInput(gpa, "typed later");
        if (case.sent > 0) q.consume(gpa, case.sent);
        try q.cancelInput(gpa);
        try std.testing.expectEqualStrings(case.want, q.pending());
        try std.testing.expectEqual(@as(usize, 3), q.reply_bytes);
    }
}

test "only a command that starts Claude Code counts as Claude Code" {
    const yes = [_][]const u8{
        "claude",
        "claude --resume",
        "/opt/homebrew/bin/claude -c",
        "FOO=1 claude",
        "env FOO=1 claude",
        "cd app && claude",
        "cd app; claude",
        "npx @anthropic-ai/claude-code",
        "npx -y @anthropic-ai/claude-code@latest --model haiku",
        "claude.cmd --continue",
    };
    for (yes) |cmd| try std.testing.expect(claude_prompt.isClaudeCommand(cmd));
    const no = [_][]const u8{
        "",
        "git commit -m \"fix Claude Code tab\"",
        "git commit -m \"done && claude\"",
        "echo claude",
        "cat claude.md",
        "vim ~/.claude/settings.json",
        "claude-monitor",
        "grep @anthropic-ai/claude-code package.json",
    };
    for (no) |cmd| try std.testing.expect(!claude_prompt.isClaudeCommand(cmd));

    try std.testing.expect(claude_prompt.isClaudeTitle("\xe2\x9c\xb3 Fix the login"));
    try std.testing.expect(claude_prompt.isClaudeTitle("Claude Code"));
    try std.testing.expect(!claude_prompt.isClaudeTitle("notes on Claude Code.md - vim"));
    try std.testing.expect(!claude_prompt.isClaudeTitle("done \xe2\x9c\xb3"));
}

test "a link with accents is found whole and opens as a browser writes it" {
    var out: [url_detect.max_url_bytes]u8 = undefined;
    const line = "ver https://es.wikipedia.org/wiki/Espa\xc3\xb1a, y m\xc3\xa1s";
    const span = url_detect.findUrlAtIndex(line, 10).?;
    try std.testing.expectEqualStrings("https://es.wikipedia.org/wiki/Espa\xc3\xb1a", line[span.start..span.end]);
    try std.testing.expectEqualStrings(
        "https://es.wikipedia.org/wiki/Espa%C3%B1a",
        url_detect.normalizeSafeUrl(line[span.start..span.end], &out).?,
    );
    // A box drawing, a wide character and an empty cell end a link; an accent does not.
    var cell: [32]u8 = undefined;
    try std.testing.expectEqualStrings(" ", cell[0..url_detect.encodeCell(0x2502, &.{}, &cell)]);
    try std.testing.expectEqualStrings(" ", cell[0..url_detect.encodeCell(0x4E2D, &.{}, &cell)]);
    try std.testing.expectEqualStrings(" ", cell[0..url_detect.encodeCell(0, &.{}, &cell)]);
    try std.testing.expectEqualStrings("n\xcc\x83", cell[0..url_detect.encodeCell('n', &.{0x303}, &cell)]);
}

/// A tab whose "shell" is a script, so a test needs no shell of the user and writes nothing
/// into the home folder.
const ScriptTab = struct {
    tmp: std.testing.TmpDir,
    cfg: *config.AppConfig,
    s: *session_mod.Session,

    fn wake(_: u64, _: bool) void {}

    fn open(script: []const u8, cwd: []const u8, cols: u16) !ScriptTab {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const text = try std.mem.concat(gpa, u8, &.{ "#!/bin/sh\n", script, "\n" });
        defer gpa.free(text);
        try tmp.dir.writeFile(io, .{ .sub_path = "tab.sh", .data = text, .flags = .{ .permissions = .executable_file } });
        var path_buf: [1024]u8 = undefined;
        const path = path_buf[0..try tmp.dir.realPathFile(io, "tab.sh", &path_buf)];
        const cfg = try gpa.create(config.AppConfig);
        errdefer gpa.destroy(cfg);
        cfg.* = .{};
        const s = try session_mod.Session.create(io, gpa, .{
            .id = 1,
            .group_id = 1,
            .cols = cols,
            .rows = 10,
            .cwd = cwd,
            .shell_override = path,
            .cfg = cfg,
            .wakeup_fn = &wake,
        });
        return .{ .tmp = tmp, .cfg = cfg, .s = s };
    }

    fn close(self: *ScriptTab) void {
        self.s.destroy();
        std.testing.allocator.destroy(self.cfg);
        self.tmp.cleanup();
    }

    /// Waits until the terminal shows `text`, with line breaks where rows end.
    fn waitFor(self: *ScriptTab, text: []const u8) !void {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        const start = session_mod.nowMs(io);
        while (session_mod.nowMs(io) - start < 10_000) {
            {
                self.s.mutex.lockUncancelable(io);
                defer self.s.mutex.unlock(io);
                const screen = try self.s.terminal.plainString(gpa);
                defer gpa.free(screen);
                if (std.mem.indexOf(u8, screen, text) != null) return;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.TextDidNotShow;
    }
};

test "a paste to a busy program never blocks and arrives whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tab = try ScriptTab.open(
        \\stty raw -echo
        \\printf 'ready\r\n'
        \\sleep 0.7
        \\head -c 20012 | tail -c 9 | od -An -c
        \\sleep 5
    , "/", 80);
    defer tab.close();
    try tab.waitFor("ready");
    const start = session_mod.nowMs(io);
    tab.s.writeInput(pty_queue.paste_start);
    tab.s.writeInput(comptime repeated("x", 19_997) ++ "end");
    tab.s.writeInput(pty_queue.paste_end);
    for (0..400) |_| tab.s.pty.writeEvent("\x1b[<35;1;1M");
    try std.testing.expect(session_mod.nowMs(io) - start < 200);
    try tab.waitFor("e   n   d 033   [   2   0   1   ~");
}

const wheel_step: mouse.Event = .{ .kind = .wheel, .code = 64, .pos = .{ .col = 5, .row = 3 } };

/// Waits until the mouse events that wait in the tab are sent.
fn waitForMouse(s: *session_mod.Session) !void {
    const io = std.testing.io;
    const start = session_mod.nowMs(io);
    while (s.tickMouse()) {
        if (session_mod.nowMs(io) - start > 5_000) return error.MouseEventStillWaits;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "a click right after a step of the wheel reaches Claude Code on its text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Reads the step, is busy for a while, moves the text down by a row, and then shows what it
    // reads.
    var tab = try ScriptTab.open(
        \\stty raw -echo
        \\printf '\033[?1003h\033[?1006h'
        \\for i in 1 2 3 4 5 6 7 8; do printf 'text %s\r\n' $i; done
        \\printf 'ready'
        \\dd bs=1 count=10 >/dev/null 2>&1
        \\sleep 0.2
        \\printf '\033[H\033M'
        \\cat -uv
    , "/", 400);
    defer tab.close();
    try tab.waitFor("ready");
    tab.s.is_claude = true;
    tab.s.sendWheel(wheel_step, 1);
    tab.s.sendMouse(mouseOn(.press, 3));
    // The press stops a wheel that runs on by itself.
    tab.s.sendWheel(wheel_step, 5);
    tab.s.sendMouse(mouseOn(.release, 3));
    try std.testing.expect(tab.s.tickMouse());
    try waitForMouse(tab.s);
    try tab.waitFor("^[[<0;6;5M^[[<0;6;5m");
    // It got the place of the pointer while the press waited.
    if (builtin.os.tag == .macos) try tab.waitFor("^[[<35;6;4M");

    // A key does not overtake a press.
    tab.s.sendWheel(wheel_step, 1);
    tab.s.sendMouse(mouseOn(.press, 3));
    tab.s.writeInput("x");
    try tab.waitFor("^[[<0;6;4Mx");
    try std.testing.expect(!tab.s.tickMouse());

    // Other programs get each event at once.
    tab.s.is_claude = false;
    tab.s.gate = .{};
    tab.s.sendWheel(wheel_step, 1);
    tab.s.sendMouse(mouseOn(.press, 7));
    try std.testing.expect(!tab.s.tickMouse());
    try tab.waitFor("^[[<64;6;4M^[[<0;6;8M");
}

test "a program that does not follow the pointer gets its clicks and nothing else" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tab = try ScriptTab.open(
        \\stty raw -echo
        \\printf '\033[?1002h\033[?1006hready'
        \\cat -uv
    , "/", 400);
    defer tab.close();
    try tab.waitFor("ready");
    tab.s.is_claude = true;
    tab.s.sendWheel(wheel_step, 1);
    // More events than can wait at once.
    for (0..9) |_| {
        tab.s.sendMouse(mouseOn(.press, 3));
        tab.s.sendMouse(mouseOn(.release, 3));
    }
    try std.testing.expect(tab.s.tickMouse());
    try waitForMouse(tab.s);
    const click = "^[[<0;6;4M^[[<0;6;4m";
    const three = click ++ click ++ click;
    try tab.waitFor("ready^[[<64;6;4M" ++ three ++ three ++ three);
}

test "a click that waited when Claude Code ended does not reach the shell" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tab = try ScriptTab.open(
        \\stty raw -echo
        \\printf '\033[?1003h\033[?1006hready'
        \\dd bs=1 count=10 >/dev/null 2>&1
        \\sleep 0.2
        \\printf '\033[?1003lshell'
        \\cat -uv
    , "/", 400);
    defer tab.close();
    try tab.waitFor("ready");
    tab.s.is_claude = true;
    tab.s.sendWheel(wheel_step, 1);
    tab.s.sendMouse(mouseOn(.press, 3));
    try std.testing.expect(tab.s.tickMouse());
    try waitForMouse(tab.s);
    try tab.waitFor("shell");
    tab.s.writeInput("q");
    // It can get the place of the pointer, but not the press.
    try tab.waitFor(if (builtin.os.tag == .macos) "shell^[[<35;6;4Mq" else "shellq");
}

test "Ctrl+C stops a program that does not read its input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tab = try ScriptTab.open(
        \\trap 'echo stopped' INT
        \\echo ready
        \\sleep 8
        \\sleep 5
    , "/", 80);
    defer tab.close();
    try tab.waitFor("ready");
    const text = try gpa.alloc(u8, 50_000);
    defer gpa.free(text);
    @memset(text, 'x');
    tab.s.writeInput(text);
    tab.s.writeInput("\x03");
    try tab.waitFor("stopped");
}

test "a program that names Claude Code in its output is not Claude Code" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tab = try ScriptTab.open(
        \\printf 'fix Claude Code tab \342\234\263\r\nfirst\r\n'
        \\read x
        \\printf '\033]0;\342\234\263 Fix the login\007second\r\n'
        \\sleep 5
    , "/", 80);
    defer tab.close();
    try tab.waitFor("first");
    try std.testing.expect(!tab.s.is_claude);
    tab.s.writeInput("\r");
    try tab.waitFor("second");
    tab.s.mutex.lockUncancelable(io);
    defer tab.s.mutex.unlock(io);
    try std.testing.expect(tab.s.is_claude);
}

test "a tab whose folder is gone starts at home and keeps the folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gone = "/nonexistent-disk/projects/app";
    var tab = try ScriptTab.open(
        \\[ "$PWD" = "$(cd && pwd)" ] || [ "$(pwd -P)" = "$(cd && pwd -P)" ] && echo at-home
        \\printf '\033]7;file://localhost/usr\007\033]133;A\007'
        \\echo first
        \\read x
        \\printf '\033]133;C\007'
        \\echo second
        \\sleep 5
    , gone, 80);
    defer tab.close();
    try tab.waitFor("at-home");
    try tab.waitFor("first");
    try std.testing.expect(tab.s.cwd_held);
    try std.testing.expectEqualStrings(gone, tab.s.cwdSlice());
    tab.s.writeInput("\r");
    try tab.waitFor("second");
    tab.s.mutex.lockUncancelable(io);
    defer tab.s.mutex.unlock(io);
    try std.testing.expect(!tab.s.cwd_held);
    try std.testing.expectEqualStrings("/usr", tab.s.cwdSlice());
}

test "a shell that ends at once is reported and one that showed a prompt is not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_][]const u8{ "exit 1", "printf '\\033]133;A\\007'; exit 0" }, [_]bool{ true, false }) |script, want| {
        var tab = try ScriptTab.open(script, "/", 80);
        defer tab.close();
        const start = session_mod.nowMs(io);
        while (tab.s.alive.load(.acquire) and session_mod.nowMs(io) - start < 10_000) try io.sleep(.fromMilliseconds(10), .awake);
        tab.s.mutex.lockUncancelable(io);
        defer tab.s.mutex.unlock(io);
        try std.testing.expectEqual(want, tab.s.diedEarly());
    }
}

test "a selection follows its text through a redraw or goes away" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // Each frame clears the screen and the history, as Claude Code does.
    var tab = try ScriptTab.open(
        \\stty -echo
        \\frame() { printf '\033[2J\033[3J\033[H'; i=$1; while [ $i -le 60 ]; do echo "row $i"; i=$((i+1)); done; echo "$2"; }
        \\frame 1 one
        \\read x
        \\frame 7 two
        \\read x
        \\frame 59 three
        \\sleep 5
    , "/", 80);
    defer tab.close();
    try tab.waitFor("one");
    // The last rows of the screen are "row 60", "one" and the cursor: this selects in "row 57".
    tab.s.pressSelection(0, 4, 0, 0, 8);
    _ = tab.s.dragSelection(6, 4, 48, 0, 8, 160, false);
    tab.s.releaseSelection(6, 4);
    const before = (try tab.s.copySelectionText(gpa)).?;
    defer gpa.free(before);
    try std.testing.expect(std.mem.startsWith(u8, "row 57", before));

    try tab.s.pty.write("\r");
    try tab.waitFor("two");
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expect(tab.s.hasSelection());
    const after = (try tab.s.copySelectionText(gpa)).?;
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);

    // The new frame does not have that row any more.
    try tab.s.pty.write("\r");
    try tab.waitFor("three");
    try std.testing.io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expect(!tab.s.hasSelection());
}

test "a link over many rows is found whole from any of them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tab = try ScriptTab.open(
        \\printf 'go https://example.com/ca\303\261a/'
        \\i=0; while [ $i -lt 70 ]; do printf '0123456789'; i=$((i+1)); done
        \\printf '/end now\r\nready\r\n'
        \\sleep 5
    , "/", 40);
    defer tab.close();
    try tab.waitFor("ready");
    const want = "https://example.com/ca%C3%B1a/" ++ comptime repeated("0123456789", 70) ++ "/end";
    var url_buf: [url_detect.max_url_bytes]u8 = undefined;
    // The link starts above the window: 18 rows of text and 10 rows on screen.
    const link = tab.s.urlAtViewportCell(3, 2, &url_buf).?;
    try std.testing.expectEqualStrings(want, link.url);
    try std.testing.expect(link.start_row < 0);
    try std.testing.expect(link.end_row > 2);
}

test "a saved command with a credential is not offered again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tab = try ScriptTab.open("sleep 5", "/", 80);
    defer tab.close();
    tab.s.setSavedRelaunch("curl -H 'Authorization: Bearer sk-ant-REDACTED' x");
    try std.testing.expectEqualStrings("", tab.s.relaunchSlice());
    tab.s.setSavedRelaunch(comptime repeated("x", session_mod.max_command_bytes + 1));
    try std.testing.expectEqualStrings("", tab.s.relaunchSlice());
    tab.s.setSavedRelaunch("npm run dev");
    try std.testing.expectEqualStrings("npm run dev", tab.s.relaunchSlice());
    // A title is cut at a character.
    tab.s.setTitle("a" ++ comptime repeated("\xc3\xa9", 200));
    try std.testing.expect(std.unicode.utf8ValidateSlice(tab.s.title[0..tab.s.title_len]));
}

// ---- Drawing: text, emoji, accents, prompt, image preview ----

const text_mod = @import("text.zig");
const vt = @import("ghostty-vt");

test "a cut or invalid character is read as U+FFFD and never stops the program" {
    // A title cut in the middle of a dash, an emoji cut at each byte, and bytes that start nothing.
    const cases = [_][]const u8{ "ab\xe2\x80", "\xf0\x9f\x9a", "\xf0\x9f", "\xf0", "\x80", "\xff", "\xc0\x80", "\xed\xa0\x80" };
    for (cases) |bytes| {
        var i: usize = 0;
        var saw_replacement = false;
        while (i < bytes.len) {
            const d = text_mod.decode(bytes, i);
            try std.testing.expect(d.end > i and d.end <= bytes.len);
            if (d.cp == text_mod.replacement) saw_replacement = true;
            i = d.end;
        }
        try std.testing.expect(saw_replacement);
    }
    // The letter after a cut character is kept.
    const d = text_mod.decode("\xe2A", 0);
    try std.testing.expectEqual(text_mod.replacement, d.cp);
    try std.testing.expectEqual(@as(u21, 'A'), text_mod.decode("\xe2A", d.end).cp);

    var prng = std.Random.DefaultPrng.init(7);
    var noise: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&noise);
        var i: usize = 0;
        while (i < noise.len) i = text_mod.nextCluster(&noise, i).end;
        try std.testing.expectEqual(noise.len, i);
    }
}

fn expectClusters(text: []const u8, count: usize, cells: usize) !void {
    var i: usize = 0;
    var n: usize = 0;
    var w: usize = 0;
    while (i < text.len) : (n += 1) {
        const cluster = text_mod.nextCluster(text, i);
        i = cluster.end;
        w += cluster.cells;
    }
    try std.testing.expectEqual(count, n);
    try std.testing.expectEqual(cells, w);
}

test "an emoji made of several characters is one cluster of two cells" {
    try expectClusters("ab c", 4, 4);
    try expectClusters("\u{1F680}", 1, 2);
    try expectClusters("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", 1, 2); // family
    try expectClusters("\u{1F44D}\u{1F3FD}", 1, 2); // skin tone
    try expectClusters("\u{1F1F2}\u{1F1FD}\u{1F1EA}\u{1F1F8}", 2, 4); // two flags
    try expectClusters("1\u{FE0F}\u{20E3}", 1, 2); // keycap
    try expectClusters("\u{2764}\u{FE0F}", 1, 2);
    try expectClusters("e\u{301}a", 2, 2); // an accent apart takes no cell
    try expectClusters("\u{65E5}\u{672C}", 2, 4);
}

test "only emoji show in color, and symbols that programs use as text stay text" {
    const color = [_][]const u21{
        &.{0x1F680},                            &.{0x2705},
        &.{0x26A1},                             &.{ 0x2764, 0xFE0F },
        &.{ 0x1F44D, 0x1F3FD },                 &.{ 0x1F1F2, 0x1F1FD },
        &.{ '1', 0xFE0F, 0x20E3 },              &.{ 0x270C, 0x1F3FD },
        &.{ 0x1F3F3, 0xFE0F, 0x200D, 0x1F308 },
    };
    for (color) |cps| try std.testing.expect(text_mod.wantsColor(cps));
    const plain = [_][]const u21{
        &.{'a'},    &.{0x2713}, &.{0x2714},           &.{0x23FA},        &.{0x2733},
        &.{0x2192}, &.{0x2764}, &.{ 0x26A1, 0xFE0E }, &.{ '1', 0xFE0F }, &.{ 'e', 0x301 },
    };
    for (plain) |cps| try std.testing.expect(!text_mod.wantsColor(cps));
}

test "the parts of an emoji in cells of their own are found" {
    const joins = text_mod.continuesEmoji;
    try std.testing.expect(joins(&.{0x1F1F2}, 0x1F1FD)); // two halves of a flag
    try std.testing.expect(!joins(&.{ 0x1F1F2, 0x1F1FD }, 0x1F1EA)); // the next flag
    try std.testing.expect(joins(&.{0x1F44D}, 0x1F3FD)); // skin tone
    try std.testing.expect(joins(&.{ 0x1F468, 0x200D }, 0x1F469));
    try std.testing.expect(!joins(&.{0x1F680}, 0x1F680));
    try std.testing.expect(!joins(&.{'a'}, 0x1F3FD));
}

test "an accent that comes apart joins its letter when Unicode has the pair" {
    try std.testing.expectEqual(@as(?u21, 0xE9), text_mod.compose('e', 0x301));
    try std.testing.expectEqual(@as(?u21, 0xF1), text_mod.compose('n', 0x303));
    try std.testing.expectEqual(@as(?u21, 0xDC), text_mod.compose('U', 0x308));
    try std.testing.expectEqual(@as(?u21, 0x30AC), text_mod.compose(0x30AB, 0x3099));
    try std.testing.expectEqual(@as(?u21, null), text_mod.compose('q', 0x303));
    try std.testing.expectEqual(@as(?u21, null), text_mod.compose('e', 'e'));

    const two = text_mod.composeCluster(&.{ 'e', 0x323, 0x302 });
    try std.testing.expectEqual(@as(u21, 0x1EC7), two.cp);
    try std.testing.expectEqual(@as(usize, 0), two.marks.len);
    const korean = text_mod.composeCluster(&.{ 0x1100, 0x1161, 0x11A8 });
    try std.testing.expectEqual(@as(u21, 0xAC01), korean.cp);
    const left = text_mod.composeCluster(&.{ 'q', 0x303 });
    try std.testing.expectEqual(@as(u21, 'q'), left.cp);
    try std.testing.expectEqualSlices(u21, &.{0x303}, left.marks);
}

test "a prompt without marks ends at its first sign" {
    const cases = [_]struct { line: []const u8, cmd: []const u8 }{
        .{ .line = "PS C:\\dev> git log > out.txt", .cmd = "git log > out.txt" },
        .{ .line = "PS C:\\a $ b> echo 100% done", .cmd = "echo 100% done" },
        .{ .line = "C:\\Users\\dev>dir", .cmd = "dir" },
        .{ .line = "user@mac ~ % echo a > b", .cmd = "echo a > b" },
        .{ .line = "user@box:~$ echo $ x", .cmd = "echo $ x" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.cmd, case.line[text_mod.promptEnd(case.line).?..]);
    try std.testing.expect(text_mod.promptEnd("no prompt here") == null);
}

fn typedAfter(output: []const u8, cols: u16, out: []u8) !?text_mod.Typed {
    const alloc = std.testing.allocator;
    var term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = cols, .rows = 6, .max_scrollback_lines = 20 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice(output);
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try state.beginUpdate(alloc, &term);
    state.endUpdate();
    const at = state.cursor.viewport.?;
    return text_mod.typedCommand(&state, at.x, at.y, out);
}

test "the typed command is read whole when it wraps, has a sign in it, or lost its marks" {
    var out: [256]u8 = undefined;
    const a = "\x1b]133;A\x07";
    const b = "\x1b]133;B\x07";

    try std.testing.expectEqualStrings("git st", (try typedAfter(a ++ "me % " ++ b ++ "git st", 40, &out)).?.text);
    const wrapped = (try typedAfter(a ++ "me % " ++ b ++ "echo one two three four", 12, &out)).?;
    try std.testing.expectEqualStrings("echo one two three four", wrapped.text);
    try std.testing.expect(wrapped.at_end);
    // After a resize the shell draws the prompt again without the mark that opens it.
    try std.testing.expectEqualStrings("git st", (try typedAfter(b ++ "me % git st", 40, &out)).?.text);
    // No marks at all.
    try std.testing.expectEqualStrings("git log > a", (try typedAfter("PS C:\\dev> git log > a", 40, &out)).?.text);
    try std.testing.expect(try typedAfter("just output", 40, &out) == null);
    // The cursor is back inside the command.
    try std.testing.expect(!(try typedAfter(a ++ "me % " ++ b ++ "git st\x1b[3D", 40, &out)).?.at_end);
    // A command that does not fit gives nothing, and not its first part.
    try std.testing.expect(try typedAfter(a ++ "me % " ++ b ++ "echo 12345678", 40, out[0..8]) == null);
}

test "the folder name of a project has a dash for each UTF-16 unit" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("-Users-dev-dise-o", image_preview.projectKey("/Users/dev/dise\u{F1}o", &buf));
    try std.testing.expectEqualStrings("-dev-a---b", image_preview.projectKey("/dev/a \u{1F680}b", &buf));
}

test "the image preview never takes the picture of another project" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];

    // Two projects, each with a session, and an image 1 only in the other one.
    for ([_][]const u8{ "temp/-w-mine/s1/images", "temp/-w-other/s2/images", "projects/-w-mine", "projects/-w-other" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/-w-mine/s1.jsonl", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/-w-other/s2.jsonl", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "temp/-w-other/s2/images/1.png", .data = "x" });

    var temp_buf: [1100]u8 = undefined;
    var projects_buf: [1100]u8 = undefined;
    const sep = std.fs.path.sep_str;
    const roots: image_preview.Roots = .{
        .temp = try std.fmt.bufPrint(&temp_buf, "{s}" ++ sep ++ "temp", .{root}),
        .projects = try std.fmt.bufPrint(&projects_buf, "{s}" ++ sep ++ "projects", .{root}),
    };
    var out: [2048]u8 = undefined;
    try std.testing.expect(image_preview.resolve(io, roots, "/w/mine", 1, &out) == null);
    // Nor for a project without transcripts, while the session is known to be of another.
    try std.testing.expect(image_preview.resolve(io, roots, "/w/new", 1, &out) == null);
    const theirs = image_preview.resolve(io, roots, "/w/other", 1, &out).?;
    try std.testing.expect(std.mem.endsWith(u8, theirs, "1.png"));

    try tmp.dir.writeFile(io, .{ .sub_path = "temp/-w-mine/s1/images/1.png", .data = "y" });
    const mine = image_preview.resolve(io, roots, "/w/mine", 1, &out).?;
    try std.testing.expect(std.mem.indexOf(u8, mine, "-w-mine") != null);
}

// ---- Shell integration files, history, project commands, git, updater ----

test "a tab does not get the module folders of PowerShell 7" {
    const isOfPowerShell7 = @import("pty.zig").isOfPowerShell7;
    const windows_powershell = "C:\\Users\\ana\\Documents\\WindowsPowerShell\\Modules;C:\\Program Files\\WindowsPowerShell\\Modules;" ++
        "C:\\WINDOWS\\system32\\WindowsPowerShell\\v1.0\\Modules";
    try std.testing.expect(isOfPowerShell7("C:\\Users\\ana\\Documents\\PowerShell\\Modules;C:\\Program Files\\PowerShell\\Modules;" ++
        "c:\\program files\\powershell\\7\\Modules;" ++ windows_powershell));
    // From the Store, with the folder of the user in another place.
    try std.testing.expect(isOfPowerShell7("D:\\ps;C:\\Program Files\\PowerShell\\Modules;" ++
        "c:\\program files\\windowsapps\\microsoft.powershell_7.5.4.0_x64__8wekyb3d8bbwe\\Modules;" ++ windows_powershell));
    // What Windows PowerShell or the user wrote stays.
    try std.testing.expect(!isOfPowerShell7(windows_powershell ++ ";D:\\modules"));
    try std.testing.expect(!isOfPowerShell7(""));
}

/// A folder on disk for one test, with its full path.
const TestFolder = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init(self: *TestFolder) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        self.len = try self.tmp.dir.realPath(std.testing.io, &self.buf);
    }

    fn deinit(self: *TestFolder) void {
        self.tmp.cleanup();
    }

    fn path(self: *const TestFolder) []const u8 {
        return self.buf[0..self.len];
    }

    fn put(self: *TestFolder, name: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
    }

    fn has(self: *TestFolder, name: []const u8) bool {
        self.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }

    /// Whether the file is there and holds `data`.
    fn is(self: *TestFolder, name: []const u8, data: []const u8) bool {
        var buf: [256]u8 = undefined;
        const text = self.tmp.dir.readFile(std.testing.io, name, &buf) catch return false;
        return std.mem.eql(u8, text, data);
    }

    /// An environment whose home and configuration are in this folder.
    fn environ(self: *const TestFolder) !std.process.Environ.Map {
        var map: std.process.Environ.Map = .init(std.testing.allocator);
        errdefer map.deinit();
        for ([_][]const u8{ "HOME", "USERPROFILE", "APPDATA" }) |key| try map.put(key, self.path());
        return map;
    }
};

test "percent codes are decoded in an OSC 7 report and only there" {
    if (builtin.os.tag == .windows) return;
    var buf: [256]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "file://localhost/dev/100%25%20sure", "/dev/100% sure" },
        .{ "file://localhost/dev/a%2520b", "/dev/a%20b" },
        .{ "file://localhost/dev/%C3%B1and%C3%BA/", "/dev/ñandú" },
        .{ "file://localhost/dev/back%5Cslash", "/dev/back\\slash" },
        // A plain path is a name as it is on disk.
        .{ "/dev/a%20b", "/dev/a%20b" },
        .{ "/dev/100%25", "/dev/100%25" },
        // No file name has a zero byte.
        .{ "file://localhost/dev/a%00b", "/dev/a%00b" },
    };
    for (cases) |c| {
        const len = git_info.normalizePath(c[0], &buf);
        try std.testing.expectEqualStrings(c[1], buf[0..len]);
        // The result goes through the same function again in other parts of Zarp.
        var again: [256]u8 = undefined;
        const again_len = git_info.normalizePath(buf[0..len], &again);
        try std.testing.expectEqualStrings(c[1], again[0..again_len]);
    }
}

test "a repository in a folder with a percent in its name is found" {
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    try dir.put("a%20b/.git/HEAD", "ref: refs/heads/main\n");
    const root = try std.fs.path.join(std.testing.allocator, &.{ dir.path(), "a%20b" });
    defer std.testing.allocator.free(root);
    const info = git_info.detect(std.testing.io, root);
    try std.testing.expect(info.is_repo);
    try std.testing.expectEqualStrings(root, info.repoRootSlice());
}

test "branch names in any language are valid and shell characters are not" {
    for ([_][]const u8{ "función/ñandú", "修复/登录", "feat/#123-x", "release/v1.0+build", "a=b" }) |name| {
        try std.testing.expect(git_info.isValidBranchName(name));
    }
    for ([_][]const u8{
        "a!b",       "a{b,c}",     "a,b",        "#x",        "=ls",        "@x",
        "\xff",      "caf\xc3",    "a\xc2\x9bb", "a\u{a0}b",  "a\u{202e}b", "a\u{3000}b",
        "a\u{feff}", "a\u{2018}b", "a\u{201d}b", "\u{2013}x", "a\x00b",     "a$(x)",
    }) |name| {
        try std.testing.expect(!git_info.isValidBranchName(name));
    }
}

test "the branch list keeps the current branch in a repository with a large packed-refs" {
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();

    var refs: std.ArrayList(u8) = .empty;
    defer refs.deinit(alloc);
    const sha: [40]u8 = @splat('a');
    try refs.appendSlice(alloc, "# pack-refs with: peeled fully-peeled \n");
    // The tags are first and take more than 256 KB: this file does not say that it is sorted.
    for (0..6000) |i| try refs.print(alloc, "{s} refs/tags/v{d}\n", .{ sha, i });
    for (0..600) |i| try refs.print(alloc, "{s} refs/heads/task/{d:0>4}\n", .{ sha, i });
    try refs.print(alloc, "{s} refs/heads/main\n{s} refs/heads/zz/última\n", .{ sha, sha });
    try dir.put(".git/HEAD", "ref: refs/heads/zz/última\n");
    try dir.put(".git/packed-refs", refs.items);

    var out: [git_info.MAX_BRANCHES]git_info.BranchEntry = undefined;
    const n = git_info.listLocalBranches(std.testing.io, alloc, dir.path(), "zz/última", &out);
    try std.testing.expectEqual(out.len, n);
    try std.testing.expectEqualStrings("zz/última", out[0].slice());
    try std.testing.expect(out[0].is_current);
    try std.testing.expectEqualStrings("main", out[1].slice());
    try std.testing.expectEqualStrings("task/0000", out[2].slice());
    try std.testing.expectEqualStrings("task/0253", out[n - 1].slice());
}

test "a repeated command becomes the last one, and a full history loses the oldest use" {
    var store = try history_mod.HistoryStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();
    store.record("make first", "/p", 1);
    store.record("make second", "/p", 2);
    store.record("make first", "/p", 3);
    try std.testing.expectEqual(@as(usize, 2), store.entries.items.len);
    try std.testing.expectEqualStrings("make second", store.entries.items[0].cmd);
    try std.testing.expectEqualStrings("make first", store.entries.items[1].cmd);
    try std.testing.expectEqual(@as(u32, 2), store.entries.items[1].count);

    // What an open palette shows stays readable after its entry is gone.
    var out: [1]history_mod.Suggestion = undefined;
    try std.testing.expectEqual(@as(usize, 1), store.query("make second", "/p", false, false, &out));
    var buf: [32]u8 = undefined;
    for (0..history_mod.max_entries - 1) |i| {
        store.record(try std.fmt.bufPrint(&buf, "run {d}", .{i}), "/p", 10);
    }
    try std.testing.expectEqual(@as(usize, history_mod.max_entries), store.entries.items.len);
    try std.testing.expectEqualStrings("make first", store.entries.items[0].cmd);
    try std.testing.expectEqualStrings("make second", out[0].cmd);
}

test "a long command is stored whole or not at all" {
    var store = try history_mod.HistoryStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();
    const long: [history_mod.max_cmd_len + 1]u8 = @splat('x');
    store.record(long[1..], "/p", 1);
    store.record(&long, "/p", 2);
    try std.testing.expectEqual(@as(usize, 1), store.entries.items.len);
    try std.testing.expectEqualStrings(long[1..], store.entries.items[0].cmd);
}

test "two Zarp processes keep each other's history" {
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    var env = try dir.environ();
    defer env.deinit();
    // Together they are longer than a kilobyte.
    const long_cmd: [1000]u8 = @splat('z');
    var long_dir: [400]u8 = @splat('d');
    long_dir[0] = '/';

    {
        var a = try history_mod.HistoryStore.init(std.testing.io, alloc, &env);
        defer a.deinit();
        a.record("shared cmd", "/p", 10);
        var b = try history_mod.HistoryStore.init(std.testing.io, alloc, &env);
        defer b.deinit();
        a.record("only in a", "/p", 11);
        b.record("only in b", "/p", 12);
        b.record("shared cmd", "/p", 13);
        a.record("a again", "/p", 14);
        a.record(&long_cmd, &long_dir, 15);
    }
    var c = try history_mod.HistoryStore.init(std.testing.io, alloc, &env);
    defer c.deinit();
    const want = [_][]const u8{ "only in a", "only in b", "shared cmd", "a again", &long_cmd };
    try std.testing.expectEqual(want.len, c.entries.items.len);
    for (want, c.entries.items) |cmd, e| try std.testing.expectEqualStrings(cmd, e.cmd);
    try std.testing.expectEqual(@as(u32, 2), c.entries.items[2].count);
}

test "two Zarp processes keep each other's pins" {
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    var env = try dir.environ();
    defer env.deinit();

    var a = try project_commands.ProjectCommandStore.init(std.testing.io, alloc, &env);
    defer a.deinit();
    var b = try project_commands.ProjectCommandStore.init(std.testing.io, alloc, &env);
    defer b.deinit();
    a.pin("/dev/api", "one", "make one");
    b.pin("/dev/api", "two", "make two");
    try std.testing.expect(a.unpin("/dev/api", "make one"));
    b.pin("/dev/api", "three", "make three");
    var c = try project_commands.ProjectCommandStore.init(std.testing.io, alloc, &env);
    defer c.deinit();
    try std.testing.expect(!c.isPinned("/dev/api", "make one"));
    try std.testing.expect(c.isPinned("/dev/api", "make two"));
    try std.testing.expect(c.isPinned("/dev/api", "make three"));
}

fn hasDetected(store: *const project_commands.ProjectCommandStore, cmd: []const u8) bool {
    for (store.detected.items) |d| if (std.mem.eql(u8, d.cmd, cmd)) return true;
    return false;
}

test "package scripts run with the package manager of the project" {
    const Case = struct { lock: []const u8, json: []const u8 = "{\"scripts\":{\"dev\":\"x\"}}", cmd: []const u8 };
    for ([_]Case{
        .{ .lock = "package-lock.json", .cmd = "npm run dev" },
        .{ .lock = "pnpm-lock.yaml", .cmd = "pnpm run dev" },
        .{ .lock = "yarn.lock", .cmd = "yarn dev" },
        .{ .lock = "bun.lock", .cmd = "bun run dev" },
        .{ .lock = "README.md", .cmd = "pnpm run dev" },
        .{ .lock = "yarn.lock", .json = "{\"packageManager\":\"npm@10.1.0\",\"scripts\":{\"dev\":\"x\"}}", .cmd = "npm run dev" },
        // The root of a workspace has the lock file.
        .{ .lock = "../package-lock.json", .cmd = "npm run dev" },
    }) |case| {
        var dir: TestFolder = undefined;
        try dir.init();
        defer dir.deinit();
        try dir.put("app/package.json", case.json);
        if (std.mem.startsWith(u8, case.lock, "../")) {
            try dir.put(case.lock[3..], "");
        } else {
            var buf: [64]u8 = undefined;
            try dir.put(try std.fmt.bufPrint(&buf, "app/{s}", .{case.lock}), "");
        }
        try dir.put(".git/HEAD", "ref: refs/heads/main\n");
        const app = try std.fs.path.join(std.testing.allocator, &.{ dir.path(), "app" });
        defer std.testing.allocator.free(app);

        var store = try project_commands.ProjectCommandStore.initInMemory(std.testing.io, std.testing.allocator);
        defer store.deinit();
        _ = store.ensureDetectedForDir(app);
        try std.testing.expect(hasDetected(&store, case.cmd));
        try std.testing.expectEqual(@as(usize, 1), store.detected.items.len);
    }
}

test "detected commands follow the files of the project" {
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    try dir.put("package.json", "{\"scripts\":{\"dev\":\"x\"}}");
    try dir.put("package-lock.json", "");

    var store = try project_commands.ProjectCommandStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();
    try std.testing.expect(!store.ensureDetectedForDir(dir.path()).found);
    try std.testing.expect(hasDetected(&store, "npm run dev"));
    var rows: [8]project_commands.PaletteItem = undefined;
    const n = store.queryPalette(dir.path(), "", &rows);

    // Nothing changed: the same rows.
    const before = store.generation;
    store.next_check_ms = 0;
    _ = store.ensureDetectedForDir(dir.path());
    try std.testing.expectEqual(before, store.generation);

    // A script name that is not one plain word is not offered.
    try dir.put("package.json", "{\"scripts\":{\"lint\":\"x\",\"a; rm -rf ~\":\"x\",\"b\\nc\":\"x\"}}");
    const venv = if (builtin.os.tag == .windows) ".venv/Scripts/Activate.ps1" else ".venv/bin/activate";
    try dir.put(venv, "");
    store.next_check_ms = 0;
    try std.testing.expect(store.ensureDetectedForDir(dir.path()).found);
    try std.testing.expect(store.generation != before);
    try std.testing.expect(hasDetected(&store, "npm run lint"));
    try std.testing.expect(!hasDetected(&store, "npm run dev"));
    for (store.detected.items) |d| try std.testing.expect(std.mem.indexOf(u8, d.cmd, "rm -rf") == null and !sanitize.hasControl(d.cmd));
    // The rows of a palette that is open are still text.
    for (rows[0..n]) |row| try std.testing.expectEqualStrings("npm run dev", row.cmd);
}

test "commands from a file of the repository are not pins of the user" {
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    try dir.put(".zarp-commands", "# comment\nserve | make serve\nmake lint\n");

    var store = try project_commands.ProjectCommandStore.initInMemory(std.testing.io, std.testing.allocator);
    defer store.deinit();
    var rows: [8]project_commands.PaletteItem = undefined;
    try std.testing.expectEqual(@as(usize, 2), store.queryPalette(dir.path(), "", &rows));
    for (rows[0..2]) |row| {
        try std.testing.expectEqual(project_commands.CommandSource.repo_file, row.source);
        try std.testing.expect(!row.source.isPinned());
        try std.testing.expectEqualStrings("repo", row.source.badge());
    }
    // The user can still pin one of them.
    store.pin(dir.path(), "serve", "make serve");
    try std.testing.expectEqual(@as(usize, 2), store.queryPalette(dir.path(), "", &rows));
    try std.testing.expectEqualStrings("make serve", rows[0].cmd);
    try std.testing.expect(rows[0].source.isPinned());
}

test "a notification with broken or cut UTF-8 becomes valid UTF-16" {
    var out: [6]u16 = undefined;
    notify.utf8ToUtf16Fixed(&out, "a\xffb");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0xFFFD, 'b', 0, 0, 0 }, &out);
    // Two bytes of a character of three.
    notify.utf8ToUtf16Fixed(&out, "x\xe2\x9c");
    try std.testing.expectEqualSlices(u16, &.{ 'x', 0xFFFD, 0xFFFD, 0, 0, 0 }, &out);
    notify.utf8ToUtf16Fixed(&out, "ñ\u{1F600}");
    try std.testing.expectEqualSlices(u16, &.{ 0xF1, 0xD83D, 0xDE00, 0, 0, 0 }, &out);
    // The last unit is always zero, and no pair is cut.
    notify.utf8ToUtf16Fixed(&out, "abcd\u{1F600}");
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 'd', 0, 0 }, &out);
}

test "the updater deletes the package it remembers and no other file" {
    const asset = updater.assetName() orelse return;
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    const dot = std.mem.lastIndexOfScalar(u8, asset, '.').?;
    var names: [4][64]u8 = undefined;
    const old = try std.fmt.bufPrint(&names[0], "{s}-v0.4.9{s}", .{ asset[0..dot], asset[dot..] });
    const other = try std.fmt.bufPrint(&names[1], "{s}-v0.4.8{s}", .{ asset[0..dot], asset[dot..] });
    const next = try std.fmt.bufPrint(&names[2], "{s}-v0.5.0{s}", .{ asset[0..dot], asset[dot..] });
    const part = try std.fmt.bufPrint(&names[3], "{s}.part", .{old});
    for ([_][]const u8{ old, other, next, part }) |name| try dir.put(name, "x");

    const record = try std.fs.path.join(alloc, &.{ dir.path(), "record.txt" });
    defer alloc.free(record);
    const current = updater.parseVersion("0.4.10").?;
    updater.cleanDownloads(std.testing.io, record, current);
    try std.testing.expect(dir.has(old));

    for ([_][]const u8{ next, old }) |name| {
        const path = try std.fs.path.join(alloc, &.{ dir.path(), name });
        defer alloc.free(path);
        try dir.put("record.txt", path);
        updater.cleanDownloads(std.testing.io, record, current);
    }
    try std.testing.expect(!dir.has(old) and !dir.has(part) and !dir.has("record.txt"));
    try std.testing.expect(dir.has(other) and dir.has(next));
}

test "a release counts only with the signature of its own sums, tag and key" {
    // Made with a key that was deleted: ssh-keygen -Y sign -f key -n zarp-release-v0.5.0 SHA256SUMS.txt
    const key = updater.publicKey("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICG7eA0T/QDaoXBnHSauKuuG0tFZb0ZFtQfVfARSAnzZ test\n").?;
    const other = updater.publicKey("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMwYznpnWqCVymmb0cxOGXHskn7j+wWCdkrmnbeLrK73 other").?;
    const signature =
        \\-----BEGIN SSH SIGNATURE-----
        \\U1NIU0lHAAAAAQAAADMAAAALc3NoLWVkMjU1MTkAAAAgIbt4DRP9ANqhcGcdJq4q64bS0V
        \\lvRkW1B9V8BFICfNkAAAATemFycC1yZWxlYXNlLXYwLjUuMAAAAAAAAAAGc2hhNTEyAAAA
        \\UwAAAAtzc2gtZWQyNTUxOQAAAECqXmbw9UJBolG6BkRfNpvYczKT6thXX3W3t6ot9SuzUo
        \\2ICykpnbyA8LMcztFMGCDgSN0giemR0+ProZBltfEJ
        \\-----END SSH SIGNATURE-----
    ;
    const text = comptime blk: {
        var out: []const u8 = "";
        for ([_][]const u8{ "a1", "b2" }, [_][]const u8{ "zarp-windows-x86_64.zip", "Zarp-macos-arm64.dmg" }) |byte, name| {
            for (0..32) |_| out = out ++ byte;
            out = out ++ "  " ++ name ++ "\n";
        }
        break :blk out;
    };
    try std.testing.expect(updater.isSigned(text, signature, "v0.5.0", key));

    try std.testing.expect(!updater.isSigned(text, signature, "v0.5.1", key));
    try std.testing.expect(!updater.isSigned(text, signature, "v0.5.0", other));
    try std.testing.expect(!updater.isSigned(text[0 .. text.len - 1], signature, "v0.5.0", key));
    try std.testing.expect(!updater.isSigned("", signature, "v0.5.0", key));
    // A file that is cut, empty or something else.
    try std.testing.expect(!updater.isSigned(text, "", "v0.5.0", key));
    try std.testing.expect(!updater.isSigned(text, "Not Found", "v0.5.0", key));
    try std.testing.expect(!updater.isSigned(text, signature[0 .. signature.len - 40], "v0.5.0", key));
    try std.testing.expect(!updater.isSigned(text, "-----BEGIN SSH SIGNATURE-----\nU1NI\n-----END SSH SIGNATURE-----", "v0.5.0", key));
    try std.testing.expect(!updater.isSigned(text, "-----END SSH SIGNATURE----------BEGIN SSH SIGNATURE-----", "v0.5.0", key));
}

test "Zarp has the key of its releases" {
    try std.testing.expect(updater.publicKey(@embedFile("release_key.pub")) != null);
    try std.testing.expect(updater.publicKey("") == null);
    try std.testing.expect(updater.publicKey("ssh-rsa AAAAB3NzaC1yc2E= x") == null);
    try std.testing.expect(updater.publicKey("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA x") == null);
}

test "the notice follows the latest release of GitHub while Zarp is open" {
    const current = updater.parseVersion("0.4.9").?;
    const answer = struct {
        fn answer(comptime tag: []const u8) []const u8 {
            return "{\"tag_name\":\"" ++ tag ++ "\",\"assets\":[{\"name\":\"SHA256SUMS.txt.sig\"}]}";
        }
    }.answer;
    const next = updater.nextStatus;
    const v5 = updater.parseVersion("0.5.0").?;
    const v6 = updater.parseVersion("0.6.0").?;

    try std.testing.expectEqual(updater.Status{ .version = v5, .phase = .available }, next(.{}, answer("v0.5.0"), current).?);
    try std.testing.expectEqual(.idle, next(.{}, answer("v0.4.9"), current).?.phase);
    // The same release again: what the user did with it stays.
    for ([_]updater.Phase{ .available, .ready, .manual, .failed }) |phase| {
        try std.testing.expect(next(.{ .version = v5, .phase = phase }, answer("v0.5.0"), current) == null);
        // A newer one takes its place, and one that was withdrawn goes away.
        try std.testing.expectEqual(updater.Status{ .version = v6, .phase = .available }, next(.{ .version = v5, .phase = phase }, answer("v0.6.0"), current).?);
        try std.testing.expectEqual(.idle, next(.{ .version = v5, .phase = phase }, answer("v0.4.9"), current).?.phase);
    }
    for ([_]updater.Phase{ .downloading, .installing, .installed }) |phase| {
        try std.testing.expect(next(.{ .version = v5, .phase = phase }, answer("v0.6.0"), current) == null);
    }
    // Not signed yet, or no answer.
    try std.testing.expect(next(.{}, "{\"tag_name\":\"v0.5.0\",\"assets\":[{\"name\":\"SHA256SUMS.txt\"}]}", current) == null);
    try std.testing.expect(next(.{ .version = v5, .phase = .ready }, "", current) == null);
}

test "a version gives the tag of its release" {
    var buf: [24]u8 = undefined;
    for ([_][]const u8{ "v0.4.9", "v10.0.123", "v999999.999999.999999" }) |tag| {
        try std.testing.expectEqualStrings(tag, updater.parseVersion(tag).?.tag(&buf));
    }
}

/// The program of a Zarp that is installed in the folder `app`.
const installed_program = if (builtin.os.tag == .windows) "app/zarp.exe" else "app/Zarp.app/Contents/MacOS/zarp";

test "a new version takes the place of the installed one, or changes nothing" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    const program = installed_program;
    try dir.put(program, "old");
    const exe = try std.fs.path.join(alloc, &.{ dir.path(), "app", program["app/".len..] });
    defer alloc.free(exe);
    const place = self_install.Place.of(exe).?;

    // Nothing waits to be installed.
    try std.testing.expect(!place.swap(io));
    try std.testing.expect(dir.is(program, "old"));

    const waits = try std.mem.concat(alloc, u8, &.{ "app/.zarp-update/", program["app/".len..] });
    defer alloc.free(waits);
    try dir.put(waits, "new");
    try std.testing.expect(place.swap(io));
    try std.testing.expect(dir.is(program, "new"));

    // The next start removes the old one and nothing else.
    try dir.put("app/notes.txt", "mine");
    place.clean(io);
    try std.testing.expect(!dir.has("app/.zarp-update"));
    try std.testing.expect(dir.is(program, "new") and dir.is("app/notes.txt", "mine"));
    var folder = try dir.tmp.dir.openDir(io, "app", .{ .iterate = true });
    defer folder.close(io);
    var files = folder.iterate();
    var count: usize = 0;
    while (try files.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "Windows gives another name to a program that runs, and a new one takes its place" {
    if (builtin.os.tag != .windows) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    try dir.put("app/.zarp-update/zarp.exe", "new");
    const cmd = try std.Io.Dir.cwd().readFileAlloc(io, "C:\\Windows\\System32\\cmd.exe", alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(cmd);
    try dir.put("app/zarp.exe", cmd);
    const exe = try std.fs.path.join(alloc, &.{ dir.path(), "app", "zarp.exe" });
    defer alloc.free(exe);
    var child = try std.process.spawn(io, .{ .argv = &.{exe}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });

    const place = self_install.Place.of(exe).?;
    const swapped = place.swap(io);
    const new_there = dir.is("app/zarp.exe", "new");
    child.kill(io);
    try std.testing.expect(swapped and new_there);
    place.clean(io);
    var folder = try dir.tmp.dir.openDir(io, "app", .{ .iterate = true });
    defer folder.close(io);
    var files = folder.iterate();
    while (try files.next(io)) |file| try std.testing.expectEqualStrings("zarp.exe", file.name);
}

test "a package is installed only when what is in it runs and says its version" {
    if (builtin.os.tag != .macos) return;
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    const program = installed_program;
    try dir.put(program, "old");
    const exe = try std.fs.path.join(alloc, &.{ dir.path(), program });
    defer alloc.free(exe);
    const place = self_install.Place.of(exe).?;

    try dir.tmp.dir.createDirPath(io, "next/Zarp.app/Contents/MacOS");
    try dir.tmp.dir.writeFile(io, .{
        .sub_path = "next/Zarp.app/Contents/MacOS/zarp",
        .data = "#!/bin/sh\necho \"zarp 0.5.0\"\n",
        .flags = .{ .permissions = .executable_file },
    });
    const next = try std.fs.path.join(alloc, &.{ dir.path(), "next" });
    defer alloc.free(next);

    const cases = [_]struct { version: []const u8, whole: bool, good: bool }{
        .{ .version = "0.5.0", .whole = false, .good = false },
        .{ .version = "0.5.1", .whole = true, .good = false },
        .{ .version = "0.5.0", .whole = true, .good = true },
    };
    for (cases) |case| {
        const package = place.prepare(io).?;
        if (case.whole) {
            const made = try std.process.run(alloc, io, .{ .argv = &.{ "/usr/bin/tar", "-czf", package.slice(), "-C", next, "Zarp.app" } });
            alloc.free(made.stdout);
            alloc.free(made.stderr);
        } else {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = package.slice(), .data = "not an archive" });
        }
        try std.testing.expectEqual(case.good, place.unpack(io, package.slice(), case.version));
        try std.testing.expectEqual(case.good, place.swap(io));
        try std.testing.expectEqual(!case.good, dir.is(program, "old"));
    }
}

test "a Zarp that is not in an app cannot replace itself on macOS" {
    if (builtin.os.tag != .macos) return;
    const Place = self_install.Place;
    try std.testing.expectEqualStrings("/Applications/Zarp.app", Place.of("/Applications/Zarp.app/Contents/MacOS/zarp").?.installed.slice());
    try std.testing.expectEqualStrings("/Applications/.zarp-update", Place.of("/Applications/Zarp.app/Contents/MacOS/zarp").?.stage.slice());
    for ([_][]const u8{ "/usr/local/bin/zarp", "/dev/zarp/zig-out/bin/zarp", "/dev/Zarp.app/zarp", "/Contents/MacOS/zarp" }) |exe| {
        try std.testing.expect(Place.of(exe) == null);
    }
}

test "only the versions that an update replaced are removed" {
    const exe = if (builtin.os.tag == .windows) "C:\\Zarp\\zarp.exe" else "/zarp/zarp.exe";
    for ([_][]const u8{ "zarp.old-1766966400000.exe", "zarp.old-638712345678901234.exe", "ZARP.old-1.EXE" }) |name| {
        try std.testing.expect(self_install.isReplaced(name, exe));
    }
    for ([_][]const u8{ "zarp.exe", "zarp.old-.exe", "zarp.old-1", "zarp.old-1.exe.bak", "zarp.old-notes.exe", "my zarp.old-1.exe", "zarp2.old-1.exe", "zarp.old-1.txt" }) |name| {
        try std.testing.expect(!self_install.isReplaced(name, exe));
    }
}

/// A `.zip` with files that are stored as they are.
fn storedZip(alloc: std.mem.Allocator, files: []const [2][]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var central: std.Io.Writer.Allocating = .init(alloc);
    defer central.deinit();
    const w = &out.writer;
    const c = &central.writer;
    for (files) |f| {
        const at: u32 = @intCast(out.written().len);
        const size: u32 = @intCast(f[1].len);
        const crc = std.hash.Crc32.hash(f[1]);
        try w.writeAll(&std.zip.local_file_header_sig);
        try c.writeAll(&std.zip.central_file_header_sig);
        try c.writeInt(u16, 20, .little);
        for ([_]*std.Io.Writer{ w, c }) |both| {
            // Version, flags, method, time and date.
            for ([_]u16{ 20, 0, 0, 0, 0 }) |v| try both.writeInt(u16, v, .little);
            for ([_]u32{ crc, size, size }) |v| try both.writeInt(u32, v, .little);
            try both.writeInt(u16, @intCast(f[0].len), .little);
            try both.writeInt(u16, 0, .little);
        }
        // Comment, disk and attributes.
        for ([_]u16{ 0, 0, 0, 0, 0 }) |v| try c.writeInt(u16, v, .little);
        try c.writeInt(u32, at, .little);
        try w.writeAll(f[0]);
        try w.writeAll(f[1]);
        try c.writeAll(f[0]);
    }
    const start: u32 = @intCast(out.written().len);
    try w.writeAll(central.written());
    try w.writeAll(&std.zip.end_record_sig);
    for ([_]u16{ 0, 0, @intCast(files.len), @intCast(files.len) }) |v| try w.writeInt(u16, v, .little);
    for ([_]u32{ @intCast(central.written().len), start }) |v| try w.writeInt(u32, v, .little);
    try w.writeInt(u16, 0, .little);
    return out.toOwnedSlice();
}

test "the Windows package is unpacked without another program" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var dir: TestFolder = undefined;
    try dir.init();
    defer dir.deinit();
    const zip = try storedZip(alloc, &.{ .{ "LICENSE", "MIT" }, .{ "zarp.exe", "program" } });
    defer alloc.free(zip);
    try dir.put("package.zip", zip);
    try dir.put("cut.zip", zip[0 .. zip.len / 2]);
    try dir.tmp.dir.createDirPath(io, "into");
    const into = try std.fs.path.join(alloc, &.{ dir.path(), "into" });
    defer alloc.free(into);
    const whole = try std.fs.path.join(alloc, &.{ dir.path(), "package.zip" });
    defer alloc.free(whole);
    const cut = try std.fs.path.join(alloc, &.{ dir.path(), "cut.zip" });
    defer alloc.free(cut);

    try std.testing.expect(!self_install.unzip(io, cut, into));
    try std.testing.expect(self_install.unzip(io, whole, into));
    try std.testing.expect(dir.is("into/zarp.exe", "program") and dir.is("into/LICENSE", "MIT"));
}
