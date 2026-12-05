const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const history_mod = @import("history.zig");
const url_detect = @import("url_detect.zig");
const project_commands = @import("project_commands.zig");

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
