const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const sanitize = @import("sanitize.zig");

pub const HistoryEntry = struct {
    cmd: []u8,
    cwd: []u8,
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
    entries: std.ArrayList(HistoryEntry) = .empty,
    dirty: bool = false,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !HistoryStore {
        const cfg_dir = try config.AppConfig.configDirPath(gpa, environ);
        defer gpa.free(cfg_dir);
        std.Io.Dir.cwd().createDirPath(io, cfg_dir) catch {};

        const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
        const file_path = try std.fmt.allocPrint(gpa, "{s}{s}history.tsv", .{ cfg_dir, sep });
        errdefer gpa.free(file_path);
        const tmp_path = try std.fmt.allocPrint(gpa, "{s}{s}history.tsv.tmp", .{ cfg_dir, sep });
        errdefer gpa.free(tmp_path);

        var store = HistoryStore{
            .gpa = gpa,
            .io = io,
            .file_path = file_path,
            .tmp_path = tmp_path,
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
        };
    }

    pub fn deinit(self: *HistoryStore) void {
        if (self.dirty and self.file_path.len > 0) self.saveAtomic();
        for (self.entries.items) |e| {
            self.gpa.free(e.cmd);
            self.gpa.free(e.cwd);
        }
        self.entries.deinit(self.gpa);
        self.gpa.free(self.file_path);
        self.gpa.free(self.tmp_path);
    }

    fn load(self: *HistoryStore, environ: *const std.process.Environ.Map) void {
        if (std.Io.Dir.cwd().readFileAlloc(self.io, self.file_path, self.gpa, .limited(2 * 1024 * 1024))) |bytes| {
            defer self.gpa.free(bytes);
            const clean = if (bytes.len >= 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF)
                bytes[3..]
            else
                bytes;
            var lines = std.mem.splitScalar(u8, clean, '\n');
            while (lines.next()) |raw_line| {
                const line = std.mem.trim(u8, raw_line, "\r ");
                if (line.len == 0) continue;
                var parts = std.mem.splitScalar(u8, line, '\t');
                const ts_s = parts.next() orelse continue;
                const cnt_s = parts.next() orelse continue;
                const cwd_s = parts.next() orelse continue;
                const cmd_s = parts.rest();
                // A stored command with control bytes would run on accept: drop it.
                if (cmd_s.len == 0 or sanitize.hasControl(cmd_s)) continue;
                // Credentials saved by an older version leave the file on the next save.
                if (sanitize.looksLikeSecret(cmd_s)) {
                    self.dirty = true;
                    continue;
                }
                const ts = std.fmt.parseInt(i64, ts_s, 10) catch 0;
                const cnt = std.fmt.parseInt(u32, cnt_s, 10) catch 1;
                self.insertRaw(cmd_s, cwd_s, cnt, ts) catch continue;
            }
            return;
        } else |_| {}

        // First run: seed seamlessly from existing PowerShell PSReadLine or Zsh history so autocomplete
        // already knows the user's frequent commands from day 1!
        self.seedFromShellHistory(environ);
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
        if (self.entries.items.len > 0) {
            self.saveAtomic();
        }
    }

    fn insertRaw(self: *HistoryStore, cmd: []const u8, cwd: []const u8, count: u32, ts: i64) !void {
        const c_dup = try self.gpa.dupe(u8, cmd);
        errdefer self.gpa.free(c_dup);
        const d_dup = try self.gpa.dupe(u8, cwd);
        errdefer self.gpa.free(d_dup);
        try self.entries.append(self.gpa, .{
            .cmd = c_dup,
            .cwd = d_dup,
            .count = count,
            .last_used_sec = ts,
        });
    }

    pub fn record(self: *HistoryStore, cmd_raw: []const u8, cwd_raw: []const u8, now_sec: i64) void {
        self.recordInternal(cmd_raw, cwd_raw, now_sec, true) catch {};
    }

    fn recordInternal(self: *HistoryStore, cmd_raw: []const u8, cwd_raw: []const u8, now_sec: i64, persist: bool) !void {
        const cmd = std.mem.trim(u8, cmd_raw, " \t\r\n");
        if (cmd.len < 2 or cmd.len > 256) return;
        // Skip trivial exits / secrets
        if (std.ascii.eqlIgnoreCase(cmd, "exit") or std.ascii.eqlIgnoreCase(cmd, "clear") or std.ascii.eqlIgnoreCase(cmd, "cls")) return;
        // Control bytes break the TSV format, and a carriage return runs the command on accept.
        if (sanitize.hasControl(cmd)) return;
        // The file is plain text: a command that carries a credential is not stored.
        if (sanitize.looksLikeSecret(cmd)) return;

        var norm_buf: [512]u8 = undefined;
        const norm_len = if (cwd_raw.len > 0) git_info.normalizePath(cwd_raw, &norm_buf) else 0;
        const cwd = norm_buf[0..norm_len];

        // Deduplicate by (cmd, cwd)
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.cmd, cmd) and pathsEqual(e.cwd, cwd)) {
                e.count +|= 1;
                if (now_sec > e.last_used_sec) e.last_used_sec = now_sec;
                self.dirty = true;
                if (persist) self.saveAtomic();
                return;
            }
        }

        // Cap total stored history at 4000 unique (cmd, cwd) pairs
        if (self.entries.items.len >= 4000) {
            const old = self.entries.orderedRemove(0);
            self.gpa.free(old.cmd);
            self.gpa.free(old.cwd);
        }

        try self.insertRaw(cmd, cwd, 1, now_sec);
        self.dirty = true;
        if (persist) self.saveAtomic();
    }

    pub fn saveAtomic(self: *HistoryStore) void {
        if (self.file_path.len == 0) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);

        var line_buf: [1024]u8 = undefined;
        for (self.entries.items) |e| {
            const line = std.fmt.bufPrint(&line_buf, "{d}\t{d}\t{s}\t{s}\n", .{ e.last_used_sec, e.count, e.cwd, e.cmd }) catch continue;
            out.appendSlice(self.gpa, line) catch return;
        }

        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.tmp_path, .data = out.items }) catch return;
        config.restrictToOwner(self.tmp_path, 0o600);
        std.Io.Dir.rename(.cwd(), self.tmp_path, .cwd(), self.file_path, self.io) catch {
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.file_path, .data = out.items }) catch return;
            config.restrictToOwner(self.file_path, 0o600);
        };
        self.dirty = false;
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
