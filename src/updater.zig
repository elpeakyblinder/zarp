//! Tells the user when GitHub has a newer release, downloads it when they ask, and installs it
//! when they ask again (`self_install.zig`). A Zarp that cannot replace itself leaves the package
//! in the Downloads folder and shows it to the user, who installs it.
//!
//! What it trusts is the key in `release_key.pub`. The private half is on the computer of the
//! maintainer and not on GitHub, so Zarp refuses a release published by someone who took over the
//! repository. The key signs `SHA256SUMS.txt` together with the tag, so an old release cannot
//! come back under a new tag, and the sums cover the package.
//!
//! The network work is done by `curl`, which Windows 10+ and macOS ship: Zarp carries no HTTP
//! or TLS code of its own. Every call runs on a worker thread.

const std = @import("std");
const builtin = @import("builtin");
const self_install = @import("self_install.zig");

pub const repo = "elpeakyblinder/zarp";
const latest_url = "https://api.github.com/repos/" ++ repo ++ "/releases/latest";
const download_base = "https://github.com/" ++ repo ++ "/releases/download/";
const sums_name = "SHA256SUMS.txt";
const signature_name = sums_name ++ ".sig";
const release_key = @embedFile("release_key.pub");

pub const Version = packed struct(u60) {
    major: u20 = 0,
    minor: u20 = 0,
    patch: u20 = 0,

    /// The tag of its release, `v0.4.9`.
    pub fn tag(self: Version, buf: *[24]u8) []const u8 {
        return std.fmt.bufPrint(buf, "v{d}.{d}.{d}", .{ self.major, self.minor, self.patch }) catch unreachable;
    }
};

/// Reads `0.4.9` or `v0.4.9`. Anything else (a suffix, a missing part) is not a version.
pub fn parseVersion(text: []const u8) ?Version {
    const digits = if (text.len > 0 and text[0] == 'v') text[1..] else text;
    var parts = std.mem.splitScalar(u8, digits, '.');
    var out: [3]u20 = undefined;
    for (&out) |*part| {
        const piece = parts.next() orelse return null;
        if (piece.len == 0 or piece.len > 6) return null;
        part.* = std.fmt.parseInt(u20, piece, 10) catch return null;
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

/// Whether the release has its signature. One without it cannot be installed, so it is not offered.
pub fn hasSignature(json: []const u8) bool {
    return std.mem.indexOf(u8, json, "\"" ++ signature_name ++ "\"") != null;
}

/// Reads the key of a line `ssh-ed25519 AAAA... comment`.
pub fn publicKey(line: []const u8) ?[32]u8 {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    if (!std.mem.eql(u8, words.next() orelse return null, "ssh-ed25519")) return null;
    const text = words.next() orelse return null;
    // The name of the type and the key, each after its length.
    var blob: [4 + 11 + 4 + 32]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    if ((decoder.calcSizeForSlice(text) catch return null) != blob.len) return null;
    decoder.decode(&blob, text) catch return null;
    return blob[blob.len - 32 ..].*;
}

/// Whether `signature` is what `ssh-keygen -Y sign -n zarp-release-<tag>` writes for `message`
/// with the private half of `key`.
///
/// Only the last 64 bytes of that file are used. The rest of it says which key, purpose and hash
/// were taken: here they are the ones Zarp wants, and any other does not match.
pub fn isSigned(message: []const u8, signature: []const u8, tag: []const u8, key: [32]u8) bool {
    const Ed25519 = std.crypto.sign.Ed25519;
    const begin = "-----BEGIN SSH SIGNATURE-----";
    const from = (std.mem.indexOf(u8, signature, begin) orelse return false) + begin.len;
    const to = std.mem.indexOfPos(u8, signature, from, "-----END SSH SIGNATURE-----") orelse return false;
    var blob: [512]u8 = undefined;
    const len = std.base64.standard.decoderWithIgnore(" \r\n").decode(&blob, signature[from..to]) catch return false;
    if (len < 64) return false;

    // What OpenSSH signs: PROTOCOL.sshsig in its sources.
    var digest: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(message, &digest, .{});
    var purpose_buf: [64]u8 = undefined;
    const purpose = std.fmt.bufPrint(&purpose_buf, "zarp-release-{s}", .{tag}) catch return false;
    var signed_buf: [256]u8 = undefined;
    var signed: std.Io.Writer = .fixed(&signed_buf);
    signed.writeAll("SSHSIG") catch return false;
    for ([_][]const u8{ purpose, "", "sha512", &digest }) |part| {
        signed.writeInt(u32, @intCast(part.len), .big) catch return false;
        signed.writeAll(part) catch return false;
    }

    const public = Ed25519.PublicKey.fromBytes(key) catch return false;
    const sig: Ed25519.Signature = .fromBytes(blob[len - 64 ..][0..64].*);
    sig.verifyStrict(signed.buffered(), public) catch return false;
    return true;
}

/// The package of a release that the user installs, if Zarp publishes one for this system.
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

pub const Phase = enum(u4) {
    /// Nothing to show.
    idle,
    /// A newer release exists.
    available,
    downloading,
    /// The new version is next to the running one, checked.
    ready,
    /// This Zarp cannot replace itself. The package is in the Downloads folder, checked.
    manual,
    installing,
    /// The new version is in place: Zarp closes and starts it.
    installed,
    failed,
};

/// What the updater does, and for which release. One value: nobody reads the phase of one release
/// with the version of another.
pub const Status = packed struct(u64) {
    version: Version = .{},
    phase: Phase = .idle,
};

pub const State = struct {
    status: std.atomic.Value(Status) = .init(.{}),
    /// One worker at a time.
    busy: std.atomic.Value(bool) = .init(false),
    /// Written by a worker before it changes the phase, and read after that.
    place: self_install.Place = .{},
    file: [700]u8 = undefined,
    file_len: usize = 0,

    pub fn get(self: *const State) Status {
        return self.status.load(.acquire);
    }

    pub fn setPhase(self: *State, phase: Phase) void {
        self.status.store(.{ .version = self.get().version, .phase = phase }, .release);
    }

    pub fn fileSlice(self: *const State) []const u8 {
        return self.file[0..self.file_len];
    }
};

const worker_alloc = std.heap.page_allocator;

fn curl(io: std.Io, args: []const []const u8, stdout_limit: usize) ?[]u8 {
    var argv: [24][]const u8 = undefined;
    // `--disable` works only as the first argument: the .curlrc of the user could add an output
    // file, a proxy or headers.
    const fixed = [_][]const u8{ "curl", "--disable", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https", "--user-agent", "zarp-updater" };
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
    if (nextStatus(state.get(), json, current)) |status| state.status.store(status, .release);
}

/// What GitHub's answer changes. A release that the user was told of stays as it is, a newer one
/// takes its place, and one that was withdrawn is no longer offered. What is under way goes on.
pub fn nextStatus(now: Status, json: []const u8, current: Version) ?Status {
    switch (now.phase) {
        .downloading, .installing, .installed => return null,
        .idle, .available, .ready, .manual, .failed => {},
    }
    if (!hasSignature(json)) return null;
    const latest = parseVersion(tagFromJson(json) orelse return null) orelse return null;
    if (now.phase != .idle and now.version == latest) return null;
    return .{ .version = latest, .phase = if (isNewer(latest, current)) .available else .idle };
}

/// The `SHA256SUMS.txt` of the release `tag`, if the key of Zarp signed it for that tag.
fn signedSums(io: std.Io, tag: []const u8) ?[]u8 {
    const key = publicKey(release_key) orelse return null;
    const signature = fetchText(io, tag, signature_name) orelse return null;
    defer worker_alloc.free(signature);
    const sums = fetchText(io, tag, sums_name) orelse return null;
    if (isSigned(sums, signature, tag, key)) return sums;
    worker_alloc.free(sums);
    return null;
}

fn fetchText(io: std.Io, tag: []const u8, name: []const u8) ?[]u8 {
    var url_buf: [256]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, download_base ++ "{s}/{s}", .{ tag, name }) catch return null;
    return curl(io, &.{ "--max-time", "30", url }, 64 * 1024);
}

/// Downloads the package `name` to `path`. A file that is not the one of `sums` does not stay.
fn fetchPackage(io: std.Io, tag: []const u8, name: []const u8, sums: []const u8, path: []const u8) bool {
    var want: [64]u8 = undefined;
    if (!expectedSha(sums, name, &want)) return false;
    var url_buf: [256]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, download_base ++ "{s}/{s}", .{ tag, name }) catch return false;

    var done = false;
    defer if (!done) std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const out = curl(io, &.{ "--max-time", "900", "--output", path, url }, 1024) orelse return false;
    worker_alloc.free(out);

    var got: [64]u8 = undefined;
    done = sha256Hex(io, path, &got) and std.mem.eql(u8, &got, &want);
    return done;
}

fn sha256Hex(io: std.Io, path: []const u8, out: *[64]u8) bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, worker_alloc, .limited(256 * 1024 * 1024)) catch return false;
    defer worker_alloc.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    out.* = std.fmt.bytesToHex(digest, .lower);
    return true;
}

/// Downloads the release of `state` and checks it. Sets `ready` when the new version waits next to
/// the running one, `manual` when the user has to install it, or `failed`.
///
/// `dir` is the Downloads folder. `record` is a file in Zarp's own folder that remembers the path
/// of the package that was left there.
pub fn download(io: std.Io, state: *State, dir: []const u8, record: []const u8) void {
    state.setPhase(fetch(io, state, dir, record, true));
}

/// Puts the downloaded version in the place of the running one, and sets `installed`. When the
/// system does not allow that, the user gets the package.
pub fn install(io: std.Io, state: *State, dir: []const u8, record: []const u8) void {
    if (state.place.swap(io)) return state.setPhase(.installed);
    state.place.discard(io);
    state.setPhase(.downloading);
    state.setPhase(fetch(io, state, dir, record, false));
}

/// Runs when Zarp closes, after it let go of its tabs: the version that was installed opens them.
/// The end of the process would stop a worker in the middle of the change, so this waits for it.
pub fn finish(io: std.Io, state: *const State) void {
    while (state.get().phase == .installing) io.sleep(.fromMilliseconds(10), .awake) catch return;
    if (state.get().phase == .installed) state.place.start(io);
}

fn fetch(io: std.Io, state: *State, dir: []const u8, record: []const u8, replace: bool) Phase {
    const version = state.get().version;
    var tag_buf: [24]u8 = undefined;
    const tag = version.tag(&tag_buf);
    const sums = signedSums(io, tag) orelse return .failed;
    defer worker_alloc.free(sums);

    if (replace) if (self_install.Place.ofThisProcess(io)) |place| if (place.prepare(io)) |package| {
        if (!fetchPackage(io, tag, self_install.package_name.?, sums, package.slice())) {
            place.discard(io);
            return .failed;
        }
        if (place.unpack(io, package.slice(), tag[1..])) {
            state.place = place;
            return .ready;
        }
        place.discard(io);
    };
    return if (fetchForUser(io, state, tag, sums, dir, record)) .manual else .failed;
}

/// Downloads the package into `dir`. It has its final name only after the check: until then it is
/// a `.part` file.
fn fetchForUser(io: std.Io, state: *State, tag: []const u8, sums: []const u8, dir: []const u8, record: []const u8) bool {
    const name = assetName() orelse return false;
    if (dir.len == 0) return false;

    // The tag goes in the file name, so an older download is not mistaken for this one.
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const path = std.fmt.bufPrint(&state.file, "{s}" ++ std.fs.path.sep_str ++ "{s}-{s}{s}", .{ dir, name[0..dot], tag, name[dot..] }) catch return false;
    state.file_len = path.len;
    var part_buf: [part_max]u8 = undefined;
    const part = partPath(path, &part_buf) orelse return false;

    // The package of an older release that was downloaded and not installed is of no use now.
    var old_buf: [700]u8 = undefined;
    if (readRecord(io, record, &old_buf)) |old| {
        if (!std.mem.eql(u8, old, path) and isPackage(std.fs.path.basename(old), name)) deletePackage(io, old);
    }
    // Before the download, so a Zarp that closes in the middle of it still knows the file.
    if (record.len > 0) std.Io.Dir.cwd().writeFile(io, .{ .sub_path = record, .data = path }) catch {};

    if (!fetchPackage(io, tag, name, sums, part)) return false;
    std.Io.Dir.rename(.cwd(), part, .cwd(), path, io) catch {
        std.Io.Dir.cwd().deleteFile(io, part) catch {};
        return false;
    };
    return true;
}

const part_max = 700 + ".part".len;

fn partPath(path: []const u8, buf: *[part_max]u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}.part", .{path}) catch null;
}

fn deletePackage(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    var part_buf: [part_max]u8 = undefined;
    if (partPath(path, &part_buf)) |part| std.Io.Dir.cwd().deleteFile(io, part) catch {};
}

fn readRecord(io: std.Io, record: []const u8, buf: []u8) ?[]const u8 {
    if (record.len == 0) return null;
    const text = std.Io.Dir.cwd().readFile(io, record, buf) catch return null;
    const path = std.mem.trim(u8, text, "\r\n");
    return if (std.fs.path.isAbsolute(path)) path else null;
}

/// The release of a file name that this updater gives (`<asset>-<tag><extension>`, exactly).
fn packageVersion(file: []const u8, asset: []const u8) ?Version {
    const dot = std.mem.lastIndexOfScalar(u8, asset, '.') orelse return null;
    const stem = asset[0..dot];
    const ext = asset[dot..];
    if (file.len <= stem.len + 1 + ext.len) return null;
    if (!std.mem.startsWith(u8, file, stem) or file[stem.len] != '-' or !std.mem.endsWith(u8, file, ext)) return null;
    const tag = file[stem.len + 1 .. file.len - ext.len];
    if (tag.len == 0 or tag[0] != 'v') return null;
    return parseVersion(tag);
}

fn isPackage(file: []const u8, asset: []const u8) bool {
    return packageVersion(file, asset) != null;
}

/// Whether `file` is a package this updater downloaded for a release that is not newer than
/// `current`: one the user has installed already, or passed.
pub fn isStalePackage(file: []const u8, asset: []const u8, current: Version) bool {
    const version = packageVersion(file, asset) orelse return false;
    return !isNewer(version, current);
}

/// Deletes what earlier updates left on disk.
pub fn clean(io: std.Io, record: []const u8, current: Version) void {
    cleanDownloads(io, record, current);
    if (self_install.Place.ofThisProcess(io)) |place| place.clean(io);
}

/// Deletes the package that `record` names when it is of the running version or an older one, so
/// a download does not stay on disk after it was installed. Only that path is touched: to list
/// the Downloads folder, macOS asks the user for permission.
pub fn cleanDownloads(io: std.Io, record: []const u8, current: Version) void {
    const asset = assetName() orelse return;
    var buf: [700]u8 = undefined;
    const path = readRecord(io, record, &buf) orelse return;
    if (!isStalePackage(std.fs.path.basename(path), asset, current)) return;
    deletePackage(io, path);
    std.Io.Dir.cwd().deleteFile(io, record) catch {};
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
