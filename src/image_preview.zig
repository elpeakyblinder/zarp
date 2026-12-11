//! Finds the picture behind an `[Image #N]` that Claude Code prints, so Zarp can show it by the
//! pointer itself. No SDL here: this file only reads text and the file system.
//!
//! Claude Code keeps the pictures of a session in its temp folder:
//!   Windows: `<CLAUDE_CODE_TMPDIR or %TEMP%>\claude\<project>\<session id>\images\<N>.png`
//!   others:  `<CLAUDE_CODE_TMPDIR or /tmp>/claude-<uid>/<project>/<session id>/images/<N>.png`
//! and the transcript of that session in `~/.claude/projects/<project path, dashed>/<session id>.jsonl`.

const std = @import("std");
const builtin = @import("builtin");

pub const Tag = struct {
    /// Byte range of the pointer target in the line.
    start: usize,
    end: usize,
    id: u32,
};

const tag_open = "[Image #";
const chip_hint = " hover to preview";
const chip_tail = "click to open";

/// The `[Image #N]` at byte `idx` of `line`, if any. The target also covers the hint that the
/// image-preview mod writes after it ("hover to preview · click to open"), so the whole chip
/// belongs to one target.
pub fn findTag(line: []const u8, idx: usize) ?Tag {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, tag_open)) |start| {
        from = start + tag_open.len;
        var at = from;
        var id: u32 = 0;
        while (at < line.len and at - from < 6 and std.ascii.isDigit(line[at])) : (at += 1) {
            id = id * 10 + (line[at] - '0');
        }
        if (at == from or at >= line.len or line[at] != ']' or id == 0) continue;
        var end = at + 1;
        if (std.mem.startsWith(u8, line[end..], chip_hint)) {
            end += chip_hint.len;
            const window = line[end..@min(line.len, end + 24)];
            if (std.mem.indexOf(u8, window, chip_tail)) |tail| end += tail + chip_tail.len;
        }
        if (idx >= start and idx < end) return .{ .start = start, .end = end, .id = id };
    }
    return null;
}

/// The name Claude Code gives the transcript folder of a project: its path, every character that
/// is not a letter or a digit turned into `-`.
pub fn projectKey(cwd: []const u8, out: []u8) []const u8 {
    const n = @min(cwd.len, out.len);
    for (cwd[0..n], 0..) |ch, i| out[i] = if (std.ascii.isAlphanumeric(ch)) ch else '-';
    return out[0..n];
}

pub const Roots = struct {
    /// Claude Code's temp folder for this user.
    temp: []const u8,
    /// `~/.claude/projects`.
    projects: []const u8,
};

/// Claude Code's temp folder for this user, written to `out`.
pub fn tempRoot(environ: *const std.process.Environ.Map, out: []u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        const base = environ.get("CLAUDE_CODE_TMPDIR") orelse environ.get("TEMP") orelse return null;
        return std.fmt.bufPrint(out, "{s}\\claude", .{base}) catch null;
    }
    const c = struct {
        extern "c" fn getuid() c_uint;
    };
    const base = environ.get("CLAUDE_CODE_TMPDIR") orelse "/tmp";
    return std.fmt.bufPrint(out, "{s}/claude-{d}", .{ base, c.getuid() }) catch null;
}

const sep = std.fs.path.sep_str;

/// The file of image `id` for a session that runs in `cwd`, written to `out`.
///
/// Zarp does not know which session a pane runs, so it looks at every session folder. A session
/// of this project (one with a transcript under the project's name) wins over the others; among
/// equals, the newest file wins. Two sessions of one project that both hold an image `id` cannot
/// be told apart: the newest is shown.
pub fn resolve(io: std.Io, roots: Roots, cwd: []const u8, id: u32, out: []u8) ?[]const u8 {
    var key_buf: [512]u8 = undefined;
    const key = projectKey(cwd, &key_buf);

    var root = std.Io.Dir.cwd().openDir(io, roots.temp, .{ .iterate = true }) catch return null;
    defer root.close(io);

    var best_len: usize = 0;
    var best_in_project = false;
    var best_mtime: i96 = 0;

    var projects = root.iterate();
    while (projects.next(io) catch null) |project| {
        if (project.kind != .directory) continue;
        var project_dir = root.openDir(io, project.name, .{ .iterate = true }) catch continue;
        defer project_dir.close(io);

        var sessions = project_dir.iterate();
        while (sessions.next(io) catch null) |session| {
            if (session.kind != .directory) continue;
            var path_buf: [1024]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}" ++ sep ++ "{s}" ++ sep ++ "{s}" ++ sep ++ "images" ++ sep ++ "{d}.png", .{ roots.temp, project.name, session.name, id }) catch continue;
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
            if (stat.kind != .file or path.len > out.len) continue;

            var transcript_buf: [1024]u8 = undefined;
            const in_project = if (std.fmt.bufPrint(&transcript_buf, "{s}" ++ sep ++ "{s}" ++ sep ++ "{s}.jsonl", .{ roots.projects, key, session.name })) |transcript|
                if (std.Io.Dir.cwd().access(io, transcript, .{})) |_| true else |_| false
            else |_|
                false;

            const mtime = stat.mtime.nanoseconds;
            const better = best_len == 0 or
                (in_project and !best_in_project) or
                (in_project == best_in_project and mtime > best_mtime);
            if (!better) continue;
            @memcpy(out[0..path.len], path);
            best_len = path.len;
            best_in_project = in_project;
            best_mtime = mtime;
        }
    }
    return if (best_len > 0) out[0..best_len] else null;
}

/// The size a picture of `w` by `h` shows at: never enlarged, at most `max_side` on its longest
/// side and `max_w` by `max_h`, its shape kept.
pub fn fitSize(w: f32, h: f32, max_side: f32, max_w: f32, max_h: f32) struct { w: f32, h: f32 } {
    if (w <= 0 or h <= 0) return .{ .w = 0, .h = 0 };
    const scale = @min(@min(1.0, max_side / @max(w, h)), @min(max_w / w, max_h / h));
    return .{ .w = @max(1.0, @round(w * scale)), .h = @max(1.0, @round(h * scale)) };
}

/// How many whole steps a wheel movement makes. A trackpad sends many small movements, a mouse
/// one of 1.0 a notch: the fractions add up in `accum`, so both move the same distance for the
/// same travel. A change of direction starts over.
pub fn wheelSteps(accum: *f32, dy: f32, steps_per_notch: f32) i32 {
    if ((dy > 0 and accum.* < 0) or (dy < 0 and accum.* > 0)) accum.* = 0;
    accum.* += dy * steps_per_notch;
    const whole = @trunc(accum.*);
    accum.* -= whole;
    return @intFromFloat(std.math.clamp(whole, -60.0, 60.0));
}
