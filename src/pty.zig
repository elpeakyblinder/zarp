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

/// Variables that belong to the program that started Zarp, not to a new shell. With the first
/// one a shell believes that its integration is loaded; with the rest, a new Claude Code
/// believes that it runs inside another. Settings of the user (`CLAUDE_CODE_USE_BEDROCK` and
/// the like) are not here: they must reach the shell.
pub const leaked_env = [_][:0]const u8{
    "ZARP_SHELL_INTEGRATION_LOADED",
    "ZARP_NONCE",
    "ZARP_ORIG_ZDOTDIR",
    "AI_AGENT",
    "CLAUDECODE",
    "CLAUDE_PID",
    "CLAUDE_EFFORT",
    "CLAUDE_CODE_CHILD_NOTES_DIR",
    "CLAUDE_CODE_CHILD_SESSION",
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_EXECPATH",
    "CLAUDE_CODE_MESSAGING_SOCKET",
    "CLAUDE_CODE_MESSAGING_TOKEN",
    "CLAUDE_CODE_SESSION_ATTENDED",
    "CLAUDE_CODE_SESSION_ID",
    "CLAUDE_CODE_SSE_PORT",
    "CLAUDE_CODE_STARTER_READS_FOLDER_SETTINGS",
};

pub fn initProcessEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) void {
    if (builtin.os.tag == .windows) {
        const win = @import("pty_windows.zig");
        win.setProcessEnv(gpa, "TERM", "xterm-256color");
        win.setProcessEnv(gpa, "COLORTERM", "truecolor");
        win.setProcessEnv(gpa, "TERM_PROGRAM", "zarp");
        // The PowerShell integration compares it with the PATH that $PROFILE leaves.
        if (env.get("PATH")) |path| win.setProcessEnv(gpa, "ZARP_START_PATH", path);
        // On macOS and Linux the child does this after the fork.
        for (leaked_env) |name| win.unsetProcessEnv(gpa, name);
        // Without the variable, Windows PowerShell makes its own list from the settings of the user.
        if (env.get("PSModulePath")) |folders| {
            if (isOfPowerShell7(folders)) win.unsetProcessEnv(gpa, "PSModulePath");
        }
    }
}

/// Whether PowerShell 7 wrote this `PSModulePath`. It puts the folders of its own modules first,
/// and a Zarp that it starts gets them too. The Windows PowerShell of a tab finds those modules
/// before its own and cannot load them: `Get-ExecutionPolicy` and others fail.
pub fn isOfPowerShell7(module_path: []const u8) bool {
    return std.ascii.findIgnoreCase(module_path, "\\PowerShell\\Modules") != null;
}
