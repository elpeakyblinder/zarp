//! Puts a new version of Zarp in the place of the running one, and starts it.
//!
//! The new version waits in the folder `.zarp-update` next to the running one, so on the same
//! disk: a rename moves it into place, and there is never half of a copied file. `updater.zig`
//! checked the signature of what comes here. It also has to run once and say its version before
//! the user can install it.
//!
//! macOS changes one `Zarp.app` for the other in a single step. Windows does not overwrite a
//! program that runs, but it can give it another name: `zarp.exe` becomes `zarp.old-<time>.exe`,
//! and gets its name back when the new one cannot take it. The next start deletes what stayed.

const std = @import("std");
const builtin = @import("builtin");

const Dir = std.Io.Dir;
const is_windows = builtin.os.tag == .windows;
const is_macos = builtin.os.tag == .macos;
const alloc = std.heap.page_allocator;

/// The package of a release that Zarp can install by itself, if there is one for this system.
pub const package_name: ?[]const u8 = switch (builtin.os.tag) {
    .windows => if (builtin.cpu.arch == .x86_64) "zarp-windows-x86_64.zip" else null,
    .macos => if (builtin.cpu.arch == .aarch64) "zarp-macos-arm64.tar.gz" else null,
    else => null,
};

/// What takes the place of the running version, as it is in the package, and what runs in it.
const content = if (is_windows) "zarp.exe" else "Zarp.app";
const program = if (is_windows) content else content ++ "/Contents/MacOS/zarp";

/// The folder of a package that was not checked to its end.
const unpacked = "unpacked";

pub const Path = struct {
    buf: [700]u8 = undefined,
    len: usize = 0,

    /// The parts, joined with the separator of the system.
    fn join(parts: []const []const u8) ?Path {
        var out: Path = .{};
        for (parts, 0..) |part, i| {
            const gap = @intFromBool(i > 0);
            if (out.len + gap + part.len > out.buf.len) return null;
            if (gap == 1) out.buf[out.len] = std.fs.path.sep;
            @memcpy(out.buf[out.len + gap ..][0..part.len], part);
            out.len += gap + part.len;
        }
        return out;
    }

    pub fn slice(self: *const Path) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Where a Zarp is, and where its next version waits.
pub const Place = struct {
    /// What is replaced: the `.exe` on Windows, the whole `.app` on macOS.
    installed: Path = .{},
    stage: Path = .{},

    /// The place of this process. Null when it cannot replace itself: a program that is not in a
    /// `.app` on macOS, or a system that has no package.
    pub fn ofThisProcess(io: std.Io) ?Place {
        if (package_name == null) return null;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = std.process.executablePath(io, &buf) catch return null;
        return of(buf[0..len]);
    }

    /// The place of the Zarp whose program is `exe`.
    pub fn of(exe: []const u8) ?Place {
        const installed = if (is_windows) exe else bundleOf(exe) orelse return null;
        const folder = std.fs.path.dirname(installed) orelse return null;
        return .{
            .installed = Path.join(&.{installed}) orelse return null,
            .stage = Path.join(&.{ folder, ".zarp-update" }) orelse return null,
        };
    }

    fn inStage(self: *const Place, name: []const u8) ?Path {
        return .join(&.{ self.stage.slice(), name });
    }

    /// Makes an empty folder for the new version, and gives the path for its package. Null when
    /// the user of this Zarp may not write where it is installed.
    pub fn prepare(self: *const Place, io: std.Io) ?Path {
        if (!is_windows) Dir.cwd().access(io, self.installed.slice(), .{ .write = true }) catch return null;
        self.discard(io);
        Dir.cwd().createDir(io, self.stage.slice(), .default_dir) catch return null;
        return self.inStage(package_name orelse return null);
    }

    /// Deletes the folder of the new version.
    pub fn discard(self: *const Place, io: std.Io) void {
        Dir.cwd().deleteTree(io, self.stage.slice()) catch {};
    }

    /// Unpacks `package` and keeps what is in it only if it runs on this computer and says that
    /// it is `version`. Its last name comes after that, so `swap` finds a whole version or none.
    pub fn unpack(self: *const Place, io: std.Io, package: []const u8, version: []const u8) bool {
        const folder = self.inStage(unpacked) orelse return false;
        Dir.cwd().createDir(io, folder.slice(), .default_dir) catch return false;
        if (!extract(io, package, folder.slice())) return false;

        const exe = Path.join(&.{ folder.slice(), program }) orelse return false;
        if (!saysVersion(io, exe.slice(), version)) return false;
        const from = Path.join(&.{ folder.slice(), content }) orelse return false;
        const to = self.inStage(content) orelse return false;
        return move(io, from.slice(), to.slice());
    }

    /// Puts the new version in the place of the running one. After `false` the running one is
    /// where it was.
    pub fn swap(self: *const Place, io: std.Io) bool {
        const new = self.inStage(content) orelse return false;
        if (is_macos) {
            const from = std.posix.toPosixPath(new.slice()) catch return false;
            const to = std.posix.toPosixPath(self.installed.slice()) catch return false;
            const cwd = std.posix.AT.FDCWD;
            return std.c.renameatx_np(cwd, &from, cwd, &to, .{ .SWAP = true }) == 0;
        }
        var name_buf: [64]u8 = undefined;
        const exe = self.installed.slice();
        const now = @divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms);
        const suffix = std.fmt.bufPrint(&name_buf, old_mark ++ "{d}" ++ exe_extension, .{now}) catch return false;
        const folder = std.fs.path.dirname(exe) orelse return false;
        var old = Path.join(&.{ folder, stem(exe) }) orelse return false;
        if (old.len + suffix.len > old.buf.len) return false;
        @memcpy(old.buf[old.len..][0..suffix.len], suffix);
        old.len += suffix.len;

        if (!move(io, exe, old.slice())) return false;
        if (move(io, new.slice(), exe)) return true;
        _ = move(io, old.slice(), exe);
        return false;
    }

    /// Starts the version that is installed now.
    pub fn start(self: *const Place, io: std.Io) void {
        if (is_macos) {
            // `-n`: without it macOS brings this process to the front, which is about to end.
            const result = std.process.run(alloc, io, .{ .argv = &.{ "/usr/bin/open", "-n", self.installed.slice() } }) catch return;
            alloc.free(result.stdout);
            alloc.free(result.stderr);
            return;
        }
        _ = std.process.spawn(io, .{
            .argv = &.{self.installed.slice()},
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return;
    }

    /// Deletes what an update left: its folder, and on Windows the version that it replaced. That
    /// one may still be closing, so this waits for it a little.
    pub fn clean(self: *const Place, io: std.Io) void {
        self.discard(io);
        if (!is_windows) return;
        const exe = self.installed.slice();
        var folder = Dir.cwd().openDir(io, std.fs.path.dirname(exe) orelse return, .{ .iterate = true }) catch return;
        defer folder.close(io);
        var files = folder.iterate();
        while (files.next(io) catch return) |file| {
            if (!isReplaced(file.name, exe)) continue;
            var tries: u8 = 0;
            while (tries < 50) : (tries += 1) {
                if (folder.deleteFile(io, file.name)) |_| break else |_| {}
                io.sleep(.fromMilliseconds(100), .awake) catch return;
            }
        }
    }
};

/// `/Applications/Zarp.app` of `/Applications/Zarp.app/Contents/MacOS/zarp`.
fn bundleOf(exe: []const u8) ?[]const u8 {
    const inside = "/Contents/MacOS";
    const folder = std.fs.path.dirname(exe) orelse return null;
    if (!std.mem.endsWith(u8, folder, ".app" ++ inside)) return null;
    return folder[0 .. folder.len - inside.len];
}

const old_mark = ".old-";
const exe_extension = ".exe";

fn stem(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    return if (std.ascii.endsWithIgnoreCase(name, exe_extension)) name[0 .. name.len - exe_extension.len] else name;
}

/// Whether `name` is one that an update gave to a replaced `exe`: `zarp.old-1766966400000.exe`.
/// `install.ps1` uses the same names.
pub fn isReplaced(name: []const u8, exe: []const u8) bool {
    const own = stem(exe);
    const base = stem(name);
    if (base.len == name.len or !std.ascii.startsWithIgnoreCase(base, own)) return false;
    const rest = base[own.len..];
    if (rest.len <= old_mark.len or !std.mem.startsWith(u8, rest, old_mark)) return false;
    for (rest[old_mark.len..]) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

/// Unpacks a `.zip` on Windows and a `.tar.gz` elsewhere into the empty folder `into`.
fn extract(io: std.Io, package: []const u8, into: []const u8) bool {
    if (is_windows) return unzip(io, package, into);
    const result = std.process.run(alloc, io, .{
        .argv = &.{ "/usr/bin/tar", "-xzf", package, "-C", into },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return false;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    return result.term.success();
}

pub fn unzip(io: std.Io, package: []const u8, into: []const u8) bool {
    var folder = Dir.cwd().openDir(io, into, .{}) catch return false;
    defer folder.close(io);
    const file = Dir.cwd().openFile(io, package, .{}) catch return false;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    std.zip.extract(folder, &reader, .{ .allow_backslashes = true }) catch return false;
    return true;
}

/// Whether `exe` runs on this computer and says that it is `version`.
fn saysVersion(io: std.Io, exe: []const u8, version: []const u8) bool {
    const result = std.process.run(alloc, io, .{
        .argv = &.{ exe, "--version" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(16 * 1024),
        // The first run of a new program can wait for the antivirus.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    }) catch return false;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (!result.term.success()) return false;
    const said = std.mem.trimEnd(u8, result.stdout, "\r\n");
    return std.mem.startsWith(u8, said, version_prefix) and std.mem.eql(u8, said[version_prefix.len..], version);
}

/// What `zarp --version` prints before the version.
pub const version_prefix = "zarp ";

/// Gives a file another name on the same disk.
fn move(io: std.Io, from: []const u8, to: []const u8) bool {
    if (!is_windows) {
        Dir.rename(.cwd(), from, .cwd(), to, io) catch return false;
        return true;
    }
    // Not `Dir.rename`: it opens the file for writing, which Windows refuses for a program that
    // runs.
    var from_buf: [701]u16 = undefined;
    var to_buf: [701]u16 = undefined;
    const from_w = wide(from, &from_buf) orelse return false;
    const to_w = wide(to, &to_buf) orelse return false;
    // An antivirus that reads a new file holds it for a moment.
    var tries: u8 = 0;
    while (tries < 20) : (tries += 1) {
        if (win.MoveFileExW(from_w, to_w, 0) != 0) return true;
        io.sleep(.fromMilliseconds(100), .awake) catch return false;
    }
    return false;
}

fn wide(path: []const u8, buf: *[701]u16) ?[*:0]const u16 {
    if (path.len >= buf.len) return null;
    const len = std.unicode.wtf8ToWtf16Le(buf, path) catch return null;
    buf[len] = 0;
    return buf[0..len :0].ptr;
}

const win = struct {
    extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) i32;
};
