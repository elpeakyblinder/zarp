const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const history = @import("history.zig");
const sanitize = @import("sanitize.zig");

pub const CommandSource = enum {
    pinned_project,
    pinned_global,
    /// From the `.zarp-commands` file of the repository: whoever wrote the repository chose it.
    repo_file,
    detected_venv,
    detected_python,
    detected_node,
    detected_deno,
    detected_zig,
    detected_docker,

    pub fn badge(self: CommandSource) []const u8 {
        return switch (self) {
            .pinned_project => "pin",
            .pinned_global => "global",
            .repo_file => "repo",
            .detected_venv => "venv",
            .detected_python => "py",
            .detected_node => "node",
            .detected_deno => "deno",
            .detected_zig => "zig",
            .detected_docker => "docker",
        };
    }

    pub fn isPinned(self: CommandSource) bool {
        return self == .pinned_project or self == .pinned_global;
    }
};

pub const PinnedCommand = struct {
    project_key: []const u8, // repo/folder baseName (cross-platform Windows <-> macOS!) or "*"
    label: []const u8, // optional short alias like "api" or "migrate"
    cmd: []const u8,
};

pub const DetectedCommand = struct {
    label: []const u8,
    cmd: []const u8,
    source: CommandSource,
};

pub const PaletteItem = struct {
    label: []const u8,
    cmd: []const u8,
    source: CommandSource,
    score: i64,
};

pub const VenvInfo = struct {
    found: bool = false,
    dir_name: [32]u8 = undefined,
    dir_name_len: usize = 0,
    activate_cmd: [96]u8 = undefined,
    activate_cmd_len: usize = 0,
    python_bin: [96]u8 = undefined,
    python_bin_len: usize = 0,

    pub fn nameSlice(self: *const VenvInfo) []const u8 {
        return self.dir_name[0..self.dir_name_len];
    }

    pub fn activateSlice(self: *const VenvInfo) []const u8 {
        return self.activate_cmd[0..self.activate_cmd_len];
    }

    pub fn pythonSlice(self: *const VenvInfo) []const u8 {
        return self.python_bin[0..self.python_bin_len];
    }
};

pub const ProjectCommandStore = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file_path: []u8,
    tmp_path: []u8,
    lock_path: []u8,
    /// The texts of all rows, also of the ones that are gone: a palette can still show them.
    pool: history.StringPool,
    pinned: std.ArrayList(PinnedCommand) = .empty,
    /// The file as this process read or wrote it last. Another one means that another Zarp wrote.
    seen: ?history.FileMark = null,

    // Cached auto-detected commands + venv info for the active project directory
    cached_dir: [512]u8 = undefined,
    cached_dir_len: usize = 0,
    cached_venv: VenvInfo = .{},
    detected: std.ArrayList(DetectedCommand) = .empty,
    /// Goes up when `detected` or `cached_venv` changed: an open palette must query again.
    generation: u32 = 0,
    /// The state of the files that detection reads, and when to look at them again.
    cached_marks: DirMarks = .{},
    next_check_ms: i64 = 0,

    pub fn init(io: std.Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !ProjectCommandStore {
        const cfg_dir = try config.AppConfig.configDirPath(gpa, environ);
        defer gpa.free(cfg_dir);
        std.Io.Dir.cwd().createDirPath(io, cfg_dir) catch {};

        const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
        const file_path = try std.fmt.allocPrint(gpa, "{s}{s}commands.tsv", .{ cfg_dir, sep });
        errdefer gpa.free(file_path);
        const tmp_path = try std.fmt.allocPrint(gpa, "{s}{s}commands.tsv.tmp", .{ cfg_dir, sep });
        errdefer gpa.free(tmp_path);
        const lock_path = try std.fmt.allocPrint(gpa, "{s}{s}commands.tsv.lock", .{ cfg_dir, sep });
        errdefer gpa.free(lock_path);

        var store = ProjectCommandStore{
            .gpa = gpa,
            .io = io,
            .file_path = file_path,
            .tmp_path = tmp_path,
            .lock_path = lock_path,
            .pool = .init(gpa),
        };
        store.load();
        return store;
    }

    pub fn initInMemory(io: std.Io, gpa: std.mem.Allocator) !ProjectCommandStore {
        return .{
            .gpa = gpa,
            .io = io,
            .file_path = try gpa.dupe(u8, ""),
            .tmp_path = try gpa.dupe(u8, ""),
            .lock_path = try gpa.dupe(u8, ""),
            .pool = .init(gpa),
        };
    }

    pub fn deinit(self: *ProjectCommandStore) void {
        self.pinned.deinit(self.gpa);
        self.detected.deinit(self.gpa);
        self.pool.deinit();
        self.gpa.free(self.file_path);
        self.gpa.free(self.tmp_path);
        self.gpa.free(self.lock_path);
    }

    pub fn projectKeyForDir(dir: []const u8) []const u8 {
        if (dir.len == 0) return "*";
        const bn = git_info.baseName(dir);
        if (bn.len == 0 or std.mem.eql(u8, bn, "shell")) return "*";
        return bn;
    }

    fn keysEqual(a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }

    fn load(self: *ProjectCommandStore) void {
        self.readPins() catch {};
    }

    /// Reads the pins from the file, in place of the ones in memory.
    fn readPins(self: *ProjectCommandStore) !void {
        const mark = history.FileMark.of(self.io, self.file_path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, self.file_path, self.gpa, .limited(4 * 1024 * 1024));
        defer self.gpa.free(bytes);

        const clean = if (bytes.len >= 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF)
            bytes[3..]
        else
            bytes;

        self.pinned.clearRetainingCapacity();
        var lines = std.mem.splitScalar(u8, clean, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, "\r ");
            if (line.len == 0) continue;
            var parts = std.mem.splitScalar(u8, line, '\t');
            const key = parts.next() orelse continue;
            const label = parts.next() orelse continue;
            const cmd = parts.rest();
            if (cmd.len == 0) continue;
            self.appendPinnedRaw(key, label, cmd) catch continue;
        }
        self.seen = mark;
    }

    fn appendPinnedRaw(self: *ProjectCommandStore, key: []const u8, label: []const u8, cmd: []const u8) !void {
        try self.pinned.append(self.gpa, .{
            .project_key = try self.pool.intern(key),
            .label = try self.pool.intern(label),
            .cmd = try self.pool.intern(cmd),
        });
    }

    const Edit = struct { lock: ?std.Io.File, save: bool };

    /// Before a change: takes the lock and the pins that another Zarp process saved, so that the
    /// save does not lose them. `save` is false when the file cannot be written safely.
    fn beginEdit(self: *ProjectCommandStore) Edit {
        if (self.file_path.len == 0) return .{ .lock = null, .save = false };
        const lock = history.lockStore(self.io, self.lock_path, 500) orelse return .{ .lock = null, .save = false };
        const now = history.FileMark.of(self.io, self.file_path);
        if (now != null and !std.meta.eql(now, self.seen)) {
            self.readPins() catch return .{ .lock = lock, .save = false };
        }
        return .{ .lock = lock, .save = true };
    }

    fn endEdit(self: *ProjectCommandStore, e: Edit) void {
        if (e.save) self.save();
        if (e.lock) |lock| lock.close(self.io);
    }

    fn save(self: *ProjectCommandStore) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for (self.pinned.items) |p| {
            out.print(self.gpa, "{s}\t{s}\t{s}\n", .{ p.project_key, p.label, p.cmd }) catch return;
        }

        std.Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = self.tmp_path,
            .data = out.items,
        }) catch return;
        std.Io.Dir.rename(.cwd(), self.tmp_path, .cwd(), self.file_path, self.io) catch {
            std.Io.Dir.cwd().writeFile(self.io, .{
                .sub_path = self.file_path,
                .data = out.items,
            }) catch {};
        };
        self.seen = history.FileMark.of(self.io, self.file_path);
    }

    pub fn isPinned(self: *const ProjectCommandStore, dir: []const u8, cmd: []const u8) bool {
        const key = projectKeyForDir(dir);
        const clean = std.mem.trim(u8, cmd, " \t\r\n");
        for (self.pinned.items) |p| {
            if ((keysEqual(p.project_key, key) or std.mem.eql(u8, p.project_key, "*")) and std.mem.eql(u8, p.cmd, clean)) {
                return true;
            }
        }
        return false;
    }

    /// Pins a command (with optional short alias label) to the project for `dir`.
    /// If already pinned, updates its label. Saves atomically.
    pub fn pin(self: *ProjectCommandStore, dir: []const u8, raw_label: []const u8, raw_cmd: []const u8) void {
        const clean_cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
        // Control bytes break the TSV format, and a carriage return runs the command on accept.
        if (clean_cmd.len == 0 or sanitize.hasControl(clean_cmd)) return;
        const trimmed_lbl = std.mem.trim(u8, raw_label, " \t\r\n");
        const clean_lbl = if (sanitize.hasControl(trimmed_lbl)) "" else trimmed_lbl;
        const key = projectKeyForDir(dir);
        const edit = self.beginEdit();
        defer self.endEdit(edit);

        for (self.pinned.items) |*p| {
            if (keysEqual(p.project_key, key) and std.mem.eql(u8, p.cmd, clean_cmd)) {
                if (clean_lbl.len > 0) p.label = self.pool.intern(clean_lbl) catch return;
                return;
            }
        }
        self.appendPinnedRaw(key, clean_lbl, clean_cmd) catch return;
    }

    pub fn unpin(self: *ProjectCommandStore, dir: []const u8, raw_cmd: []const u8) bool {
        const clean_cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
        const key = projectKeyForDir(dir);
        const edit = self.beginEdit();
        defer self.endEdit(edit);
        for (self.pinned.items, 0..) |p, i| {
            if ((keysEqual(p.project_key, key) or std.mem.eql(u8, p.project_key, "*")) and std.mem.eql(u8, p.cmd, clean_cmd)) {
                _ = self.pinned.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn togglePin(self: *ProjectCommandStore, dir: []const u8, raw_cmd: []const u8) bool {
        if (self.unpin(dir, raw_cmd)) return false;
        self.pin(dir, "", raw_cmd);
        return true;
    }

    /// Scans `dir` (cached per directory, zero subprocesses) for Python `.venv`, FastAPI/Uvicorn,
    /// Alembic, Django, Pytest, `package.json` scripts, `deno.json` tasks, `build.zig`, and Compose.
    /// Scans again when one of these files changed: it looks at them every `recheck_ms`.
    /// After it, an open palette whose rows come from another `generation` must query again.
    pub fn ensureDetectedForDir(self: *ProjectCommandStore, dir: []const u8) *const VenvInfo {
        if (dir.len == 0) {
            if (self.cached_dir_len > 0) self.generation +%= 1;
            self.cached_dir_len = 0;
            self.cached_venv = .{};
            self.detected.clearRetainingCapacity();
            return &self.cached_venv;
        }
        const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.awake.now(self.io).nanoseconds, std.time.ns_per_ms));
        const same_dir = self.cached_dir_len > 0 and git_info.pathsEqual(self.cached_dir[0..self.cached_dir_len], dir);
        if (same_dir and now_ms < self.next_check_ms) return &self.cached_venv;
        self.next_check_ms = now_ms + recheck_ms;
        const marks = DirMarks.of(self.io, dir);
        if (same_dir and std.meta.eql(marks, self.cached_marks)) return &self.cached_venv;

        self.cached_marks = marks;
        self.generation +%= 1;
        const n = @min(dir.len, self.cached_dir.len);
        @memcpy(self.cached_dir[0..n], dir[0..n]);
        self.cached_dir_len = n;
        self.detected.clearRetainingCapacity();
        self.cached_venv = detectVenv(self.io, dir);

        const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";

        // 1. Python .venv + FastAPI / Uvicorn / Alembic / Django / Pytest
        if (self.cached_venv.found) {
            var lbl_buf: [48]u8 = undefined;
            const lbl = std.fmt.bufPrint(&lbl_buf, "Activate {s}", .{self.cached_venv.nameSlice()}) catch "Activate venv";
            self.addDetected(lbl, self.cached_venv.activateSlice(), .detected_venv);
        }

        const has_app_main = fileExists(self.io, dir, "app", "main.py");
        const has_root_main = fileExistsDirect(self.io, dir, "main.py");
        const has_pyproject = fileExistsDirect(self.io, dir, "pyproject.toml");
        const has_reqs = fileExistsDirect(self.io, dir, "requirements.txt");
        const is_python_proj = self.cached_venv.found or has_pyproject or has_reqs or has_app_main;

        if (is_python_proj) {
            if (has_app_main) {
                var uvi_buf: [220]u8 = undefined;
                const uvi_cmd = if (self.cached_venv.found)
                    std.fmt.bufPrint(&uvi_buf, "{s} -m uvicorn app.main:app --reload", .{self.cached_venv.pythonSlice()}) catch "uvicorn app.main:app --reload"
                else
                    "uvicorn app.main:app --reload";
                self.addDetected("FastAPI dev (app.main)", uvi_cmd, .detected_python);
            } else if (has_root_main) {
                var uvi_buf: [220]u8 = undefined;
                const uvi_cmd = if (self.cached_venv.found)
                    std.fmt.bufPrint(&uvi_buf, "{s} -m uvicorn main:app --reload", .{self.cached_venv.pythonSlice()}) catch "uvicorn main:app --reload"
                else
                    "uvicorn main:app --reload";
                self.addDetected("FastAPI dev (main)", uvi_cmd, .detected_python);
            }

            if (fileExistsDirect(self.io, dir, "alembic.ini")) {
                var alb_buf: [200]u8 = undefined;
                const alb_cmd = if (self.cached_venv.found)
                    std.fmt.bufPrint(&alb_buf, "{s} -m alembic upgrade head", .{self.cached_venv.pythonSlice()}) catch "alembic upgrade head"
                else
                    "alembic upgrade head";
                self.addDetected("Alembic migrate", alb_cmd, .detected_python);
            }

            if (fileExistsDirect(self.io, dir, "manage.py")) {
                var dj_buf: [200]u8 = undefined;
                const dj_cmd = if (self.cached_venv.found)
                    std.fmt.bufPrint(&dj_buf, "{s} manage.py runserver", .{self.cached_venv.pythonSlice()}) catch "python manage.py runserver"
                else
                    "python manage.py runserver";
                self.addDetected("Django runserver", dj_cmd, .detected_python);
            }

            if (fileExistsDirect(self.io, dir, "pytest.ini") or dirExistsDirect(self.io, dir, "tests")) {
                var pt_buf: [200]u8 = undefined;
                const pt_cmd = if (self.cached_venv.found)
                    std.fmt.bufPrint(&pt_buf, "{s} -m pytest", .{self.cached_venv.pythonSlice()}) catch "pytest"
                else
                    "pytest";
                self.addDetected("Run pytest", pt_cmd, .detected_python);
            }
        }

        // 2. Node package.json scripts
        self.scanPackageJson(dir, sep);

        // 3. Deno deno.json tasks
        self.scanDenoJson(dir, sep);

        // 4. Zig build.zig
        if (fileExistsDirect(self.io, dir, "build.zig")) {
            self.addDetected("Zig test", "zig build test", .detected_zig);
            self.addDetected("Zig release", "zig build -Doptimize=ReleaseFast", .detected_zig);
        }

        // 5. Docker Compose
        if (fileExistsDirect(self.io, dir, "docker-compose.yml") or
            fileExistsDirect(self.io, dir, "docker-compose.yaml") or
            fileExistsDirect(self.io, dir, "compose.yml"))
        {
            self.addDetected("Compose up", "docker compose up -d", .detected_docker);
            self.addDetected("Compose logs", "docker compose logs -f", .detected_docker);
        }

        // 6. Optional repo-committed `.zarp-commands` (`label | command` or `command`)
        self.scanRepoCommandsFile(dir, sep);

        return &self.cached_venv;
    }

    fn addDetected(self: *ProjectCommandStore, label: []const u8, cmd: []const u8, source: CommandSource) void {
        if (self.detected.items.len >= 24) return;
        for (self.detected.items) |existing| {
            if (std.mem.eql(u8, existing.cmd, cmd)) return;
        }
        self.detected.append(self.gpa, .{
            .label = self.pool.intern(label) catch return,
            .cmd = self.pool.intern(cmd) catch return,
            .source = source,
        }) catch return;
    }

    fn scanPackageJson(self: *ProjectCommandStore, dir: []const u8, sep: []const u8) void {
        var path_buf: [560]u8 = undefined;
        const p = std.fmt.bufPrint(&path_buf, "{s}{s}package.json", .{ dir, sep }) catch return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(64 * 1024)) catch return;
        defer self.gpa.free(bytes);

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, bytes, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const scripts_val = parsed.value.object.get("scripts") orelse return;
        if (scripts_val != .object) return;

        const manager = parsed.value.object.get("packageManager");
        const runner = scriptRunner(self.io, dir, if (manager != null and manager.? == .string) manager.?.string else "");

        var added: usize = 0;
        var it = scripts_val.object.iterator();
        while (it.next()) |entry| {
            if (added >= 10) break;
            const sname = entry.key_ptr.*;
            if (sname.len > 48 or !isPlainWord(sname)) continue;
            var cmd_buf: [128]u8 = undefined;
            const full_cmd = std.fmt.bufPrint(&cmd_buf, "{s} {s}", .{ runner, sname }) catch continue;
            self.addDetected(sname, full_cmd, .detected_node);
            added += 1;
        }
    }

    fn scanDenoJson(self: *ProjectCommandStore, dir: []const u8, sep: []const u8) void {
        var path_buf: [560]u8 = undefined;
        const p = std.fmt.bufPrint(&path_buf, "{s}{s}deno.json", .{ dir, sep }) catch return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(32 * 1024)) catch return;
        defer self.gpa.free(bytes);

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, bytes, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const tasks_val = parsed.value.object.get("tasks") orelse return;
        if (tasks_val != .object) return;

        var added: usize = 0;
        var it = tasks_val.object.iterator();
        while (it.next()) |entry| {
            if (added >= 8) break;
            const tname = entry.key_ptr.*;
            if (tname.len > 48 or !isPlainWord(tname)) continue;
            var cmd_buf: [128]u8 = undefined;
            const full_cmd = std.fmt.bufPrint(&cmd_buf, "deno task {s}", .{tname}) catch continue;
            self.addDetected(tname, full_cmd, .detected_deno);
            added += 1;
        }
    }

    fn scanRepoCommandsFile(self: *ProjectCommandStore, dir: []const u8, sep: []const u8) void {
        var path_buf: [560]u8 = undefined;
        const p = std.fmt.bufPrint(&path_buf, "{s}{s}.zarp-commands", .{ dir, sep }) catch return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(32 * 1024)) catch return;
        defer self.gpa.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, "\r \t");
            if (line.len == 0 or line[0] == '#' or sanitize.hasControl(line)) continue;
            if (std.mem.indexOf(u8, line, "|")) |bar| {
                const lbl = std.mem.trim(u8, line[0..bar], " \t");
                const cmd = std.mem.trim(u8, line[bar + 1 ..], " \t");
                if (cmd.len > 0) self.addDetected(lbl, cmd, .repo_file);
            } else {
                self.addDetected("", line, .repo_file);
            }
        }
    }

    /// Queries ranked items for the `Ctrl+P` Project Commands palette (pinned project -> detected -> pinned global).
    pub fn queryPalette(
        self: *ProjectCommandStore,
        active_dir: []const u8,
        query_text: []const u8,
        out: []PaletteItem,
    ) usize {
        _ = self.ensureDetectedForDir(active_dir);
        const key = projectKeyForDir(active_dir);
        const q = std.mem.trim(u8, query_text, " \t");

        var count: usize = 0;

        // 1. Pinned commands for THIS project (highest priority)
        for (self.pinned.items) |p| {
            const is_proj = keysEqual(p.project_key, key);
            const is_glob = std.mem.eql(u8, p.project_key, "*");
            if (!is_proj and !is_glob) continue;

            const base: i64 = if (is_proj) 5000 else 1000;
            const score = matchScore(p.label, p.cmd, q, base) orelse continue;
            insertRanked(out, &count, .{
                .label = p.label,
                .cmd = p.cmd,
                .source = if (is_proj) .pinned_project else .pinned_global,
                .score = score,
            });
        }

        // 2. Auto-detected commands for THIS project (skip duplicates already pinned)
        for (self.detected.items) |d| {
            if (self.isPinned(active_dir, d.cmd)) continue;
            const base: i64 = if (d.source == .detected_venv) 3400 else 3000;
            const score = matchScore(d.label, d.cmd, q, base) orelse continue;
            insertRanked(out, &count, .{
                .label = d.label,
                .cmd = d.cmd,
                .source = d.source,
                .score = score,
            });
        }

        return count;
    }

    /// Queries pinned + detected commands matching `prefix` (either command prefix OR short alias prefix!)
    /// so typing `uvi` or `api` at the prompt immediately suggests your saved project command!
    pub fn queryInlinePrefix(
        self: *ProjectCommandStore,
        prefix: []const u8,
        active_dir: []const u8,
        out: []PaletteItem,
    ) usize {
        if (prefix.len == 0 or out.len == 0) return 0;
        const key = projectKeyForDir(active_dir);
        var count: usize = 0;

        for (self.pinned.items) |p| {
            const is_proj = keysEqual(p.project_key, key);
            const is_glob = std.mem.eql(u8, p.project_key, "*");
            if (!is_proj and !is_glob) continue;

            const cmd_match = p.cmd.len > prefix.len and std.ascii.eqlIgnoreCase(p.cmd[0..prefix.len], prefix);
            const lbl_match = p.label.len >= prefix.len and std.ascii.eqlIgnoreCase(p.label[0..prefix.len], prefix);
            if (!cmd_match and !lbl_match) continue;

            const base: i64 = if (is_proj) 9000 else 4500;
            const bonus: i64 = if (cmd_match) 300 else 150;
            insertRanked(out, &count, .{
                .label = p.label,
                .cmd = p.cmd,
                .source = if (is_proj) .pinned_project else .pinned_global,
                .score = base + bonus,
            });
        }

        // Also surface cached detected commands for THIS project when command starts with prefix
        if (self.cached_dir_len > 0 and git_info.pathsEqual(self.cached_dir[0..self.cached_dir_len], active_dir)) {
            for (self.detected.items) |d| {
                const cmd_match = d.cmd.len > prefix.len and std.ascii.eqlIgnoreCase(d.cmd[0..prefix.len], prefix);
                if (!cmd_match) continue;
                insertRanked(out, &count, .{
                    .label = d.label,
                    .cmd = d.cmd,
                    .source = d.source,
                    .score = 6000,
                });
            }
        }
        return count;
    }
};

const recheck_ms = 2000;

/// The state of the files that detection reads. The mark of the folder changes when a file in it
/// comes, goes or gets a new name; the other ones are for files that change in place, or that are
/// deeper.
const DirMarks = struct {
    marks: [names.len]?history.FileMark = @splat(null),

    const sep = std.fs.path.sep_str;
    const venv_file = if (builtin.os.tag == .windows) sep ++ "Scripts" ++ sep ++ "Activate.ps1" else sep ++ "bin" ++ sep ++ "activate";
    const names = [_][]const u8{
        "",
        sep ++ "package.json",
        sep ++ "deno.json",
        sep ++ ".zarp-commands",
        sep ++ "app" ++ sep ++ "main.py",
        sep ++ ".venv" ++ venv_file,
        sep ++ "venv" ++ venv_file,
        sep ++ "env" ++ venv_file,
    };

    fn of(io: std.Io, dir: []const u8) DirMarks {
        var self: DirMarks = .{};
        for (names, &self.marks) |name, *mark| {
            var buf: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ dir, name }) catch continue;
            mark.* = history.FileMark.of(io, path);
        }
        return self;
    }
};

/// How the project runs a script of `package.json`: the `packageManager` field says it, or the
/// lock file here or in a folder above (a workspace has one at its root). Without both: pnpm.
fn scriptRunner(io: std.Io, dir: []const u8, manager: []const u8) []const u8 {
    const Runner = struct { name: []const u8, cmd: []const u8 };
    const managers = [_]Runner{
        .{ .name = "npm@", .cmd = "npm run" },
        .{ .name = "pnpm@", .cmd = "pnpm run" },
        .{ .name = "yarn@", .cmd = "yarn" },
        .{ .name = "bun@", .cmd = "bun run" },
    };
    for (managers) |m| if (std.mem.startsWith(u8, manager, m.name)) return m.cmd;

    const locks = [_]Runner{
        .{ .name = "bun.lock", .cmd = "bun run" },
        .{ .name = "bun.lockb", .cmd = "bun run" },
        .{ .name = "yarn.lock", .cmd = "yarn" },
        .{ .name = "pnpm-lock.yaml", .cmd = "pnpm run" },
        .{ .name = "package-lock.json", .cmd = "npm run" },
        .{ .name = "npm-shrinkwrap.json", .cmd = "npm run" },
    };
    var folder = dir;
    for (0..8) |_| {
        for (locks) |l| if (fileExistsDirect(io, folder, l.name)) return l.cmd;
        // Above the repository there are other projects.
        if (fileExistsDirect(io, folder, ".git")) break;
        folder = std.fs.path.dirname(folder) orelse break;
    }
    return "pnpm run";
}

/// True for a name that a shell reads as one plain word. The name comes from a file of the
/// repository, and goes into a command line.
fn isPlainWord(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-' or sanitize.hasControl(name)) return false;
    return std.mem.indexOfAny(u8, name, " \"'`$&|;<>(){}[]*?!#~^\\,=%") == null and std.unicode.utf8ValidateSlice(name);
}

pub fn detectVenv(io: std.Io, dir: []const u8) VenvInfo {
    var info: VenvInfo = .{};
    const candidates = [_][]const u8{ ".venv", "venv", "env" };
    for (candidates) |name| {
        if (builtin.os.tag == .windows) {
            if (fileExists3(io, dir, name, "Scripts", "Activate.ps1")) {
                info.found = true;
                @memcpy(info.dir_name[0..name.len], name);
                info.dir_name_len = name.len;
                const act = std.fmt.bufPrint(&info.activate_cmd, ".\\{s}\\Scripts\\Activate.ps1", .{name}) catch "";
                info.activate_cmd_len = act.len;
                const py = std.fmt.bufPrint(&info.python_bin, ".\\{s}\\Scripts\\python.exe", .{name}) catch "python";
                info.python_bin_len = py.len;
                return info;
            }
        } else {
            if (fileExists3(io, dir, name, "bin", "activate")) {
                info.found = true;
                @memcpy(info.dir_name[0..name.len], name);
                info.dir_name_len = name.len;
                const act = std.fmt.bufPrint(&info.activate_cmd, "source {s}/bin/activate", .{name}) catch "";
                info.activate_cmd_len = act.len;
                const py = std.fmt.bufPrint(&info.python_bin, "./{s}/bin/python", .{name}) catch "python3";
                info.python_bin_len = py.len;
                return info;
            }
        }
    }
    return info;
}

fn matchScore(label: []const u8, cmd: []const u8, q: []const u8, base: i64) ?i64 {
    if (q.len == 0) return base;
    if (cmd.len >= q.len and std.ascii.eqlIgnoreCase(cmd[0..q.len], q)) return base + 800;
    if (label.len >= q.len and std.ascii.eqlIgnoreCase(label[0..q.len], q)) return base + 700;
    if (containsIgnoreCase(label, q)) return base + 400;
    if (containsIgnoreCase(cmd, q)) return base + 300;
    return null;
}

fn insertRanked(out: []PaletteItem, count: *usize, item: PaletteItem) void {
    // Deduplicate by exact command string
    for (out[0..count.*]) |existing| {
        if (std.mem.eql(u8, existing.cmd, item.cmd)) return;
    }
    var pos: usize = count.*;
    while (pos > 0 and item.score > out[pos - 1].score) : (pos -= 1) {}
    if (pos >= out.len) return;

    const new_count = @min(count.* + 1, out.len);
    var j: usize = new_count - 1;
    while (j > pos) : (j -= 1) {
        out[j] = out[j - 1];
    }
    out[pos] = item;
    count.* = new_count;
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

fn fileExistsDirect(io: std.Io, dir: []const u8, file: []const u8) bool {
    const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    var buf: [560]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ dir, sep, file }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

fn dirExistsDirect(io: std.Io, dir: []const u8, sub: []const u8) bool {
    const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    var buf: [560]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ dir, sep, sub }) catch return false;
    var d = std.Io.Dir.cwd().openDir(io, p, .{}) catch return false;
    d.close(io);
    return true;
}

fn fileExists(io: std.Io, dir: []const u8, sub: []const u8, file: []const u8) bool {
    const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    var buf: [560]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}", .{ dir, sep, sub, sep, file }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

fn fileExists3(io: std.Io, dir: []const u8, a: []const u8, b: []const u8, file: []const u8) bool {
    const sep: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    var buf: [560]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}{s}{s}", .{ dir, sep, a, sep, b, sep, file }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}
