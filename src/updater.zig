//! Tells the user when GitHub has a newer release, and downloads it when they ask.
//!
//! Nothing here installs anything. The package is downloaded to the Downloads folder, checked
//! against the release's `SHA256SUMS.txt`, and shown to the user, who installs it.
//!
//! The network work is done by `curl`, which Windows 10+ and macOS ship: Zarp carries no HTTP
//! or TLS code of its own. Every call runs on a worker thread.
//!
//! Limits of the check: the sums file comes from the same release as the package. It catches a
//! broken or cut download, not a release published by someone who took over the repository.

const std = @import("std");
const builtin = @import("builtin");

pub const repo = "elpeakyblinder/zarp";
const latest_url = "https://api.github.com/repos/" ++ repo ++ "/releases/latest";
const download_base = "https://github.com/" ++ repo ++ "/releases/download/";

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,
};

/// Reads `0.4.9` or `v0.4.9`. Anything else (a suffix, a missing part) is not a version.
pub fn parseVersion(text: []const u8) ?Version {
    const digits = if (text.len > 0 and text[0] == 'v') text[1..] else text;
    var parts = std.mem.splitScalar(u8, digits, '.');
    var out: [3]u32 = undefined;
    for (&out) |*part| {
        const piece = parts.next() orelse return null;
        if (piece.len == 0 or piece.len > 6) return null;
        part.* = std.fmt.parseInt(u32, piece, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return .{ .major = out[0], .minor = out[1], .patch = out[2] };
}

pub fn isNewer(latest: Version, current: Version) bool {
    if (latest.major != current.major) return latest.major > current.major;
    if (latest.minor != current.minor) return latest.minor > current.minor;
    return latest.patch > current.patch;
}

/// The `tag_name` of GitHub's answer for the latest release. Only a tag that reads as a version
/// is returned, so what goes into a URL and a file name later is digits, dots and a `v`.
pub fn tagFromJson(json: []const u8) ?[]const u8 {
    const key = "\"tag_name\"";
    const at = std.mem.indexOf(u8, json, key) orelse return null;
    var i = at + key.len;
    while (i < json.len and (json[i] == ' ' or json[i] == ':')) : (i += 1) {}
    if (i >= json.len or json[i] != '"') return null;
    const start = i + 1;
    const end = std.mem.indexOfScalarPos(u8, json, start, '"') orelse return null;
    const tag = json[start..end];
    if (tag.len > 20 or parseVersion(tag) == null) return null;
    return tag;
}

/// The package of a release for this system, if Zarp publishes one.
pub fn assetName() ?[]const u8 {
    return switch (builtin.os.tag) {
        .windows => if (builtin.cpu.arch == .x86_64) "zarp-windows-x86_64.zip" else null,
        .macos => if (builtin.cpu.arch == .aarch64) "Zarp-macos-arm64.dmg" else null,
        else => null,
    };
}

/// The SHA-256 that a `SHA256SUMS.txt` gives for `name`, in lower-case hex.
pub fn expectedSha(sums: []const u8, name: []const u8, out: *[64]u8) bool {
    var lines = std.mem.tokenizeAny(u8, sums, "\r\n");
    while (lines.next()) |line| {
        if (line.len < 64 + 2) continue;
        const file = std.mem.trimStart(u8, line[64..], " \t*");
        // Some tools write the path (`dist/name`): compare the last part.
        const base = if (std.mem.lastIndexOfAny(u8, file, "/\\")) |slash| file[slash + 1 ..] else file;
        if (!std.mem.eql(u8, base, name)) continue;
        for (line[0..64], 0..) |ch, i| {
            if (!std.ascii.isHex(ch)) return false;
            out[i] = std.ascii.toLower(ch);
        }
        return true;
    }
    return false;
}

pub const Phase = enum(u8) {
    /// Nothing to show.
    idle,
    /// A newer release exists.
    available,
    downloading,
    /// The package is in the Downloads folder and its checksum matched.
    ready,
    failed,
};

pub const State = struct {
    phase: std.atomic.Value(Phase) = .init(.idle),
    /// One worker at a time.
    busy: std.atomic.Value(bool) = .init(false),
    /// Written by a worker before it changes `phase`; read by the main thread after.
    tag: [24]u8 = undefined,
    tag_len: usize = 0,
    file: [700]u8 = undefined,
    file_len: usize = 0,

    pub fn tagSlice(self: *const State) []const u8 {
        return self.tag[0..self.tag_len];
    }

    pub fn fileSlice(self: *const State) []const u8 {
        return self.file[0..self.file_len];
    }
};

const worker_alloc = std.heap.page_allocator;

fn curl(io: std.Io, args: []const []const u8, stdout_limit: usize) ?[]u8 {
    var argv: [24][]const u8 = undefined;
    const fixed = [_][]const u8{ "curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https", "--user-agent", "zarp-updater" };
    if (fixed.len + args.len > argv.len) return null;
    @memcpy(argv[0..fixed.len], &fixed);
    @memcpy(argv[fixed.len..][0..args.len], args);

    const result = std.process.run(worker_alloc, io, .{
        .argv = argv[0 .. fixed.len + args.len],
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(16 * 1024),
        .create_no_window = true,
    }) catch return null;
    worker_alloc.free(result.stderr);
    if (!result.term.success()) {
        worker_alloc.free(result.stdout);
        return null;
    }
    return result.stdout;
}

/// Asks GitHub for the latest release. Sets `available` when it is newer than `current`.
pub fn check(io: std.Io, state: *State, current: Version) void {
    if (assetName() == null) return;
    const json = curl(io, &.{ "--max-time", "15", "--header", "Accept: application/vnd.github+json", latest_url }, 512 * 1024) orelse return;
    defer worker_alloc.free(json);
    const tag = tagFromJson(json) orelse return;
    const latest = parseVersion(tag) orelse return;
    if (!isNewer(latest, current)) return;

    @memcpy(state.tag[0..tag.len], tag);
    state.tag_len = tag.len;
    state.phase.store(.available, .release);
}

fn sha256Hex(io: std.Io, path: []const u8, out: *[64]u8) bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, worker_alloc, .limited(256 * 1024 * 1024)) catch return false;
    defer worker_alloc.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    out.* = std.fmt.bytesToHex(digest, .lower);
    return true;
}

/// Downloads the package of `state.tag` into `dir` and checks it. Sets `ready` or `failed`.
pub fn download(io: std.Io, state: *State, dir: []const u8) void {
    state.phase.store(if (fetch(io, state, dir)) .ready else .failed, .release);
}

fn fetch(io: std.Io, state: *State, dir: []const u8) bool {
    const name = assetName() orelse return false;
    const tag = state.tagSlice();
    if (parseVersion(tag) == null) return false;

    var url_buf: [256]u8 = undefined;
    const sums_url = std.fmt.bufPrint(&url_buf, download_base ++ "{s}/SHA256SUMS.txt", .{tag}) catch return false;
    const sums = curl(io, &.{ "--max-time", "30", sums_url }, 64 * 1024) orelse return false;
    defer worker_alloc.free(sums);
    var want: [64]u8 = undefined;
    if (!expectedSha(sums, name, &want)) return false;

    // The tag goes in the file name, so an older download is not mistaken for this one.
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const path = std.fmt.bufPrint(&state.file, "{s}" ++ std.fs.path.sep_str ++ "{s}-{s}{s}", .{ dir, name[0..dot], tag, name[dot..] }) catch return false;
    state.file_len = path.len;

    var asset_buf: [256]u8 = undefined;
    const asset_url = std.fmt.bufPrint(&asset_buf, download_base ++ "{s}/{s}", .{ tag, name }) catch return false;
    const out = curl(io, &.{ "--max-time", "900", "--output", path, asset_url }, 1024) orelse return false;
    worker_alloc.free(out);

    var got: [64]u8 = undefined;
    if (sha256Hex(io, path, &got) and std.mem.eql(u8, &got, &want)) return true;
    // A file that does not match is not left where the user could open it.
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    return false;
}

/// Whether `file` is a package this updater downloaded (`<asset>-<tag><extension>`, exactly) for a
/// release that is not newer than `current`: one the user has installed already, or passed.
pub fn isStalePackage(file: []const u8, asset: []const u8, current: Version) bool {
    const dot = std.mem.lastIndexOfScalar(u8, asset, '.') orelse return false;
    const stem = asset[0..dot];
    const ext = asset[dot..];
    if (file.len <= stem.len + 1 + ext.len) return false;
    if (!std.mem.startsWith(u8, file, stem) or file[stem.len] != '-' or !std.mem.endsWith(u8, file, ext)) return false;
    const tag = file[stem.len + 1 .. file.len - ext.len];
    if (tag.len == 0 or tag[0] != 'v') return false;
    const version = parseVersion(tag) orelse return false;
    return !isNewer(version, current);
}

/// Deletes from `dir` the packages this updater left there for the running version or an older
/// one, so a download does not stay on disk after it was installed. Only files with the exact
/// name the updater gives its downloads are touched.
pub fn cleanDownloads(io: std.Io, dir: []const u8, current: Version) void {
    const asset = assetName() orelse return;
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer folder.close(io);
    var entries = folder.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .file or !isStalePackage(entry.name, asset, current)) continue;
        folder.deleteFile(io, entry.name) catch {};
    }
}

/// Shows the downloaded package to the user: the disk image opens on macOS, the folder opens
/// with the file selected on Windows.
pub fn reveal(io: std.Io, state: *const State) void {
    const path = state.fileSlice();
    if (path.len == 0) return;
    var select_buf: [720]u8 = undefined;
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", path },
        .windows => &.{ "explorer.exe", std.fmt.bufPrint(&select_buf, "/select,{s}", .{path}) catch return },
        else => return,
    };
    const result = std.process.run(worker_alloc, io, .{ .argv = argv, .create_no_window = true }) catch return;
    worker_alloc.free(result.stdout);
    worker_alloc.free(result.stderr);
}
