const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const history_mod = @import("history.zig");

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
