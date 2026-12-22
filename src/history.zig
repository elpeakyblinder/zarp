const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const sanitize = @import("sanitize.zig");

/// The longest command that Zarp stores and runs again, in bytes. The shell integration does not
/// send a longer one: a cut command must never run.
pub const max_cmd_len = 1024;
/// Unique (command, folder) pairs that the file keeps.
pub const max_entries = 4000;

/// Keeps one copy of each text until the end. A palette holds slices of the rows that it shows, so
/// a row that leaves a list must stay readable. Memory grows only with new texts.
pub const StringPool = struct {
    arena: std.heap.ArenaAllocator,
    set: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(gpa: std.mem.Allocator) StringPool {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *StringPool) void {
        self.arena.deinit();
    }

    pub fn intern(self: *StringPool, text: []const u8) error{OutOfMemory}![]const u8 {
        if (self.set.getKey(text)) |known| return known;
        const alloc = self.arena.allocator();
        const copy = try alloc.dupe(u8, text);
        try self.set.put(alloc, copy, {});
        return copy;
    }
};

/// Takes the lock of a store that several Zarp processes write. Null when another one holds it
/// for longer than `wait_ms`. The system releases the lock of a process that dies.
pub fn lockStore(io: std.Io, path: []const u8, wait_ms: u32) ?std.Io.File {
    var waited: u32 = 0;
    while (true) : (waited += 5) {
        return std.Io.Dir.cwd().createFile(io, path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| {
            if (err != error.WouldBlock or waited >= wait_ms) return null;
            io.sleep(.fromMilliseconds(5), .awake) catch return null;
            continue;
        };
    }
}

pub const HistoryEntry = struct {
    cmd: []const u8,
    cwd: []const u8,
    count: u32 = 1,
    last_used_sec: i64 = 0,
};

pub const Suggestion = struct {
    cmd: []const u8,
    cwd: []const u8,
    score: i64,
    from_same_project: bool,
    count: u32,
};

pub const HistoryStore = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file_path: []u8,
    tmp_path: []u8,
    lock_path: []u8,
    /// Ordered by last use: the oldest is first.
    entries: std.ArrayList(HistoryEntry) = .empty,
    /// The texts of the entries, and of the ones that are gone.
    pool: StringPool,
    dirty: bool = false,
    /// The file as this process read or wrote it last. Another one means that another Zarp wrote.
    seen: ?FileMark = null,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !HistoryStore {
        const cfg_dir = try config.AppConfig.configDirPath(gpa, environ);
        defer gpa.free(cfg_dir);
        std.Io.Dir.cwd().createDirPath(io, cfg_dir) catch {};

        const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
        const file_path = try std.fmt.allocPrint(gpa, "{s}{s}history.tsv", .{ cfg_dir, sep });
        errdefer gpa.free(file_path);
        const tmp_path = try std.fmt.allocPrint(gpa, "{s}{s}history.tsv.tmp", .{ cfg_dir, sep });
        errdefer gpa.free(tmp_path);
        const lock_path = try std.fmt.allocPrint(gpa, "{s}{s}history.tsv.lock", .{ cfg_dir, sep });
        errdefer gpa.free(lock_path);

        var store = HistoryStore{
            .gpa = gpa,
            .io = io,
            .file_path = file_path,
            .tmp_path = tmp_path,
            .lock_path = lock_path,
            .pool = .init(gpa),
        };
        store.load(environ);
        return store;
    }

    pub fn initInMemory(io: std.Io, gpa: std.mem.Allocator) !HistoryStore {
        return .{
            .gpa = gpa,
            .io = io,
            .file_path = try gpa.dupe(u8, ""),
            .tmp_path = try gpa.dupe(u8, ""),
            .lock_path = try gpa.dupe(u8, ""),
            .pool = .init(gpa),
        };
    }

    pub fn deinit(self: *HistoryStore) void {
        if (self.dirty) self.save(1000);
        self.entries.deinit(self.gpa);
        self.pool.deinit();
        self.gpa.free(self.file_path);
        self.gpa.free(self.tmp_path);
        self.gpa.free(self.lock_path);
    }

    fn load(self: *HistoryStore, environ: *const std.process.Environ.Map) void {
        self.seen = self.fileMark();
        if (self.readFile()) |bytes| {
            defer self.gpa.free(bytes);
            var lines = std.mem.splitScalar(u8, withoutBom(bytes), '\n');
            while (lines.next()) |raw_line| {
                const row = parseRow(raw_line) orelse continue;
                // Credentials saved by an older version leave the file on the next save.
                if (sanitize.looksLikeSecret(row.cmd)) {
                    self.dirty = true;
                    continue;
                }
                self.append(row) catch continue;
            }
            self.sortAndTrim();
        } else |err| {
            // First run: seed seamlessly from existing PowerShell PSReadLine or Zsh history so
            // autocomplete already knows the user's frequent commands from day 1!
            if (err == error.FileNotFound) self.seedFromShellHistory(environ);
        }
    }

    fn readFile(self: *HistoryStore) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, self.file_path, self.gpa, .limited(16 * 1024 * 1024));
    }

    fn fileMark(self: *HistoryStore) ?FileMark {
        return FileMark.of(self.io, self.file_path);
    }

    fn seedFromShellHistory(self: *HistoryStore, environ: *const std.process.Environ.Map) void {
        var hist_path_buf: [512]u8 = undefined;
        const hist_path: []const u8 = if (builtin.os.tag == .windows) blk: {
            const appdata = environ.get("APPDATA") orelse return;
            break :blk std.fmt.bufPrint(&hist_path_buf, "{s}\\Microsoft\\Windows\\PowerShell\\PSReadLine\\ConsoleHost_history.txt", .{appdata}) catch return;
        } else blk: {
            const home = environ.get("HOME") orelse return;
            break :blk std.fmt.bufPrint(&hist_path_buf, "{s}/.zsh_history", .{home}) catch return;
        };

        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, hist_path, self.gpa, .limited(1024 * 1024)) catch return;
        defer self.gpa.free(bytes);

        var idx: i64 = 1;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, "\r \t");
            if (line.len < 2 or line.len > 220) continue;
            // Zsh writes a command of several lines with a backslash before each line break.
            if (line[line.len - 1] == '\\') continue;
            // Strip zsh extended history prefix `: 1700000000:0;cmd`
            if (std.mem.startsWith(u8, line, ": ")) {
                if (std.mem.indexOfScalar(u8, line, ';')) |semi| {
                    line = std.mem.trim(u8, line[semi + 1 ..], " \t");
                }
            }
            if (line.len < 2 or std.mem.indexOfScalar(u8, line, '\t') != null) continue;
            self.recordInternal(line, "", idx, false) catch continue;
            idx += 1;
        }
        if (self.entries.items.len > 0) self.save(100);
    }

    fn append(self: *HistoryStore, row: HistoryEntry) !void {
        var entry = row;
        entry.cmd = try self.pool.intern(row.cmd);
        entry.cwd = try self.pool.intern(row.cwd);
        try self.entries.append(self.gpa, entry);
    }

    fn sortAndTrim(self: *HistoryStore) void {
        std.mem.sort(HistoryEntry, self.entries.items, {}, usedBefore);
        const len = self.entries.items.len;
        if (len > max_entries) self.entries.replaceRangeAssumeCapacity(0, len - max_entries, &.{});
    }

    /// Stores a command as the last used one. Slices of entries that a caller holds stay readable,
    /// but a list that is on screen shows the change only after a new `query`.
    pub fn record(self: *HistoryStore, cmd_raw: []const u8, cwd_raw: []const u8, now_sec: i64) void {
        self.recordInternal(cmd_raw, cwd_raw, now_sec, true) catch {};
    }

    fn recordInternal(self: *HistoryStore, cmd_raw: []const u8, cwd_raw: []const u8, now_sec: i64, persist: bool) !void {
        const cmd = std.mem.trim(u8, cmd_raw, " \t\r\n");
        if (cmd.len < 2 or cmd.len > max_cmd_len) return;
        // Skip trivial exits / secrets
        if (std.ascii.eqlIgnoreCase(cmd, "exit") or std.ascii.eqlIgnoreCase(cmd, "clear") or std.ascii.eqlIgnoreCase(cmd, "cls")) return;
        // Control bytes break the TSV format, and a carriage return runs the command on accept.
        if (sanitize.hasControl(cmd)) return;
        // The file is plain text: a command that carries a credential is not stored.
        if (sanitize.looksLikeSecret(cmd)) return;

        var norm_buf: [512]u8 = undefined;
        const norm_len = if (cwd_raw.len > 0) git_info.normalizePath(cwd_raw, &norm_buf) else 0;
        const cwd = norm_buf[0..norm_len];
        if (sanitize.hasControl(cwd)) return;

        var entry: HistoryEntry = .{ .cmd = cmd, .cwd = cwd, .last_used_sec = now_sec };
        // Deduplicate by (cmd, cwd). The command moves to the end, as the last used one.
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.cmd, cmd) and pathsEqual(e.cwd, cwd)) {
                entry = e;
                entry.count +|= 1;
                entry.last_used_sec = @max(e.last_used_sec, now_sec);
                _ = self.entries.orderedRemove(i);
                break;
            }
        }
        // A full history loses the command that was not used for the longest time.
        if (self.entries.items.len >= max_entries) _ = self.entries.orderedRemove(0);
        try self.append(entry);
        self.dirty = true;
        if (persist) self.save(100);
    }

    /// Writes the history, with what another Zarp process wrote in the meantime. When that process
    /// has the lock for longer than `wait_ms`, the next save writes the entries.
    fn save(self: *HistoryStore, wait_ms: u32) void {
        if (self.file_path.len == 0) return;
        const lock = lockStore(self.io, self.lock_path, wait_ms) orelse return;
        defer lock.close(self.io);

        // A file that is there and cannot be read must not be replaced.
        const now = self.fileMark();
        if (now != null and !std.meta.eql(now, self.seen)) self.mergeFile() catch return;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for (self.entries.items) |e| {
            out.print(self.gpa, "{d}\t{d}\t{s}\t{s}\n", .{ e.last_used_sec, e.count, e.cwd, e.cmd }) catch return;
        }

        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.tmp_path, .data = out.items }) catch return;
        config.restrictToOwner(self.tmp_path, 0o600);
        std.Io.Dir.rename(.cwd(), self.tmp_path, .cwd(), self.file_path, self.io) catch {
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.file_path, .data = out.items }) catch return;
            config.restrictToOwner(self.file_path, 0o600);
        };
        self.seen = self.fileMark();
        self.dirty = false;
    }

    /// Adds the entries of the file to the ones in memory: the last use and the higher count win.
    fn mergeFile(self: *HistoryStore) !void {
        const bytes = try self.readFile();
        defer self.gpa.free(bytes);

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var known: std.StringHashMapUnmanaged(usize) = .empty;
        for (self.entries.items, 0..) |e, i| try known.put(arena.allocator(), try rowKey(arena.allocator(), e), i);

        var lines = std.mem.splitScalar(u8, withoutBom(bytes), '\n');
        while (lines.next()) |raw_line| {
            const row = parseRow(raw_line) orelse continue;
            if (sanitize.looksLikeSecret(row.cmd)) continue;
            const slot = try known.getOrPut(arena.allocator(), try rowKey(arena.allocator(), row));
            if (slot.found_existing) {
                const mine = &self.entries.items[slot.value_ptr.*];
                mine.count = @max(mine.count, row.count);
                mine.last_used_sec = @max(mine.last_used_sec, row.last_used_sec);
            } else {
                slot.value_ptr.* = self.entries.items.len;
                try self.append(row);
            }
        }
        self.sortAndTrim();
    }

    /// Queries top ranked autocomplete / history matches for `query` in `active_cwd`.
    /// - `prefix_only`: true for inline live autocomplete while typing; false for `Ctrl+R` fuzzy picker.
    /// - `project_only`: true to restrict results exclusively to `active_cwd`.
    pub fn query(
        self: *const HistoryStore,
        q_raw: []const u8,
        active_cwd_raw: []const u8,
        prefix_only: bool,
        project_only: bool,
        out: []Suggestion,
    ) usize {
        const q = std.mem.trimStart(u8, q_raw, " \t");
        if (prefix_only and q.len == 0) return 0;

        var norm_buf: [512]u8 = undefined;
        const norm_len = if (active_cwd_raw.len > 0) git_info.normalizePath(active_cwd_raw, &norm_buf) else 0;
        const active_cwd = norm_buf[0..norm_len];

        var count: usize = 0;

        for (self.entries.items) |e| {
            // Skip exact identical match in inline mode (nothing left to autocomplete)
            if (prefix_only and std.ascii.eqlIgnoreCase(e.cmd, q)) continue;

            const same_proj = active_cwd.len > 0 and e.cwd.len > 0 and pathsEqual(e.cwd, active_cwd);
            if (project_only and !same_proj) continue;

            var match_bonus: i64 = 0;
            if (q.len == 0) {
                match_bonus = 100;
            } else if (startsWithIgnoreCase(e.cmd, q)) {
                match_bonus = 1000;
            } else if (!prefix_only and containsIgnoreCase(e.cmd, q)) {
                match_bonus = 400;
            } else {
                continue;
            }

            const proj_bonus: i64 = if (same_proj) 2000 else 0;
            const freq_bonus: i64 = @min(@as(i64, @intCast(e.count)) * 40, 800);
            const recency_bonus: i64 = @divTrunc(e.last_used_sec, 600); // gentle recency tie-break
            const score = proj_bonus + match_bonus + freq_bonus + @mod(recency_bonus, 500);

            // Deduplicate identical command strings across different cwds, keeping highest score
            var dup_idx: ?usize = null;
            for (0..count) |i| {
                if (std.mem.eql(u8, out[i].cmd, e.cmd)) {
                    dup_idx = i;
                    break;
                }
            }
            if (dup_idx) |di| {
                if (score > out[di].score) {
                    out[di] = .{
                        .cmd = e.cmd,
                        .cwd = e.cwd,
                        .score = score,
                        .from_same_project = same_proj,
                        .count = e.count,
                    };
                    sortDescending(out[0..count]);
                }
                continue;
            }

            const cand = Suggestion{
                .cmd = e.cmd,
                .cwd = e.cwd,
                .score = score,
                .from_same_project = same_proj,
                .count = e.count,
            };

            if (count < out.len) {
                out[count] = cand;
                count += 1;
                sortDescending(out[0..count]);
            } else if (score > out[count - 1].score) {
                out[count - 1] = cand;
                sortDescending(out[0..count]);
            }
        }
        return count;
    }
};

/// What tells one version of a file from another. Each save makes a new file.
pub const FileMark = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: i96,

    pub fn of(io: std.Io, path: []const u8) ?FileMark {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds };
    }
};

fn withoutBom(bytes: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
}

/// One line of the file: `time<TAB>uses<TAB>folder<TAB>command`.
fn parseRow(raw_line: []const u8) ?HistoryEntry {
    const line = std.mem.trim(u8, raw_line, "\r ");
    if (line.len == 0) return null;
    var parts = std.mem.splitScalar(u8, line, '\t');
    const ts_s = parts.next() orelse return null;
    const cnt_s = parts.next() orelse return null;
    const cwd_s = parts.next() orelse return null;
    const cmd_s = parts.rest();
    // A stored command with control bytes would run on accept: drop it.
    if (cmd_s.len == 0 or cmd_s.len > max_cmd_len or sanitize.hasControl(cmd_s)) return null;
    return .{
        .cmd = cmd_s,
        .cwd = cwd_s,
        .count = std.fmt.parseInt(u32, cnt_s, 10) catch 1,
        .last_used_sec = std.fmt.parseInt(i64, ts_s, 10) catch 0,
    };
}

/// One text for the same command in the same folder (see `pathsEqual`).
fn rowKey(alloc: std.mem.Allocator, e: HistoryEntry) ![]const u8 {
    const key = try std.fmt.allocPrint(alloc, "{s}\t{s}", .{ e.cwd, e.cmd });
    if (builtin.os.tag == .windows) {
        for (key[0..e.cwd.len]) |*ch| ch.* = std.ascii.toLower(ch.*);
    }
    return key;
}

fn usedBefore(_: void, a: HistoryEntry, b: HistoryEntry) bool {
    return a.last_used_sec < b.last_used_sec;
}

fn sortDescending(items: []Suggestion) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const cur = items[i];
        var j = i;
        while (j > 0 and items[j - 1].score < cur.score) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = cur;
    }
}

fn pathsEqual(a: []const u8, b: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (prefix.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
