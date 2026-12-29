const std = @import("std");
const builtin = @import("builtin");
const pty_queue = @import("pty_queue.zig");
const leaked_env = @import("pty.zig").leaked_env;

pub const SpawnOptions = struct {
    cols: u16,
    rows: u16,
    /// Size of a cell in pixels. Programs that draw images ask for it.
    cell_w_px: u32 = 0,
    cell_h_px: u32 = 0,
    cwd: []const u8,
    shell_override: []const u8 = "",
    integration_script: []const u8 = "",
    /// Session secret for the shell integration (hex).
    nonce: []const u8 = "",
};

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

const c = struct {
    extern "c" fn openpty(
        amaster: *c_int,
        aslave: *c_int,
        name: ?[*:0]u8,
        termp: ?*anyopaque,
        winp: ?*const Winsize,
    ) c_int;
    extern "c" fn fork() std.posix.pid_t;
    extern "c" fn getpid() std.posix.pid_t;
    extern "c" fn setsid() std.posix.pid_t;
    extern "c" fn tcsetpgrp(fd: c_int, pgrp: std.posix.pid_t) c_int;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn tcgetpgrp(fd: c_int) std.posix.pid_t;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn kill(pid: std.posix.pid_t, sig: c_int) c_int;
    extern "c" fn waitpid(pid: std.posix.pid_t, status: *c_int, options: c_int) std.posix.pid_t;
    extern "c" fn poll(fds: [*]PollFd, nfds: c_uint, timeout_ms: c_int) c_int;
    extern "c" fn usleep(usec: c_uint) c_int;
};

const PollFd = extern struct {
    fd: c_int,
    events: c_short,
    revents: c_short,
};

const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;
const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;
/// Sends a signal to the program in front, as the terminal line does for Ctrl+C.
const TIOCSIG: c_ulong = if (builtin.os.tag == .macos) 0x2000745F else 0x40045436;
/// On macOS the terminal side of a pty tells with it what the program did not read yet. On Linux
/// it tells what the program wrote.
const FIONREAD: c_ulong = 0x4004667F;
const X_OK: c_int = 1;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const O_NONBLOCK: c_int = if (builtin.os.tag == .macos) 0x0004 else 0o4000;
const SIGHUP: c_int = 1;
const SIGINT: c_int = 2;
const SIGKILL: c_int = 9;
const WNOHANG: c_int = 1;
const POLLIN: c_short = 0x0001;
const POLLOUT: c_short = 0x0004;
const POLLERR: c_short = 0x0008;
const POLLHUP: c_short = 0x0010;
const POLLNVAL: c_short = 0x0020;
const EINTR = 4;
const EAGAIN = if (builtin.os.tag == .macos) 35 else 11;

/// The reader thread sleeps until there is output, room for input that waits, or a wake-up.
/// The limit is a safety net only: `close()` and `write()` wake it.
const read_poll_ms: c_int = 1000;

fn lastErrno() c_int {
    return @intCast(@intFromEnum(std.posix.errno(@as(c_int, -1))));
}

fn winsize(cols: u16, rows: u16, cell_w_px: u32, cell_h_px: u32) Winsize {
    return .{
        .ws_row = rows,
        .ws_col = cols,
        .ws_xpixel = std.math.lossyCast(u16, @as(u64, cols) * cell_w_px),
        .ws_ypixel = std.math.lossyCast(u16, @as(u64, rows) * cell_h_px),
    };
}

/// Whether a shell can start in `dir`. A folder of a disk that is not connected is not there.
fn canEnter(gpa: std.mem.Allocator, dir: []const u8) bool {
    // The "/." makes a file fail too.
    const probe = std.mem.concatWithSentinel(gpa, u8, &.{ dir, "/." }, 0) catch return true;
    defer gpa.free(probe);
    return c.access(probe.ptr, X_OK) == 0;
}

pub const PosixPty = struct {
    master_fd: c_int,
    child_pid: std.posix.pid_t,
    io: std.Io,
    gpa: std.mem.Allocator,
    /// The folder asked for is not there: the shell started in the home folder.
    cwd_missing: bool = false,
    /// The shell loads Zarp's integration, which marks each prompt.
    has_integration: bool = false,
    /// Set by `close()` from any thread; the reader thread checks it.
    closed: std.atomic.Value(bool) = .init(false),
    fd_released: bool = false,
    /// Wakes the reader thread. The UI thread writes a byte, the reader thread reads it.
    wake_r: c_int = -1,
    wake_w: c_int = -1,
    /// Input that the program did not take yet. The reader thread sends it when there is room.
    queue: pty_queue.PendingInput = .{},
    queue_lock: std.Io.Mutex = .init,

    pub fn spawn(io: std.Io, gpa: std.mem.Allocator, opts: SpawnOptions) !PosixPty {
        var ws = winsize(opts.cols, opts.rows, opts.cell_w_px, opts.cell_h_px);

        var master: c_int = -1;
        var slave: c_int = -1;
        if (c.openpty(&master, &slave, null, null, &ws) != 0) {
            return error.OpenPtyFailed;
        }
        errdefer {
            _ = c.close(master);
            _ = c.close(slave);
        }

        _ = c.fcntl(master, F_SETFD, FD_CLOEXEC);

        var wake: [2]c_int = .{ -1, -1 };
        if (c.pipe(&wake) != 0) return error.PipeFailed;
        errdefer {
            _ = c.close(wake[0]);
            _ = c.close(wake[1]);
        }
        for (wake) |fd| {
            _ = c.fcntl(fd, F_SETFD, FD_CLOEXEC);
            const wfl = c.fcntl(fd, F_GETFL);
            if (wfl >= 0) _ = c.fcntl(fd, F_SETFL, wfl | O_NONBLOCK);
        }

        const shell_path_slice = if (opts.shell_override.len > 0)
            opts.shell_override
        else if (c.getenv("SHELL")) |env_sh|
            std.mem.span(env_sh)
        else
            "/bin/zsh";

        const shell_z = try gpa.dupeSentinel(u8, shell_path_slice, 0);
        defer gpa.free(shell_z);

        const cwd_z = if (opts.cwd.len > 0) try gpa.dupeSentinel(u8, opts.cwd, 0) else null;
        defer if (cwd_z) |z| gpa.free(z);
        const cwd_missing = opts.cwd.len > 0 and !canEnter(gpa, opts.cwd);
        const is_zsh = std.mem.endsWith(u8, shell_path_slice, "zsh");

        const script_z = if (opts.integration_script.len > 0) try gpa.dupeSentinel(u8, opts.integration_script, 0) else null;
        defer if (script_z) |z| gpa.free(z);

        const nonce_z = if (opts.nonce.len > 0) try gpa.dupeSentinel(u8, opts.nonce, 0) else null;
        defer if (nonce_z) |z| gpa.free(z);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            // Reset inherited signal mask and handlers (SDL3 / launchd GUI apps on macOS can
            // leave SIGINT/SIGTERM/SIGTSTP ignored or masked, which breaks Ctrl+C in shells).
            const empty_mask = std.posix.sigemptyset();
            std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty_mask, null);
            const dfl_action = std.posix.Sigaction{
                .handler = .{ .handler = std.posix.SIG.DFL },
                .mask = empty_mask,
                .flags = 0,
            };
            const reset_sigs = [_]std.posix.SIG{
                .HUP, .INT, .QUIT, .PIPE, .ALRM, .TERM, .CHLD, .TSTP, .TTIN, .TTOU,
            };
            for (reset_sigs) |sig| {
                std.posix.sigaction(sig, &dfl_action, null);
            }

            _ = c.close(master);
            _ = c.setsid();
            _ = c.ioctl(slave, TIOCSCTTY, @as(c_int, 0));

            _ = c.dup2(slave, 0);
            _ = c.dup2(slave, 1);
            _ = c.dup2(slave, 2);
            if (slave > 2) _ = c.close(slave);

            // Make this shell the foreground process group and ensure ISIG + VINTR (^C) are active.
            _ = c.tcsetpgrp(0, c.getpid());
            if (std.posix.tcgetattr(0)) |orig_tios| {
                var tios = orig_tios;
                tios.lflag.ISIG = true;
                tios.lflag.ICANON = true;
                tios.lflag.ECHO = true;
                if (@hasField(@TypeOf(tios.iflag), "IUTF8")) {
                    tios.iflag.IUTF8 = true;
                }
                tios.cc[@intFromEnum(std.posix.V.INTR)] = 0x03; // Ctrl+C -> SIGINT
                tios.cc[@intFromEnum(std.posix.V.QUIT)] = 0x1c; // Ctrl+\ -> SIGQUIT
                tios.cc[@intFromEnum(std.posix.V.SUSP)] = 0x1a; // Ctrl+Z -> SIGTSTP
                tios.cc[@intFromEnum(std.posix.V.EOF)] = 0x04; // Ctrl+D -> EOF
                std.posix.tcsetattr(0, .NOW, tios) catch {};
            } else |_| {}

            const in_cwd = if (cwd_z) |dir| c.chdir(dir.ptr) == 0 else true;
            if (!in_cwd) {
                // Not the folder of Zarp itself: that is "/" or the app bundle.
                if (c.getenv("HOME")) |home| _ = c.chdir(home);
            }

            for (leaked_env) |name| _ = c.unsetenv(name.ptr);

            _ = c.setenv("TERM", "xterm-256color", 1);
            _ = c.setenv("COLORTERM", "truecolor", 1);
            _ = c.setenv("TERM_PROGRAM", "zarp", 1);
            _ = c.setenv("LANG", "en_US.UTF-8", 0);
            // Only zsh has an integration that takes the secret out of the environment. In
            // another shell every program could read it.
            if (nonce_z) |nz| {
                if (is_zsh and script_z != null) _ = c.setenv("ZARP_NONCE", nz.ptr, 1);
            }
            if (script_z) |sz| {
                _ = c.setenv("ZARP_ZSH_INTEGRATION", sz.ptr, 1);
                // Zero-config automatic Zsh shell integration (like Ghostty/VS Code):
                // point ZDOTDIR to ~/.config/zarp/zsh when spawning zsh so the user never edits ~/.zshrc!
                if (is_zsh) {
                    if (std.mem.lastIndexOfScalar(u8, opts.integration_script, '/')) |slash| {
                        var zdir_buf: [560]u8 = undefined;
                        if (std.fmt.bufPrint(zdir_buf[0 .. zdir_buf.len - 1], "{s}/zsh", .{opts.integration_script[0..slash]})) |zdir| {
                            zdir_buf[zdir.len] = 0;
                            if (c.getenv("ZDOTDIR")) |orig_z| {
                                // Zarp's own folder here would make its files load themselves.
                                if (!std.mem.eql(u8, std.mem.span(orig_z), zdir)) {
                                    _ = c.setenv("ZARP_ORIG_ZDOTDIR", orig_z, 1);
                                }
                            }
                            _ = c.setenv("ZDOTDIR", @ptrCast(zdir_buf[0..zdir.len :0].ptr), 1);
                        } else |_| {}
                    }
                }
            }

            var argv = [_:null]?[*:0]const u8{
                shell_z.ptr,
                "-l",
            };
            _ = c.execvp(shell_z.ptr, &argv);
            c._exit(127);
        }

        _ = c.close(slave);
        // Non-blocking master: close() never waits on a blocked read(), and a write takes
        // what fits and leaves the rest to the queue.
        const fl = c.fcntl(master, F_GETFL);
        if (fl >= 0) _ = c.fcntl(master, F_SETFL, fl | O_NONBLOCK);
        return .{
            .master_fd = master,
            .child_pid = pid,
            .io = io,
            .gpa = gpa,
            .cwd_missing = cwd_missing,
            .has_integration = is_zsh and script_z != null,
            .wake_r = wake[0],
            .wake_w = wake[1],
        };
    }

    /// Blocks until output is available, the child hangs up (returns 0) or `close()` is called (returns 0).
    /// Also sends the input that waits: call it from one thread, in a loop.
    pub fn read(self: *PosixPty, buf: []u8) !usize {
        while (!self.closed.load(.acquire)) {
            const input_waits = self.flushQueue();
            var pfd = [_]PollFd{
                .{ .fd = self.master_fd, .events = if (input_waits) POLLIN | POLLOUT else POLLIN, .revents = 0 },
                .{ .fd = self.wake_r, .events = POLLIN, .revents = 0 },
            };
            const pr = c.poll(&pfd, pfd.len, read_poll_ms);
            if (pr < 0) {
                if (lastErrno() == EINTR) continue;
                return error.ReadFailed;
            }
            if (pr == 0) continue;
            if ((pfd[0].revents & POLLNVAL) != 0) return 0;
            if ((pfd[1].revents & POLLIN) != 0) {
                var sink: [64]u8 = undefined;
                while (c.read(self.wake_r, &sink, sink.len) > 0) {}
            }
            if ((pfd[0].revents & (POLLIN | POLLHUP | POLLERR)) == 0) continue;

            const n = c.read(self.master_fd, buf.ptr, buf.len);
            if (n > 0) return @intCast(n);
            if (n == 0) return 0;
            const err = lastErrno();
            if (err == EINTR or err == EAGAIN) {
                // POLLHUP/POLLERR with nothing left to read: child is gone.
                if ((pfd[0].revents & (POLLHUP | POLLERR)) != 0 and (pfd[0].revents & POLLIN) == 0) return 0;
                continue;
            }
            // EIO on macOS/Linux means the slave side closed (shell exited).
            return 0;
        }
        return 0;
    }

    /// Sends what the user typed, pasted or clicked. Never waits: what the program does not take
    /// now goes to a queue, in order. A paste is whole: see `pty_queue`.
    ///
    /// Ctrl+C while input waits stops the program instead of standing in line: the input that
    /// waits is dropped. If the program left Ctrl+C to the terminal line, its interrupt signal is
    /// sent at once, since the full line would not take the byte.
    pub fn write(self: *PosixPty, data: []const u8) !void {
        if (self.closed.load(.acquire) or data.len == 0) return;
        const waits = blk: {
            self.queue_lock.lockUncancelable(self.io);
            defer self.queue_lock.unlock(self.io);
            if (pty_queue.isInterrupt(data) and self.flushLocked()) {
                if (data.len == 1 and self.interruptLocked()) return;
                self.queue.cancelInput(self.gpa) catch self.queue.clear(self.gpa);
            }
            try self.queue.addInput(self.gpa, data);
            break :blk self.flushLocked();
        };
        if (waits) self.wakeReader();
    }

    /// Sends the answer of the terminal to a query. Never waits, and never lands inside a paste.
    pub fn writeReply(self: *PosixPty, data: []const u8) void {
        if (self.closed.load(.acquire)) return;
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        self.queue.addReply(self.gpa, data) catch return;
        // Runs on the reader thread, which sends the rest in `read`.
        _ = self.flushLocked();
    }

    /// Sends a mouse motion or a wheel step. While the program is busy only the last one waits.
    pub fn writeEvent(self: *PosixPty, data: []const u8) void {
        if (self.closed.load(.acquire)) return;
        const waits = blk: {
            self.queue_lock.lockUncancelable(self.io);
            defer self.queue_lock.unlock(self.io);
            const waited = !self.queue.isEmpty();
            self.queue.addEvent(self.gpa, data) catch return;
            break :blk self.flushLocked() and !waited;
        };
        if (waits) self.wakeReader();
    }

    /// Whether the program left something unread. Null where the system does not tell.
    pub fn hasUnread(self: *PosixPty) ?bool {
        if (builtin.os.tag != .macos or self.closed.load(.acquire)) return null;
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        if (!self.queue.isEmpty()) return true;
        var unread: c_int = 0;
        if (c.ioctl(self.master_fd, FIONREAD, &unread) != 0) return null;
        return unread > 0;
    }

    fn flushQueue(self: *PosixPty) bool {
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        return self.flushLocked();
    }

    /// Sends what fits. Returns whether input still waits.
    fn flushLocked(self: *PosixPty) bool {
        while (!self.queue.isEmpty()) {
            const data = self.queue.pending();
            const n = c.write(self.master_fd, data.ptr, data.len);
            if (n > 0) {
                self.queue.consume(self.gpa, @intCast(n));
                continue;
            }
            const err = if (n < 0) lastErrno() else EAGAIN;
            if (err == EINTR) continue;
            if (err == EAGAIN) return true;
            // The shell is gone: nobody will read this.
            self.queue.clear(self.gpa);
        }
        return false;
    }

    /// Interrupts the program in front when the terminal line handles Ctrl+C. Returns false when
    /// the program reads the byte itself (Claude Code, vim).
    fn interruptLocked(self: *PosixPty) bool {
        const tios = std.posix.tcgetattr(self.master_fd) catch return false;
        if (!tios.lflag.ISIG or tios.cc[@intFromEnum(std.posix.V.INTR)] != 0x03) return false;
        // The line also drops what it holds, as with a typed Ctrl+C.
        if (c.ioctl(self.master_fd, TIOCSIG, SIGINT) != 0) {
            const pgrp = c.tcgetpgrp(self.master_fd);
            if (pgrp <= 0 or c.kill(-pgrp, SIGINT) != 0) return false;
        }
        self.queue.clear(self.gpa);
        return true;
    }

    fn wakeReader(self: *PosixPty) void {
        _ = c.write(self.wake_w, "w", 1);
    }

    pub fn resize(self: *PosixPty, cols: u16, rows: u16, cell_w_px: u32, cell_h_px: u32) !void {
        if (self.closed.load(.acquire)) return;
        var ws = winsize(cols, rows, cell_w_px, cell_h_px);
        _ = c.ioctl(self.master_fd, TIOCSWINSZ, &ws);
    }

    /// Asks the shell (and its whole process group) to exit and wakes the reader thread.
    /// Safe from any thread. The fd stays open until `finalize()`, after the reader joined.
    pub fn close(self: *PosixPty) void {
        if (self.closed.swap(true, .acq_rel)) return;
        // setsid() made the shell a group leader: signal the group so jobs exit too.
        _ = c.kill(-self.child_pid, SIGHUP);
        _ = c.kill(self.child_pid, SIGHUP);
        self.wakeReader();
    }

    /// Releases the fd and reaps the child. Call only after the reader thread exited.
    pub fn finalize(self: *PosixPty) void {
        self.close();
        if (self.fd_released) return;
        self.fd_released = true;
        _ = c.close(self.master_fd);
        _ = c.close(self.wake_r);
        _ = c.close(self.wake_w);
        self.queue.deinit(self.gpa);

        var status: c_int = 0;
        var tries: usize = 0;
        while (tries < 20) : (tries += 1) {
            const r = c.waitpid(self.child_pid, &status, WNOHANG);
            if (r != 0) return; // reaped, or not our child anymore
            _ = c.usleep(5_000);
        }
        // Shell ignored SIGHUP: force it so no orphan keeps running.
        _ = c.kill(-self.child_pid, SIGKILL);
        _ = c.kill(self.child_pid, SIGKILL);
        tries = 0;
        while (tries < 20) : (tries += 1) {
            if (c.waitpid(self.child_pid, &status, WNOHANG) != 0) return;
            _ = c.usleep(5_000);
        }
    }
};

test "PosixPty semantic check" {
    _ = &PosixPty.spawn;
    _ = &PosixPty.read;
    _ = &PosixPty.write;
    _ = &PosixPty.writeReply;
    _ = &PosixPty.writeEvent;
    _ = &PosixPty.resize;
    _ = &PosixPty.close;
    _ = &PosixPty.finalize;
}
