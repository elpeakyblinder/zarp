const std = @import("std");
const builtin = @import("builtin");

pub const GitInfo = struct {
    branch: [96]u8 = undefined,
    branch_len: usize = 0,
    repo_root: [512]u8 = undefined,
    repo_root_len: usize = 0,
    is_repo: bool = false,

    pub fn branchSlice(self: *const GitInfo) []const u8 {
        return self.branch[0..self.branch_len];
    }

    pub fn repoRootSlice(self: *const GitInfo) []const u8 {
        return self.repo_root[0..self.repo_root_len];
    }

    pub fn setBranch(self: *GitInfo, s: []const u8) void {
        const n = @min(s.len, self.branch.len);
        @memcpy(self.branch[0..n], s[0..n]);
        self.branch_len = n;
    }

    pub fn setRepoRoot(self: *GitInfo, s: []const u8) void {
        const n = @min(s.len, self.repo_root.len);
        @memcpy(self.repo_root[0..n], s[0..n]);
        self.repo_root_len = n;
    }
};

/// Zero-spawn Git repository & branch detector.
/// Walks up parent directories reading `.git/HEAD` directly from disk.
/// Never spawns `git.exe`, making 20+ concurrent tabs practically free on Windows & macOS.
pub fn detect(io: std.Io, cwd_raw: []const u8) GitInfo {
    var info: GitInfo = .{};
    if (cwd_raw.len == 0) return info;

    var cur_buf: [512]u8 = undefined;
    var cur_len = normalizePath(cwd_raw, &cur_buf);
    if (cur_len == 0) return info;

    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var depth: usize = 0;
    while (depth < 24 and cur_len > 0) : (depth += 1) {
        const dir_path = cur_buf[0..cur_len];

        // Try `<dir>/.git/HEAD` (normal repo)
        var head_path_buf: [600]u8 = undefined;
        const head_path = std.fmt.bufPrint(&head_path_buf, "{s}{c}.git{c}HEAD", .{ dir_path, sep, sep }) catch break;

        var content_buf: [256]u8 = undefined;
        if (readSmallFile(io, head_path, &content_buf)) |content| {
            info.is_repo = true;
            info.setRepoRoot(dir_path);
            parseHeadContent(content, &info);
            return info;
        }

        // Try `<dir>/.git` as a file (worktree / submodule: `gitdir: <path>`)
        var dotgit_buf: [560]u8 = undefined;
        const dotgit_path = std.fmt.bufPrint(&dotgit_buf, "{s}{c}.git", .{ dir_path, sep }) catch break;
        if (readSmallFile(io, dotgit_path, &content_buf)) |content| {
            const trimmed = std.mem.trim(u8, content, " \t\r\n");
            const prefix = "gitdir:";
            if (std.mem.startsWith(u8, trimmed, prefix)) {
                const gitdir = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
                var wt_head_buf: [640]u8 = undefined;
                const wt_head_path = if (std.fs.path.isAbsolute(gitdir))
                    std.fmt.bufPrint(&wt_head_buf, "{s}{c}HEAD", .{ gitdir, sep }) catch break
                else
                    std.fmt.bufPrint(&wt_head_buf, "{s}{c}{s}{c}HEAD", .{ dir_path, sep, gitdir, sep }) catch break;

                var wt_content: [256]u8 = undefined;
                if (readSmallFile(io, wt_head_path, &wt_content)) |head_data| {
                    info.is_repo = true;
                    info.setRepoRoot(dir_path);
                    parseHeadContent(head_data, &info);
                    return info;
                }
            }
        }

        // Walk to parent directory
        const parent = parentDir(dir_path);
        if (parent.len == 0 or parent.len == cur_len) break;
        cur_len = parent.len;
    }

    return info;
}

fn readSmallFile(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFile(io, path, buf) catch null;
}

fn parseHeadContent(raw: []const u8, info: *GitInfo) void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const ref_prefix = "ref: refs/heads/";
    if (std.mem.startsWith(u8, trimmed, ref_prefix)) {
        info.setBranch(trimmed[ref_prefix.len..]);
        return;
    }
    const ref_generic = "ref: ";
    if (std.mem.startsWith(u8, trimmed, ref_generic)) {
        const rest = trimmed[ref_generic.len..];
        if (std.mem.lastIndexOfScalar(u8, rest, '/')) |idx| {
            info.setBranch(rest[idx + 1 ..]);
        } else {
            info.setBranch(rest);
        }
        return;
    }
    // Detached HEAD: show short 7-char SHA
    if (trimmed.len >= 7) {
        info.setBranch(trimmed[0..7]);
    } else if (trimmed.len > 0) {
        info.setBranch(trimmed);
    }
}

/// Normalizes a filesystem path or `file://host/path` OSC-7 URI into an OS path.
pub fn normalizePath(raw: []const u8, out: []u8) usize {
    var slice = std.mem.trim(u8, raw, " \t\r\n");

    // Strip file:// URI prefix if present (from OSC 7)
    if (std.mem.startsWith(u8, slice, "file://")) {
        slice = slice["file://".len..];
        // Skip hostname up to first '/'
        if (std.mem.indexOfScalar(u8, slice, '/')) |slash| {
            slice = slice[slash..];
        }
        // On Windows, `/C:/Users/...` -> `C:/Users/...`
        if (builtin.os.tag == .windows and slice.len >= 3 and slice[0] == '/' and slice[2] == ':') {
            slice = slice[1..];
        }
    }

    // Strip trailing slashes (keep drive root like `C:\` or `/`)
    while (slice.len > 1 and (slice[slice.len - 1] == '/' or slice[slice.len - 1] == '\\')) {
        if (builtin.os.tag == .windows and slice.len == 3 and slice[1] == ':') break;
        slice = slice[0 .. slice.len - 1];
    }

    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var i: usize = 0;
    var j: usize = 0;
    while (i < slice.len and j < out.len) {
        if (slice[i] == '%' and i + 2 < slice.len) {
            if (decodeHexByte(slice[i + 1], slice[i + 2])) |decoded| {
                out[j] = if (decoded == '/' or decoded == '\\') sep else decoded;
                i += 3;
                j += 1;
                continue;
            }
        }
        const c = slice[i];
        out[j] = if (c == '/' or c == '\\') sep else c;
        i += 1;
        j += 1;
    }
    return j;
}

fn decodeHexByte(hi: u8, lo: u8) ?u8 {
    const h = hexVal(hi) orelse return null;
    const l = hexVal(lo) orelse return null;
    return (h << 4) | l;
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn parentDir(path: []const u8) []const u8 {
    if (path.len <= 1) return "";
    if (builtin.os.tag == .windows and path.len <= 3 and path[1] == ':') return "";
    var idx = path.len;
    while (idx > 0) {
        idx -= 1;
        if (path[idx] == '\\' or path[idx] == '/') {
            if (idx == 0) return path[0..1];
            if (builtin.os.tag == .windows and idx == 2 and path[1] == ':') return path[0..3];
            return path[0..idx];
        }
    }
    return "";
}

/// Formats a path with `~` replacing the user's home directory, matching Warp's compact breadcrumb style.
pub fn shortenHome(path: []const u8, home: []const u8, out: []u8) []const u8 {
    if (home.len > 1 and path.len >= home.len) {
        const matches = if (builtin.os.tag == .windows)
            std.ascii.eqlIgnoreCase(path[0..home.len], home)
        else
            std.mem.eql(u8, path[0..home.len], home);

        if (matches and (path.len == home.len or path[home.len] == '\\' or path[home.len] == '/')) {
            return std.fmt.bufPrint(out, "~{s}", .{path[home.len..]}) catch path;
        }
    }
    const n = @min(path.len, out.len);
    @memcpy(out[0..n], path[0..n]);
    return out[0..n];
}

/// Returns the final path segment (e.g. `C:\Users\foo\my-app` -> `my-app`).
pub fn baseName(path: []const u8) []const u8 {
    if (path.len == 0) return "shell";
    var end = path.len;
    while (end > 1 and (path[end - 1] == '\\' or path[end - 1] == '/')) end -= 1;
    var i = end;
    while (i > 0) {
        i -= 1;
        if (path[i] == '\\' or path[i] == '/') {
            const sub = path[i + 1 .. end];
            return if (sub.len > 0) sub else path[0..end];
        }
    }
    return path[0..end];
}

fn trimTrailingSlash(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '\\' or p[end - 1] == '/')) {
        if (builtin.os.tag == .windows and end == 3 and p[1] == ':') break;
        end -= 1;
    }
    return p[0..end];
}

pub fn pathsEqual(a: []const u8, b: []const u8) bool {
    const ta = trimTrailingSlash(a);
    const tb = trimTrailingSlash(b);
    return if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(ta, tb)
    else
        std.mem.eql(u8, ta, tb);
}

/// Returns true if `child` is identical to `parent` or resides strictly inside `parent`.
pub fn isSameOrSubPath(child: []const u8, parent: []const u8) bool {
    const tc = trimTrailingSlash(child);
    const tp = trimTrailingSlash(parent);
    if (tp.len == 0 or tc.len < tp.len) return false;
    const prefix_matches = if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(tc[0..tp.len], tp)
    else
        std.mem.eql(u8, tc[0..tp.len], tp);
    if (!prefix_matches) return false;
    if (tc.len == tp.len) return true;
    return tc[tp.len] == '\\' or tc[tp.len] == '/';
}
