const std = @import("std");
const builtin = @import("builtin");

pub const SpawnOptions = struct {
    cols: u16,
    rows: u16,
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
    extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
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
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const O_NONBLOCK: c_int = if (builtin.os.tag == .macos) 0x0004 else 0o4000;
const SIGHUP: c_int = 1;
const SIGKILL: c_int = 9;
const WNOHANG: c_int = 1;
const POLLIN: c_short = 0x0001;
const POLLOUT: c_short = 0x0004;
const POLLERR: c_short = 0x0008;
const POLLHUP: c_short = 0x0010;
const POLLNVAL: c_short = 0x0020;
const EINTR = 4;
const EAGAIN = if (builtin.os.tag == .macos) 35 else 11;

/// Poll period of the reader thread: how fast it notices `close()`.
const read_poll_ms: c_int = 50;
/// A write gives up after this long if the child never drains its input
/// (stops a full PTY buffer from freezing the UI thread forever).
const write_timeout_ms: i64 = 2000;

fn lastErrno() c_int {
    return @intCast(@intFromEnum(std.posix.errno(@as(c_int, -1))));
}

pub const PosixPty = struct {
    master_fd: c_int,
    child_pid: std.posix.pid_t,
    /// Set by `close()` from any thread; the reader thread polls it.
    closed: std.atomic.Value(bool) = .init(false),
    fd_released: bool = false,

    pub fn spawn(gpa: std.mem.Allocator, opts: SpawnOptions) !PosixPty {
        var ws = Winsize{
            .ws_row = opts.rows,
            .ws_col = opts.cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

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

            if (cwd_z) |dir| {
                _ = c.chdir(dir.ptr);
            }

            _ = c.setenv("TERM", "xterm-256color", 1);
            _ = c.setenv("COLORTERM", "truecolor", 1);
            _ = c.setenv("TERM_PROGRAM", "zarp", 1);
            _ = c.setenv("LANG", "en_US.UTF-8", 0);
            if (nonce_z) |nz| {
                _ = c.setenv("ZARP_NONCE", nz.ptr, 1);
            }
            if (script_z) |sz| {
                _ = c.setenv("ZARP_ZSH_INTEGRATION", sz.ptr, 1);
                // Zero-config automatic Zsh shell integration (like Ghostty/VS Code):
                // point ZDOTDIR to ~/.config/zarp/zsh when spawning zsh so the user never edits ~/.zshrc!
                if (std.mem.endsWith(u8, shell_path_slice, "zsh")) {
                    if (std.mem.lastIndexOfScalar(u8, opts.integration_script, '/')) |slash| {
                        var zdir_buf: [560]u8 = undefined;
                        if (std.fmt.bufPrint(zdir_buf[0 .. zdir_buf.len - 1], "{s}/zsh", .{opts.integration_script[0..slash]})) |zdir| {
                            zdir_buf[zdir.len] = 0;
                            if (c.getenv("ZDOTDIR")) |orig_z| {
                                _ = c.setenv("ZARP_ORIG_ZDOTDIR", orig_z, 1);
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
        // Non-blocking master: reads poll with a timeout so close() never waits on a
        // blocked read(), and writes cannot block the UI thread forever.
        const fl = c.fcntl(master, F_GETFL);
        if (fl >= 0) _ = c.fcntl(master, F_SETFL, fl | O_NONBLOCK);
        return .{
            .master_fd = master,
            .child_pid = pid,
        };
    }

    /// Blocks until output is available, the child hangs up (returns 0) or `close()` is called (returns 0).
    pub fn read(self: *PosixPty, buf: []u8) !usize {
        while (!self.closed.load(.acquire)) {
            var pfd = [_]PollFd{.{ .fd = self.master_fd, .events = POLLIN, .revents = 0 }};
            const pr = c.poll(&pfd, 1, read_poll_ms);
            if (pr < 0) {
                if (lastErrno() == EINTR) continue;
                return error.ReadFailed;
            }
            if (pr == 0) continue;
            if ((pfd[0].revents & POLLNVAL) != 0) return 0;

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

    pub fn write(self: *PosixPty, data: []const u8) !void {
        return self.writeWithTimeout(data, write_timeout_ms);
    }

    /// Like `write`, but gives up after `timeout_ms` without progress. The reader thread
    /// uses a short timeout for terminal replies: it holds the session mutex while it
    /// writes, so a long wait there would freeze rendering.
    pub fn writeWithTimeout(self: *PosixPty, data: []const u8, timeout_ms: i64) !void {
        if (self.closed.load(.acquire) or data.len == 0) return;
        var written: usize = 0;
        var waited_ms: i64 = 0;
        while (written < data.len) {
            if (self.closed.load(.acquire)) return error.WriteFailed;
            const n = c.write(self.master_fd, data.ptr + written, data.len - written);
            if (n > 0) {
                written += @intCast(n);
                waited_ms = 0;
                continue;
            }
            const err = if (n < 0) lastErrno() else EAGAIN;
            if (err == EINTR) continue;
            if (err != EAGAIN) return error.WriteFailed;
            // Child is not reading its input yet: wait a little for room.
            if (waited_ms >= timeout_ms) return error.WriteTimeout;
            var pfd = [_]PollFd{.{ .fd = self.master_fd, .events = POLLOUT, .revents = 0 }};
            _ = c.poll(&pfd, 1, 20);
            waited_ms += 20;
        }
    }

    pub fn resize(self: *PosixPty, cols: u16, rows: u16) !void {
        if (self.closed.load(.acquire)) return;
        var ws = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };
        _ = c.ioctl(self.master_fd, TIOCSWINSZ, &ws);
    }

    /// Asks the shell (and its whole process group) to exit and wakes the reader thread.
    /// Safe from any thread. The fd stays open until `finalize()`, after the reader joined.
    pub fn close(self: *PosixPty) void {
        if (self.closed.swap(true, .acq_rel)) return;
        // setsid() made the shell a group leader: signal the group so jobs exit too.
        _ = c.kill(-self.child_pid, SIGHUP);
        _ = c.kill(self.child_pid, SIGHUP);
    }

    /// Releases the fd and reaps the child. Call only after the reader thread exited.
    pub fn finalize(self: *PosixPty) void {
        self.close();
        if (self.fd_released) return;
        self.fd_released = true;
        _ = c.close(self.master_fd);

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
    _ = &PosixPty.writeWithTimeout;
    _ = &PosixPty.resize;
    _ = &PosixPty.close;
    _ = &PosixPty.finalize;
}
