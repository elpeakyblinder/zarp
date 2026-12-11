const std = @import("std");
const windows = std.os.windows;

pub const SpawnOptions = struct {
    cols: u16,
    rows: u16,
    cwd: []const u8,
    shell_override: []const u8 = "",
    integration_script: []const u8 = "",
    /// Session secret for the shell integration (hex).
    nonce: []const u8 = "",
};

const HPCON = *anyopaque;
const HANDLE = *anyopaque;
const BOOL = c_int;
const DWORD = u32;
const HRESULT = i32;
const LPVOID = *anyopaque;
const LPCVOID = *const anyopaque;
const LPCWSTR = [*:0]const u16;
const LPWSTR = [*:0]u16;

const COORD = extern struct {
    X: i16,
    Y: i16,
};

const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD = @sizeOf(SECURITY_ATTRIBUTES),
    lpSecurityDescriptor: ?LPVOID = null,
    bInheritHandle: BOOL = 0,
};

const STARTUPINFOW = extern struct {
    cb: DWORD = @sizeOf(STARTUPINFOW),
    lpReserved: ?LPWSTR = null,
    lpDesktop: ?LPWSTR = null,
    lpTitle: ?LPWSTR = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

const STARTUPINFOEXW = extern struct {
    StartupInfo: STARTUPINFOW = .{},
    lpAttributeList: ?LPVOID = null,
};

const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE = null,
    hThread: ?HANDLE = null,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
};

const EXTENDED_STARTUPINFO_PRESENT: DWORD = 0x00080000;
const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x00020016;
const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
const STARTF_USESTDHANDLES: DWORD = 0x00000100;

extern "kernel32" fn CreatePipe(
    hReadPipe: *HANDLE,
    hWritePipe: *HANDLE,
    lpPipeAttributes: ?*SECURITY_ATTRIBUTES,
    nSize: DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn CreatePseudoConsole(
    size: COORD,
    hInput: HANDLE,
    hOutput: HANDLE,
    dwFlags: DWORD,
    phPC: *HPCON,
) callconv(.winapi) HRESULT;

extern "kernel32" fn ResizePseudoConsole(
    hPC: HPCON,
    size: COORD,
) callconv(.winapi) HRESULT;

extern "kernel32" fn ClosePseudoConsole(
    hPC: HPCON,
) callconv(.winapi) void;

extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?LPVOID,
    dwAttributeCount: DWORD,
    dwFlags: DWORD,
    lpSize: *usize,
) callconv(.winapi) BOOL;

extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: LPVOID,
    dwFlags: DWORD,
    Attribute: usize,
    lpValue: ?LPVOID,
    cbSize: usize,
    lpPreviousValue: ?LPVOID,
    lpReturnSize: ?*usize,
) callconv(.winapi) BOOL;

extern "kernel32" fn DeleteProcThreadAttributeList(
    lpAttributeList: LPVOID,
) callconv(.winapi) void;

extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?LPCWSTR,
    lpCommandLine: ?LPWSTR,
    lpProcessAttributes: ?*SECURITY_ATTRIBUTES,
    lpThreadAttributes: ?*SECURITY_ATTRIBUTES,
    bInheritHandles: BOOL,
    dwCreationFlags: DWORD,
    lpEnvironment: ?LPVOID,
    lpCurrentDirectory: ?LPCWSTR,
    lpStartupInfo: *STARTUPINFOW,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(.winapi) BOOL;

extern "kernel32" fn ReadFile(
    hFile: HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: DWORD,
    lpNumberOfBytesRead: *DWORD,
    lpOverlapped: ?LPVOID,
) callconv(.winapi) BOOL;

extern "kernel32" fn WriteFile(
    hFile: HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: DWORD,
    lpNumberOfBytesWritten: *DWORD,
    lpOverlapped: ?LPVOID,
) callconv(.winapi) BOOL;

extern "kernel32" fn TerminateProcess(
    hProcess: HANDLE,
    uExitCode: u32,
) callconv(.winapi) BOOL;

extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

extern "kernel32" fn SetConsoleCtrlHandler(
    HandlerRoutine: ?*const anyopaque,
    Add: BOOL,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn SetEnvironmentVariableW(
    lpName: LPCWSTR,
    lpValue: ?LPCWSTR,
) callconv(.winapi) BOOL;

extern "user32" fn IsClipboardFormatAvailable(format: u32) callconv(.winapi) BOOL;

/// Checks if the Windows clipboard currently holds an image (CF_DIB / CF_DIBV5 / CF_BITMAP).
pub fn hasClipboardImage() bool {
    const CF_BITMAP: u32 = 2;
    const CF_DIB: u32 = 8;
    const CF_DIBV5: u32 = 17;
    return IsClipboardFormatAvailable(CF_DIB) != 0 or
        IsClipboardFormatAvailable(CF_DIBV5) != 0 or
        IsClipboardFormatAvailable(CF_BITMAP) != 0;
}

pub fn setProcessEnv(gpa: std.mem.Allocator, key: []const u8, val: []const u8) void {
    const k16 = std.unicode.utf8ToUtf16LeAllocZ(gpa, key) catch return;
    defer gpa.free(k16);
    const v16 = std.unicode.utf8ToUtf16LeAllocZ(gpa, val) catch return;
    defer gpa.free(v16);
    _ = SetEnvironmentVariableW(k16.ptr, v16.ptr);
}

pub const WindowsPty = struct {
    hpc: ?HPCON = null,
    in_write: ?HANDLE = null,
    out_read: ?HANDLE = null,
    process_handle: ?HANDLE = null,
    thread_handle: ?HANDLE = null,
    closed: std.atomic.Value(bool) = .init(false),

    pub fn spawn(gpa: std.mem.Allocator, opts: SpawnOptions) !WindowsPty {
        var pty_in_read: HANDLE = undefined;
        var pty_in_write: HANDLE = undefined;
        var pty_out_read: HANDLE = undefined;
        var pty_out_write: HANDLE = undefined;

        if (CreatePipe(&pty_in_read, &pty_in_write, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            _ = CloseHandle(pty_in_read);
            _ = CloseHandle(pty_in_write);
        }

        if (CreatePipe(&pty_out_read, &pty_out_write, null, 0) == 0) {
            return error.CreatePipeFailed;
        }
        errdefer {
            _ = CloseHandle(pty_out_read);
            _ = CloseHandle(pty_out_write);
        }

        const size = COORD{
            .X = @intCast(@max(@as(u16, 2), opts.cols)),
            .Y = @intCast(@max(@as(u16, 2), opts.rows)),
        };

        var hpc: HPCON = undefined;
        const hr = CreatePseudoConsole(size, pty_in_read, pty_out_write, 0, &hpc);
        if (hr != 0) {
            return error.CreatePseudoConsoleFailed;
        }

        // ConPTY now owns duplicates of the slave pipe ends; close ours immediately
        // so ReadFile receives EOF cleanly when the shell terminates.
        _ = CloseHandle(pty_in_read);
        _ = CloseHandle(pty_out_write);

        errdefer {
            ClosePseudoConsole(hpc);
            _ = CloseHandle(pty_in_write);
            _ = CloseHandle(pty_out_read);
        }

        // Build STARTUPINFOEXW with PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
        var attr_size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
        const attr_mem = try gpa.alignedAlloc(u8, .@"8", attr_size);
        defer gpa.free(attr_mem);

        if (InitializeProcThreadAttributeList(attr_mem.ptr, 1, 0, &attr_size) == 0) {
            return error.AttrListInitFailed;
        }
        defer DeleteProcThreadAttributeList(attr_mem.ptr);

        if (UpdateProcThreadAttribute(
            attr_mem.ptr,
            0,
            PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
            hpc,
            @sizeOf(HPCON),
            null,
            null,
        ) == 0) {
            return error.AttrListUpdateFailed;
        }

        var si = STARTUPINFOEXW{
            .StartupInfo = .{
                .cb = @sizeOf(STARTUPINFOEXW),
                .dwFlags = STARTF_USESTDHANDLES,
            },
            .lpAttributeList = attr_mem.ptr,
        };

        // Construct command line (PowerShell with OSC 133/7 shell integration by default)
        // The integration is read as text and run as a script block, so it does not depend on
        // the execution policy. The policy the user chose stays; only `Restricted` (the Windows
        // default, which blocks the `npm`/`pnpm` shims) rises to `RemoteSigned` for this shell.
        const script_q = try std.mem.replaceOwned(u8, gpa, opts.integration_script, "'", "''");
        defer gpa.free(script_q);
        const cmdline_utf8 = if (opts.shell_override.len > 0)
            try gpa.dupe(u8, opts.shell_override)
        else if (opts.integration_script.len > 0)
            try std.fmt.allocPrint(
                gpa,
                "powershell.exe -NoLogo -NoExit -Command \"if ((Get-ExecutionPolicy) -eq 'Restricted') {{ Set-ExecutionPolicy -Scope Process -ExecutionPolicy RemoteSigned -Force }}; $env:ZARP_NONCE='{s}'; if (Test-Path -LiteralPath '{s}') {{ . ([scriptblock]::Create([System.IO.File]::ReadAllText('{s}'))) }}\"",
                .{ opts.nonce, script_q, script_q },
            )
        else
            try gpa.dupe(u8, "powershell.exe -NoLogo");
        defer gpa.free(cmdline_utf8);

        const cmdline_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, cmdline_utf8);
        defer gpa.free(cmdline_w);

        const cwd_w: ?[:0]u16 = if (opts.cwd.len > 0)
            try std.unicode.utf8ToUtf16LeAllocZ(gpa, opts.cwd)
        else
            null;
        defer if (cwd_w) |w| gpa.free(w);

        // Children inherit the "ignore Ctrl+C" flag. If Zarp itself was started with it
        // set (by a launcher, a shortcut or a parent console), ConPTY turns the ^C byte into
        // CTRL_C_EVENT but the shell and its commands ignore it, so Ctrl+C cannot stop
        // `pnpm install`, `ping -t`, etc. Clear the flag so every spawned shell gets it off.
        _ = SetConsoleCtrlHandler(null, 0);

        var pi: PROCESS_INFORMATION = .{};
        const ok = CreateProcessW(
            null,
            cmdline_w.ptr,
            null,
            null,
            0,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
            null,
            if (cwd_w) |w| w.ptr else null,
            &si.StartupInfo,
            &pi,
        );
        if (ok == 0) {
            return error.CreateProcessFailed;
        }

        return .{
            .hpc = hpc,
            .in_write = pty_in_write,
            .out_read = pty_out_read,
            .process_handle = pi.hProcess,
            .thread_handle = pi.hThread,
        };
    }

    pub fn read(self: *WindowsPty, buf: []u8) !usize {
        if (self.closed.load(.acquire)) return 0;
        const h = self.out_read orelse return 0;
        var bytes_read: DWORD = 0;
        const ok = ReadFile(h, buf.ptr, @intCast(buf.len), &bytes_read, null);
        if (ok == 0) {
            return 0; // Broken pipe / ConPTY closed -> EOF
        }
        return @intCast(bytes_read);
    }

    pub fn write(self: *WindowsPty, data: []const u8) !void {
        if (self.closed.load(.acquire) or data.len == 0) return;
        const h = self.in_write orelse return;
        var offset: usize = 0;
        while (offset < data.len) {
            var written: DWORD = 0;
            const chunk = data[offset..];
            const ok = WriteFile(h, chunk.ptr, @intCast(chunk.len), &written, null);
            if (ok == 0 or written == 0) return error.WriteFailed;
            offset += @intCast(written);
        }
    }

    pub fn resize(self: *WindowsPty, cols: u16, rows: u16) !void {
        if (self.closed.load(.acquire)) return;
        const hpc = self.hpc orelse return;
        const size = COORD{
            .X = @intCast(@max(@as(u16, 2), cols)),
            .Y = @intCast(@max(@as(u16, 2), rows)),
        };
        _ = ResizePseudoConsole(hpc, size);
    }

    pub fn close(self: *WindowsPty) void {
        if (self.closed.swap(true, .acq_rel)) return;
        if (self.hpc) |hpc| {
            ClosePseudoConsole(hpc);
            self.hpc = null;
        }
        if (self.process_handle) |ph| {
            _ = TerminateProcess(ph, 0);
            _ = CloseHandle(ph);
            self.process_handle = null;
        }
        if (self.thread_handle) |th| {
            _ = CloseHandle(th);
            self.thread_handle = null;
        }
        if (self.in_write) |h| {
            _ = CloseHandle(h);
            self.in_write = null;
        }
        if (self.out_read) |h| {
            _ = CloseHandle(h);
            self.out_read = null;
        }
    }
};
