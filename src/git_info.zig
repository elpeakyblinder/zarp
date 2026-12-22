const std = @import("std");
const builtin = @import("builtin");
const sanitize = @import("sanitize.zig");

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
        const cut = sanitize.truncateUtf8(s, self.branch.len);
        @memcpy(self.branch[0..cut.len], cut);
        self.branch_len = cut.len;
    }

    pub fn setRepoRoot(self: *GitInfo, s: []const u8) void {
        const n = @min(s.len, self.repo_root.len);
        @memcpy(self.repo_root[0..n], s[0..n]);
        self.repo_root_len = n;
    }
};

pub const MAX_BRANCHES: usize = 256;

pub const BranchEntry = struct {
    name: [96]u8 = undefined,
    len: usize = 0,
    is_current: bool = false,

    pub fn slice(self: *const BranchEntry) []const u8 {
        return self.name[0..self.len];
    }

    pub fn setName(self: *BranchEntry, s: []const u8) void {
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
        self.len = n;
    }
};

/// Zero-spawn Git repository & branch detector.
/// Walks up parent directories reading `.git/HEAD` directly from disk.
/// Never spawns `git.exe`, making 20+ concurrent tabs practically free on Windows & macOS.
pub fn detect(io: std.Io, cwd_raw: []const u8) GitInfo {
    var info: GitInfo = .{};
    var gitdir_buf: [640]u8 = undefined;
    var root_buf: [512]u8 = undefined;
    const resolved = resolveGitDir(io, cwd_raw, &gitdir_buf, &root_buf) orelse return info;

    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var head_path_buf: [700]u8 = undefined;
    const head_path = std.fmt.bufPrint(&head_path_buf, "{s}{c}HEAD", .{ resolved.gitdir, sep }) catch return info;

    var content_buf: [256]u8 = undefined;
    if (readSmallFile(io, head_path, &content_buf)) |content| {
        info.is_repo = true;
        info.setRepoRoot(resolved.repo_root);
        parseHeadContent(content, &info);
    }
    return info;
}

const ResolvedGitDir = struct {
    gitdir: []const u8,
    repo_root: []const u8,
};

fn resolveGitDir(
    io: std.Io,
    cwd_raw: []const u8,
    gitdir_out: *[640]u8,
    root_out: *[512]u8,
) ?ResolvedGitDir {
    if (cwd_raw.len == 0) return null;

    var cur_buf: [512]u8 = undefined;
    var cur_len = normalizePath(cwd_raw, &cur_buf);
    if (cur_len == 0) return null;

    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var depth: usize = 0;
    while (depth < 24 and cur_len > 0) : (depth += 1) {
        const dir_path = cur_buf[0..cur_len];

        // Normal repo: `<dir>/.git/HEAD`
        var head_path_buf: [600]u8 = undefined;
        const head_path = std.fmt.bufPrint(&head_path_buf, "{s}{c}.git{c}HEAD", .{ dir_path, sep, sep }) catch break;
        var content_buf: [256]u8 = undefined;
        if (readSmallFile(io, head_path, &content_buf) != null) {
            const gd = std.fmt.bufPrint(gitdir_out, "{s}{c}.git", .{ dir_path, sep }) catch return null;
            @memcpy(root_out[0..dir_path.len], dir_path);
            return .{ .gitdir = gd, .repo_root = root_out[0..dir_path.len] };
        }

        // Worktree / submodule: `<dir>/.git` file with `gitdir: <path>`
        var dotgit_buf: [560]u8 = undefined;
        const dotgit_path = std.fmt.bufPrint(&dotgit_buf, "{s}{c}.git", .{ dir_path, sep }) catch break;
        var link_buf: [640]u8 = undefined;
        if (readSmallFile(io, dotgit_path, &link_buf)) |content| {
            const trimmed = std.mem.trim(u8, content, " \t\r\n");
            const prefix = "gitdir:";
            if (std.mem.startsWith(u8, trimmed, prefix)) {
                const raw_gd = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
                var norm_gd: [560]u8 = undefined;
                const norm_len = normalizePath(raw_gd, &norm_gd);
                const gitdir = norm_gd[0..norm_len];
                const resolved_gd = if (std.fs.path.isAbsolute(gitdir))
                    std.fmt.bufPrint(gitdir_out, "{s}", .{gitdir}) catch return null
                else
                    std.fmt.bufPrint(gitdir_out, "{s}{c}{s}", .{ dir_path, sep, gitdir }) catch return null;

                var wt_head_buf: [700]u8 = undefined;
                const wt_head_path = std.fmt.bufPrint(&wt_head_buf, "{s}{c}HEAD", .{ resolved_gd, sep }) catch return null;
                var wt_content: [256]u8 = undefined;
                if (readSmallFile(io, wt_head_path, &wt_content) != null) {
                    @memcpy(root_out[0..dir_path.len], dir_path);
                    return .{ .gitdir = resolved_gd, .repo_root = root_out[0..dir_path.len] };
                }
            }
        }

        const parent = parentDir(dir_path);
        if (parent.len == 0 or parent.len == cur_len) break;
        cur_len = parent.len;
    }
    return null;
}

/// Resolves git's commondir (for worktrees where `refs/heads` and `packed-refs` live in the main `.git` dir).
fn resolveCommonDir(io: std.Io, gitdir: []const u8, out: *[640]u8) []const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var cd_path_buf: [700]u8 = undefined;
    const cd_path = std.fmt.bufPrint(&cd_path_buf, "{s}{c}commondir", .{ gitdir, sep }) catch {
        const n = @min(gitdir.len, out.len);
        @memcpy(out[0..n], gitdir[0..n]);
        return out[0..n];
    };
    var content_buf: [512]u8 = undefined;
    if (readSmallFile(io, cd_path, &content_buf)) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            var norm_buf: [512]u8 = undefined;
            const nlen = normalizePath(trimmed, &norm_buf);
            const rel = norm_buf[0..nlen];
            if (std.fs.path.isAbsolute(rel)) {
                return std.fmt.bufPrint(out, "{s}", .{rel}) catch gitdir;
            }
            return std.fmt.bufPrint(out, "{s}{c}{s}", .{ gitdir, sep, rel }) catch gitdir;
        }
    }
    const n = @min(gitdir.len, out.len);
    @memcpy(out[0..n], gitdir[0..n]);
    return out[0..n];
}

/// Lists local Git branches directly from `.git/refs/heads/**` and `.git/packed-refs` (zero process spawns).
/// Sorted with the current branch first, then default branches (`main`, `master`, `develop`), then alphabetically.
pub fn listLocalBranches(
    io: std.Io,
    gpa: std.mem.Allocator,
    cwd_raw: []const u8,
    current_branch: []const u8,
    out: []BranchEntry,
) usize {
    if (out.len == 0) return 0;
    var gitdir_buf: [640]u8 = undefined;
    var root_buf: [512]u8 = undefined;
    const resolved = resolveGitDir(io, cwd_raw, &gitdir_buf, &root_buf) orelse return 0;

    var common_buf: [640]u8 = undefined;
    const commondir = resolveCommonDir(io, resolved.gitdir, &common_buf);
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';

    var count: usize = 0;

    // The current branch goes first, so a full list always has it. It can have no ref yet: a
    // fresh `git init` has HEAD -> refs/heads/main before the first commit.
    if (isValidBranchName(current_branch)) {
        addBranch(out, &count, current_branch, true);
    }

    // 1. Loose branch refs under `<commondir>/refs/heads/**`
    var heads_path_buf: [700]u8 = undefined;
    if (std.fmt.bufPrint(&heads_path_buf, "{s}{c}refs{c}heads", .{ commondir, sep, sep })) |heads_path| {
        if (std.Io.Dir.cwd().openDir(io, heads_path, .{ .iterate = true })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);
            collectBranchesFromDir(io, dir, "", 0, current_branch, out, &count);
        } else |_| {}
    } else |_| {}

    // 2. Packed refs under `<commondir>/packed-refs`
    var packed_path_buf: [700]u8 = undefined;
    if (std.fmt.bufPrint(&packed_path_buf, "{s}{c}packed-refs", .{ commondir, sep })) |packed_path| {
        if (std.Io.Dir.cwd().openFile(io, packed_path, .{})) |f| {
            defer f.close(io);
            // Read line by line: with many tags the file has many megabytes.
            if (gpa.alloc(u8, 64 * 1024)) |buf| {
                defer gpa.free(buf);
                var reader = f.reader(io, buf);
                readPackedRefs(&reader.interface, current_branch, out, &count);
            } else |_| {}
        } else |_| {}
    } else |_| {}

    // 3. Sort: current first, then main/master/develop, then case-insensitive alphabetical
    if (count > 1) {
        std.mem.sort(BranchEntry, out[0..count], {}, branchLessThan);
    }
    return count;
}

fn collectBranchesFromDir(
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    depth: usize,
    current_branch: []const u8,
    out: []BranchEntry,
    count: *usize,
) void {
    if (depth >= 6) return;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (std.mem.endsWith(u8, entry.name, ".lock")) continue;

        var full_buf: [128]u8 = undefined;
        const full_name = if (prefix.len == 0)
            std.fmt.bufPrint(&full_buf, "{s}", .{entry.name}) catch continue
        else
            std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ prefix, entry.name }) catch continue;

        switch (entry.kind) {
            .directory => {
                if (dir.openDir(io, entry.name, .{ .iterate = true })) |sub_val| {
                    var sub = sub_val;
                    defer sub.close(io);
                    collectBranchesFromDir(io, sub, full_name, depth + 1, current_branch, out, count);
                } else |_| {}
            },
            .file, .sym_link => {
                if (isValidBranchName(full_name)) {
                    addBranch(out, count, full_name, std.mem.eql(u8, full_name, current_branch));
                }
            },
            else => {},
        }
    }
}

pub fn parsePackedRefs(
    bytes: []const u8,
    current_branch: []const u8,
    out: []BranchEntry,
    count: *usize,
) void {
    var reader = std.Io.Reader.fixed(bytes);
    readPackedRefs(&reader, current_branch, out, count);
}

fn readPackedRefs(
    reader: *std.Io.Reader,
    current_branch: []const u8,
    out: []BranchEntry,
    count: *usize,
) void {
    const heads_prefix = "refs/heads/";
    var sorted = false;
    while (true) {
        const raw = reader.takeDelimiter('\n') catch |err| switch (err) {
            // No ref is as long as the buffer.
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch return;
                continue;
            },
            error.ReadFailed => return,
        } orelse return;
        const line = std.mem.trim(u8, raw, "\r \t");
        if (line.len == 0 or line[0] == '^') continue;
        if (line[0] == '#') {
            if (std.mem.indexOf(u8, line, " sorted") != null) sorted = true;
            continue;
        }
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const ref_name = std.mem.trimStart(u8, line[sp + 1 ..], " \t");
        if (!std.mem.startsWith(u8, ref_name, heads_prefix)) {
            // The branches are together in a sorted file: remotes and tags come after them.
            if (sorted and std.mem.order(u8, ref_name, heads_prefix) == .gt) return;
            continue;
        }
        const bname = ref_name[heads_prefix.len..];
        if (isValidBranchName(bname)) {
            addBranch(out, count, bname, std.mem.eql(u8, bname, current_branch));
        }
    }
}

/// Adds a branch once. A full list keeps the ones that come first in the order of the picker.
fn addBranch(out: []BranchEntry, count: *usize, name: []const u8, is_current: bool) void {
    if (name.len == 0 or name.len > 96) return;
    var last: usize = 0;
    for (out[0..count.*], 0..) |*existing, i| {
        if (std.mem.eql(u8, existing.slice(), name)) {
            if (is_current) existing.is_current = true;
            return;
        }
        if (branchLessThan({}, out[last], existing.*)) last = i;
    }
    var entry: BranchEntry = .{ .is_current = is_current };
    entry.setName(name);
    if (count.* < out.len) {
        out[count.*] = entry;
        count.* += 1;
    } else if (branchLessThan({}, entry, out[last])) {
        out[last] = entry;
    }
}

fn branchPriority(name: []const u8) u8 {
    if (std.mem.eql(u8, name, "main")) return 0;
    if (std.mem.eql(u8, name, "master")) return 1;
    if (std.mem.eql(u8, name, "develop") or std.mem.eql(u8, name, "dev")) return 2;
    return 3;
}

fn branchLessThan(_: void, a: BranchEntry, b: BranchEntry) bool {
    if (a.is_current != b.is_current) return a.is_current;
    const pa = branchPriority(a.slice());
    const pb = branchPriority(b.slice());
    if (pa != pb) return pa < pb;
    return std.ascii.orderIgnoreCase(a.slice(), b.slice()) == .lt;
}

/// Validates a Git branch name (prevents invalid git refs and shell metacharacters). The name
/// goes into a command line of zsh or PowerShell without quotes.
pub fn isValidBranchName(name: []const u8) bool {
    if (name.len == 0 or name.len > 96) return false;
    if (name[0] == '-' or name[0] == '.' or name[0] == '/') return false;
    if (name[name.len - 1] == '/' or name[name.len - 1] == '.') return false;
    if (std.mem.endsWith(u8, name, ".lock")) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    if (std.mem.indexOf(u8, name, "//") != null) return false;
    if (std.mem.indexOf(u8, name, "@{") != null) return false;
    // At the start of a word: a comment, a zsh `=command` and a PowerShell `@splat`.
    if (name[0] == '#' or name[0] == '=' or name[0] == '@') return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        switch (cp) {
            0...0x20, 0x7f...0xa0 => return false,
            '~', '^', ':', '?', '*', '[', '\\', ';', '&', '|', '$', '`', '"', '\'', '(', ')', '<', '>', '{', '}', '!', ',' => return false,
            // Spaces, invisible and direction marks, and the curly quotes and long dashes that
            // PowerShell reads as plain ones.
            0x1680, 0x180e, 0x2000...0x206f, 0x3000, 0xfeff => return false,
            else => {},
        }
    }
    return true;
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

fn hostLabel(host: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, host, '.')) |dot| host[0..dot] else host;
}

/// True when an OSC 7 report names this machine: a plain path, an empty host, `localhost`
/// or `local_host` (compared without the domain part, so `mac` equals `mac.local`).
pub fn osc7IsLocal(raw: []const u8, local_host: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (!std.mem.startsWith(u8, s, "file://")) return true;
    const rest = s["file://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    const host = rest[0..slash];
    if (host.len == 0 or std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (local_host.len == 0) return false;
    return std.ascii.eqlIgnoreCase(host, local_host) or
        std.ascii.eqlIgnoreCase(hostLabel(host), hostLabel(local_host));
}

/// Normalizes a filesystem path or `file://host/path` OSC-7 URI into an OS path. Only the URI
/// has percent codes: `100%25` in a plain path is the name of the folder.
pub fn normalizePath(raw: []const u8, out: []u8) usize {
    var slice = std.mem.trim(u8, raw, " \t\r\n");
    const is_windows = builtin.os.tag == .windows;

    // Strip file:// URI prefix if present (from OSC 7)
    const is_uri = std.mem.startsWith(u8, slice, "file://");
    if (is_uri) {
        slice = slice["file://".len..];
        // Skip hostname up to first '/'
        if (std.mem.indexOfScalar(u8, slice, '/')) |slash| {
            slice = slice[slash..];
        }
        // On Windows, `/C:/Users/...` -> `C:/Users/...`
        if (is_windows and slice.len >= 3 and slice[0] == '/' and slice[2] == ':') {
            slice = slice[1..];
        }
    }

    // Strip trailing slashes (keep drive root like `C:\` or `/`). Only Windows has `\` as a
    // separator: elsewhere it is a character of the name.
    while (slice.len > 1 and (slice[slice.len - 1] == '/' or (is_windows and slice[slice.len - 1] == '\\'))) {
        if (is_windows and slice.len == 3 and slice[1] == ':') break;
        slice = slice[0 .. slice.len - 1];
    }

    var i: usize = 0;
    var j: usize = 0;
    while (i < slice.len and j < out.len) {
        if (is_uri and slice[i] == '%' and i + 2 < slice.len) {
            if (decodeHexByte(slice[i + 1], slice[i + 2])) |decoded| {
                // No path has a zero byte: the code stays as text.
                if (decoded != 0) {
                    out[j] = if (is_windows and decoded == '/') '\\' else decoded;
                    i += 3;
                    j += 1;
                    continue;
                }
            }
        }
        const c = slice[i];
        out[j] = if (is_windows and c == '/') '\\' else c;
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
