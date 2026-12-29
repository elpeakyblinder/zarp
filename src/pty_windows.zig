const std = @import("std");
const windows = std.os.windows;
const pty_queue = @import("pty_queue.zig");

pub const SpawnOptions = struct {
    cols: u16,
    rows: u16,
    /// Not used: a pseudoconsole has no size in pixels.
    cell_w_px: u32 = 0,
    cell_h_px: u32 = 0,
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
const INFINITE: DWORD = 0xFFFFFFFF;
const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFFFFFF;
const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;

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

extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;

extern "kernel32" fn CreateEventW(
    lpEventAttributes: ?*SECURITY_ATTRIBUTES,
    bManualReset: BOOL,
    bInitialState: BOOL,
    lpName: ?LPCWSTR,
) callconv(.winapi) ?HANDLE;

extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;

extern "kernel32" fn GetFileAttributesW(lpFileName: LPCWSTR) callconv(.winapi) DWORD;

extern "kernel32" fn GetEnvironmentVariableW(
    lpName: LPCWSTR,
    lpBuffer: ?[*]u16,
    nSize: DWORD,
) callconv(.winapi) DWORD;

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

pub fn unsetProcessEnv(gpa: std.mem.Allocator, key: []const u8) void {
    const k16 = std.unicode.utf8ToUtf16LeAllocZ(gpa, key) catch return;
    defer gpa.free(k16);
    _ = SetEnvironmentVariableW(k16.ptr, null);
}

fn isFolder(path: LPCWSTR) bool {
    const attr = GetFileAttributesW(path);
    return attr != INVALID_FILE_ATTRIBUTES and (attr & FILE_ATTRIBUTE_DIRECTORY) != 0;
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
    closed: std.atomic.Value(bool) = .init(false),
    io: std.Io,
    gpa: std.mem.Allocator,
    /// The folder asked for is not there: the shell started in the home folder.
    cwd_missing: bool = false,
    /// The shell loads Zarp's integration, which marks each prompt.
    has_integration: bool = false,
    /// Guards `hpc`: the watcher thread closes it while the UI thread may resize it.
    hpc_lock: std.Io.Mutex = .init,
    /// Input on its way to the shell. The writer thread sends it: a pipe write can block.
    queue: pty_queue.PendingInput = .{},
    queue_lock: std.Io.Mutex = .init,
    queue_event: ?HANDLE = null,
    writer: ?std.Thread = null,
    watcher: ?std.Thread = null,
    finalized: bool = false,

    pub fn spawn(io: std.Io, gpa: std.mem.Allocator, opts: SpawnOptions) !WindowsPty {
        // Null once closed or handed over, so that no handle is closed twice.
        var pty_in_read: ?HANDLE = null;
        var pty_in_write: ?HANDLE = null;
        var pty_out_read: ?HANDLE = null;
        var pty_out_write: ?HANDLE = null;
        errdefer for ([_]?HANDLE{ pty_in_read, pty_in_write, pty_out_read, pty_out_write }) |h| {
            if (h) |x| _ = CloseHandle(x);
        };

        var r: HANDLE = undefined;
        var wr: HANDLE = undefined;
        if (CreatePipe(&r, &wr, null, 0) == 0) return error.CreatePipeFailed;
        pty_in_read = r;
        pty_in_write = wr;
        if (CreatePipe(&r, &wr, null, 0) == 0) return error.CreatePipeFailed;
        pty_out_read = r;
        pty_out_write = wr;

        const queue_event = CreateEventW(null, 0, 0, null) orelse return error.CreateEventFailed;
        errdefer _ = CloseHandle(queue_event);

        const size = COORD{
            .X = @intCast(@max(@as(u16, 2), opts.cols)),
            .Y = @intCast(@max(@as(u16, 2), opts.rows)),
        };

        var hpc: HPCON = undefined;
        const hr = CreatePseudoConsole(size, pty_in_read.?, pty_out_write.?, 0, &hpc);
        if (hr != 0) {
            return error.CreatePseudoConsoleFailed;
        }
        errdefer {
            // With nobody to read the output, the close waits until the pipe is gone.
            if (pty_out_read) |h| _ = CloseHandle(h);
            pty_out_read = null;
            ClosePseudoConsole(hpc);
        }

        // ConPTY now owns duplicates of the slave pipe ends; close ours immediately
        // so ReadFile receives EOF cleanly when the shell terminates.
        _ = CloseHandle(pty_in_read.?);
        pty_in_read = null;
        _ = CloseHandle(pty_out_write.?);
        pty_out_write = null;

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

        // CreateProcessW fails when the folder is not there (a drive that is not connected).
        // Start in the home folder then, so the tab is not lost.
        var home_buf: [520]u16 = undefined;
        var start_dir: ?LPCWSTR = if (cwd_w) |w| w.ptr else null;
        const cwd_missing = if (start_dir) |d| !isFolder(d) else false;
        if (cwd_missing) {
            const n = GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"), &home_buf, home_buf.len);
            start_dir = null;
            if (n > 0 and n < home_buf.len) {
                home_buf[n] = 0;
                const home: LPCWSTR = home_buf[0..n :0].ptr;
                if (isFolder(home)) start_dir = home;
            }
        }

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
            start_dir,
            &si.StartupInfo,
            &pi,
        );
        if (ok == 0) {
            return error.CreateProcessFailed;
        }

        if (pi.hThread) |th| _ = CloseHandle(th);

        return .{
            .hpc = hpc,
            .in_write = pty_in_write,
            .out_read = pty_out_read,
            .process_handle = pi.hProcess,
            .io = io,
            .gpa = gpa,
            .cwd_missing = cwd_missing,
            .has_integration = opts.shell_override.len == 0 and opts.integration_script.len > 0,
            .queue_event = queue_event,
        };
    }

    /// Starts the helper threads. Call once `self` has its final address.
    pub fn start(self: *WindowsPty) void {
        self.writer = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, writerMain, .{self}) catch null;
        self.watcher = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, watcherMain, .{self}) catch null;
    }

    /// The pseudoconsole keeps the output pipe open after the shell exits. This closes it then,
    /// so the reader gets the last output and the end, and the tab closes. It runs on its own
    /// thread: before Windows 11 24H2 the call waits until the reader took all the output.
    fn watcherMain(self: *WindowsPty) void {
        if (self.process_handle) |ph| _ = WaitForSingleObject(ph, INFINITE);
        self.closeConsole();
    }

    fn closeConsole(self: *WindowsPty) void {
        const hpc = blk: {
            self.hpc_lock.lockUncancelable(self.io);
            defer self.hpc_lock.unlock(self.io);
            const h = self.hpc;
            self.hpc = null;
            break :blk h;
        };
        if (hpc) |h| ClosePseudoConsole(h);
    }

    fn writerMain(self: *WindowsPty) void {
        var buf: [4096]u8 = undefined;
        while (!self.closed.load(.acquire)) {
            const n = self.takeQueued(&buf);
            if (n == 0) {
                _ = WaitForSingleObject(self.queue_event.?, INFINITE);
                continue;
            }
            if (!self.writePipe(buf[0..n])) return;
        }
    }

    fn takeQueued(self: *WindowsPty, buf: []u8) usize {
        self.queue_lock.lockUncancelable(self.io);
        defer self.queue_lock.unlock(self.io);
        const data = self.queue.pending();
        const n = @min(data.len, buf.len);
        @memcpy(buf[0..n], data[0..n]);
        if (n > 0) self.queue.consume(self.gpa, n);
        return n;
    }

    /// Returns false when the pseudoconsole is gone.
    fn writePipe(self: *WindowsPty, data: []const u8) bool {
        const h = self.in_write orelse return false;
        var offset: usize = 0;
        while (offset < data.len) {
            var written: DWORD = 0;
            const chunk = data[offset..];
            const ok = WriteFile(h, chunk.ptr, @intCast(chunk.len), &written, null);
            if (ok == 0 or written == 0) return false;
            offset += @intCast(written);
        }
        return true;
    }

    /// Blocks until output is available. Returns 0 at the end of the output.
    pub fn read(self: *WindowsPty, buf: []u8) !usize {
        const h = self.out_read orelse return 0;
        while (true) {
            var bytes_read: DWORD = 0;
            // Broken pipe / ConPTY closed -> EOF
            if (ReadFile(h, buf.ptr, @intCast(buf.len), &bytes_read, null) == 0) return 0;
            if (bytes_read > 0) return @intCast(bytes_read);
        }
    }

    /// Sends what the user typed, pasted or clicked. Never waits: see `pty_queue`.
    /// Ctrl+C while input waits drops that input, so it does not stand in line.
    pub fn write(self: *WindowsPty, data: []const u8) !void {
        if (self.closed.load(.acquire) or data.len == 0) return;
        {
            self.queue_lock.lockUncancelable(self.io);
            defer self.queue_lock.unlock(self.io);
            if (pty_queue.isInterrupt(data) and !self.queue.isEmpty()) {
                self.queue.cancelInput(self.gpa) catch self.queue.clear(self.gpa);
            }
            try self.queue.addInput(self.gpa, data);
        }
        self.wakeWriter();
    }

    /// Sends the answer of the terminal to a query. Never waits, and never lands inside a paste.
    pub fn writeReply(self: *WindowsPty, data: []const u8) void {
        if (self.closed.load(.acquire)) return;
        {
            self.queue_lock.lockUncancelable(self.io);
            defer self.queue_lock.unlock(self.io);
            self.queue.addReply(self.gpa, data) catch return;
        }
        self.wakeWriter();
    }

    /// Sends a mouse motion or a wheel step. While the program is busy only the last one waits.
    pub fn writeEvent(self: *WindowsPty, data: []const u8) void {
        if (self.closed.load(.acquire)) return;
        {
            self.queue_lock.lockUncancelable(self.io);
            defer self.queue_lock.unlock(self.io);
            self.queue.addEvent(self.gpa, data) catch return;
        }
        self.wakeWriter();
    }

    /// Whether the program left something unread. The pseudoconsole does not tell.
    pub fn hasUnread(_: *WindowsPty) ?bool {
        return null;
    }

    fn wakeWriter(self: *WindowsPty) void {
        if (self.queue_event) |e| _ = SetEvent(e);
        if (self.writer != null) return;
        // No writer thread (the system refused one): send from here.
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = self.takeQueued(&buf);
            if (n == 0 or !self.writePipe(buf[0..n])) return;
        }
    }

    pub fn resize(self: *WindowsPty, cols: u16, rows: u16, cell_w_px: u32, cell_h_px: u32) !void {
        _ = cell_w_px;
        _ = cell_h_px;
        if (self.closed.load(.acquire)) return;
        self.hpc_lock.lockUncancelable(self.io);
        defer self.hpc_lock.unlock(self.io);
        const hpc = self.hpc orelse return;
        const size = COORD{
            .X = @intCast(@max(@as(u16, 2), cols)),
            .Y = @intCast(@max(@as(u16, 2), rows)),
        };
        _ = ResizePseudoConsole(hpc, size);
    }

    /// Ends the shell. Never waits: the watcher thread sees the end and closes the pseudoconsole.
    pub fn close(self: *WindowsPty) void {
        if (self.closed.swap(true, .acq_rel)) return;
        if (self.process_handle) |ph| _ = TerminateProcess(ph, 0);
        if (self.queue_event) |e| _ = SetEvent(e);
    }

    /// Releases everything. Call only after the reader thread exited.
    pub fn finalize(self: *WindowsPty) void {
        self.close();
        if (self.finalized) return;
        self.finalized = true;
        if (self.watcher == null) self.closeConsole();
        // The pseudoconsole may still print: until somebody reads that, it does not close.
        var sink: [4096]u8 = undefined;
        while ((self.read(&sink) catch 0) > 0) {}
        if (self.watcher) |t| t.join();
        // The end of the pseudoconsole broke the pipe, so a blocked write returned.
        if (self.writer) |t| t.join();
        for ([_]?HANDLE{ self.in_write, self.out_read, self.process_handle, self.queue_event }) |h| {
            if (h) |x| _ = CloseHandle(x);
        }
        self.in_write = null;
        self.out_read = null;
        self.process_handle = null;
        self.queue_event = null;
        self.queue.deinit(self.gpa);
    }
};
