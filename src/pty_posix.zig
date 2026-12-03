const std = @import("std");
const builtin = @import("builtin");

pub const SpawnOptions = struct {
    cols: u16,
    rows: u16,
    cwd: []const u8,
    shell_override: []const u8 = "",
    integration_script: []const u8 = "",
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
    extern "c" fn setsid() std.posix.pid_t;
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
};

const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;
const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const SIGHUP: c_int = 1;
const WNOHANG: c_int = 1;

pub const PosixPty = struct {
    master_fd: c_int,
    child_pid: std.posix.pid_t,
    closed: bool = false,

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

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            _ = c.close(master);
            _ = c.setsid();
            _ = c.ioctl(slave, TIOCSCTTY, @as(c_int, 0));

            _ = c.dup2(slave, 0);
            _ = c.dup2(slave, 1);
            _ = c.dup2(slave, 2);
            if (slave > 2) _ = c.close(slave);

            if (cwd_z) |dir| {
                _ = c.chdir(dir.ptr);
            }

            _ = c.setenv("TERM", "xterm-256color", 1);
            _ = c.setenv("COLORTERM", "truecolor", 1);
            _ = c.setenv("TERM_PROGRAM", "zarp", 1);
            _ = c.setenv("LANG", "en_US.UTF-8", 0);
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
        return .{
            .master_fd = master,
            .child_pid = pid,
        };
    }

    pub fn read(self: *PosixPty, buf: []u8) !usize {
        if (self.closed) return 0;
        const n = c.read(self.master_fd, buf.ptr, buf.len);
        if (n < 0) return error.ReadFailed;
        return @intCast(n);
    }

    pub fn write(self: *PosixPty, data: []const u8) !void {
        if (self.closed or data.len == 0) return;
        var written: usize = 0;
        while (written < data.len) {
            const n = c.write(self.master_fd, data.ptr + written, data.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }

    pub fn resize(self: *PosixPty, cols: u16, rows: u16) !void {
        if (self.closed) return;
        var ws = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };
        _ = c.ioctl(self.master_fd, TIOCSWINSZ, &ws);
    }

    pub fn close(self: *PosixPty) void {
        if (self.closed) return;
        self.closed = true;
        _ = c.close(self.master_fd);
        _ = c.kill(self.child_pid, SIGHUP);
        var status: c_int = 0;
        _ = c.waitpid(self.child_pid, &status, WNOHANG);
    }
};
