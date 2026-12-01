const std = @import("std");
const builtin = @import("builtin");

pub const SpawnOptions = if (builtin.os.tag == .windows)
    @import("pty_windows.zig").SpawnOptions
else
    @import("pty_posix.zig").SpawnOptions;

pub const Pty = if (builtin.os.tag == .windows)
    @import("pty_windows.zig").WindowsPty
else
    @import("pty_posix.zig").PosixPty;

pub fn initProcessEnv(gpa: std.mem.Allocator) void {
    if (builtin.os.tag == .windows) {
        const win = @import("pty_windows.zig");
        win.setProcessEnv(gpa, "TERM", "xterm-256color");
        win.setProcessEnv(gpa, "COLORTERM", "truecolor");
        win.setProcessEnv(gpa, "TERM_PROGRAM", "zarp");
    }
}
