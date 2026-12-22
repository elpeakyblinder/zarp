const std = @import("std");
const builtin = @import("builtin");
const font_mod = @import("font_atlas.zig");
const sanitize = @import("sanitize.zig");

const sdl = font_mod.sdl;

/// Lightweight cross-platform desktop notifier:
/// - Flashes taskbar (Windows) / bounces Dock (macOS) via SDL3 `SDL_FlashWindow`
/// - Sends a genuine native OS notification banner without flashing console windows:
///   * Windows: Win32 `Shell_NotifyIconW` (`NIF_INFO`) bound to Zarp's HWND (zero subprocesses!)
///   * macOS: detached `osascript` `display notification` (strictly sanitized, no shell)
pub const Notifier = struct {
    win_added: bool = false,
    win_hwnd: ?*anyopaque = null,
    last_notify_ms: i64 = 0,

    pub fn init(window: *sdl.SDL_Window) Notifier {
        var self: Notifier = .{};
        if (builtin.os.tag == .windows) {
            const props = sdl.SDL_GetWindowProperties(window);
            if (props != 0) {
                self.win_hwnd = sdl.SDL_GetPointerProperty(props, sdl.SDL_PROP_WINDOW_WIN32_HWND_POINTER, null);
            }
        }
        return self;
    }

    pub fn deinit(self: *Notifier) void {
        if (builtin.os.tag == .windows and self.win_added) {
            if (self.win_hwnd) |hwnd| {
                winRemoveTray(hwnd);
            }
            self.win_added = false;
        }
    }

    pub fn send(
        self: *Notifier,
        window: *sdl.SDL_Window,
        title: []const u8,
        body: []const u8,
        now_ms: i64,
    ) void {
        // Rate-limit bursts (at most 1 OS notification every 4 seconds)
        if (now_ms - self.last_notify_ms < 4000) return;
        self.last_notify_ms = now_ms;

        const flags = sdl.SDL_GetWindowFlags(window);
        if ((flags & sdl.SDL_WINDOW_INPUT_FOCUS) == 0) {
            _ = sdl.SDL_FlashWindow(window, sdl.SDL_FLASH_UNTIL_FOCUSED);
        }

        if (builtin.os.tag == .windows) {
            if (self.win_hwnd) |hwnd| {
                if (winShowBalloon(hwnd, &self.win_added, title, body)) return;
            }
        } else if (builtin.os.tag == .macos) {
            macosNotify(title, body);
        }
    }
};

// ---- Windows Win32 Shell_NotifyIconW (zero subprocesses, native Windows 11 Notification Center) ----

const GUID = extern struct {
    Data1: u32 = 0,
    Data2: u16 = 0,
    Data3: u16 = 0,
    Data4: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
};

const NOTIFYICONDATAW = extern struct {
    cbSize: u32,
    hWnd: ?*anyopaque,
    uID: u32,
    uFlags: u32,
    uCallbackMessage: u32,
    hIcon: ?*anyopaque,
    szTip: [128]u16,
    dwState: u32,
    dwStateMask: u32,
    szInfo: [256]u16,
    uTimeoutOrVersion: u32,
    szInfoTitle: [64]u16,
    dwInfoFlags: u32,
    guidItem: GUID,
    hBalloonIcon: ?*anyopaque,
};

const NIM_ADD: u32 = 0x00000000;
const NIM_MODIFY: u32 = 0x00000001;
const NIM_DELETE: u32 = 0x00000002;
const NIF_ICON: u32 = 0x00000002;
const NIF_TIP: u32 = 0x00000004;
const NIF_INFO: u32 = 0x00000010;
const NIIF_NONE: u32 = 0x00000000;

const win32 = if (builtin.os.tag == .windows) struct {
    extern "shell32" fn Shell_NotifyIconW(dwMessage: u32, lpData: *NOTIFYICONDATAW) callconv(.winapi) c_int;
    extern "kernel32" fn GetModuleHandleW(lpModuleName: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "user32" fn LoadIconW(hInstance: ?*anyopaque, lpIconName: usize) callconv(.winapi) ?*anyopaque;
} else struct {};

/// Fills `dst` with `src` as UTF-16 and zeros after it. The text comes from a program: a byte that
/// is not UTF-8, or a character cut at the end, becomes U+FFFD. It cuts between characters.
pub fn utf8ToUtf16Fixed(dst: []u16, src: []const u8) void {
    @memset(dst, 0);
    var i: usize = 0;
    var o: usize = 0;
    while (i < src.len) {
        var cp: u21 = 0xFFFD;
        var used: usize = 1;
        if (std.unicode.utf8ByteSequenceLength(src[i])) |len| {
            if (len <= src.len - i) {
                if (std.unicode.utf8Decode(src[i .. i + len])) |decoded| {
                    cp = decoded;
                    used = len;
                } else |_| {}
            }
        } else |_| {}

        // The last unit stays zero.
        const units: usize = if (cp > 0xFFFF) 2 else 1;
        if (o + units >= dst.len) return;
        if (units == 2) {
            const v = cp - 0x10000;
            dst[o] = @intCast(0xD800 + (v >> 10));
            dst[o + 1] = @intCast(0xDC00 + (v & 0x3FF));
        } else {
            dst[o] = @intCast(cp);
        }
        o += units;
        i += used;
    }
}

fn winShowBalloon(hwnd: *anyopaque, added: *bool, title: []const u8, body: []const u8) bool {
    if (builtin.os.tag != .windows) return false;
    var nid: NOTIFYICONDATAW = std.mem.zeroes(NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = 0x5A415250; // 'ZARP'
    nid.hIcon = win32.LoadIconW(win32.GetModuleHandleW(null), 1);
    utf8ToUtf16Fixed(&nid.szTip, "Zarp");
    utf8ToUtf16Fixed(&nid.szInfoTitle, title);
    utf8ToUtf16Fixed(&nid.szInfo, body);
    nid.uFlags = NIF_ICON | NIF_TIP | NIF_INFO;
    nid.dwInfoFlags = NIIF_NONE;

    if (!added.*) {
        if (win32.Shell_NotifyIconW(NIM_ADD, &nid) != 0) {
            added.* = true;
            return true;
        }
        return false;
    }
    return win32.Shell_NotifyIconW(NIM_MODIFY, &nid) != 0;
}

fn winRemoveTray(hwnd: *anyopaque) void {
    if (builtin.os.tag != .windows) return;
    var nid: NOTIFYICONDATAW = std.mem.zeroes(NOTIFYICONDATAW);
    nid.cbSize = @sizeOf(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = 0x5A415250;
    _ = win32.Shell_NotifyIconW(NIM_DELETE, &nid);
}

// ---- macOS Native Notification Center via sanitized detached `osascript` ----

const posix_c = if (builtin.os.tag == .macos) struct {
    extern "c" fn fork() std.posix.pid_t;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn waitpid(pid: std.posix.pid_t, status: *c_int, options: c_int) std.posix.pid_t;
} else struct {};

fn sanitizeAppleScript(dst: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    // osascript refuses a script with half a character.
    for (sanitize.truncateUtf8(src, dst.len)) |ch| {
        if (ch < 0x20 or ch == 0x7f) {
            dst[n] = ' ';
            n += 1;
        } else if (ch == '"' or ch == '\\') {
            dst[n] = '\'';
            n += 1;
        } else {
            dst[n] = ch;
            n += 1;
        }
    }
    return dst[0..n];
}

fn macosNotify(title: []const u8, body: []const u8) void {
    if (builtin.os.tag != .macos) return;
    var t_buf: [96]u8 = undefined;
    var b_buf: [160]u8 = undefined;
    const t_clean = sanitizeAppleScript(&t_buf, title);
    const b_clean = sanitizeAppleScript(&b_buf, body);

    var script_buf: [384]u8 = undefined;
    const formatted = std.fmt.bufPrint(
        script_buf[0 .. script_buf.len - 1],
        "display notification \"{s}\" with title \"{s}\"",
        .{ b_clean, t_clean },
    ) catch return;
    script_buf[formatted.len] = 0;
    const script: [:0]const u8 = script_buf[0..formatted.len :0];

    // Double-fork so osascript never leaves a zombie process or blocks UI
    const pid1 = posix_c.fork();
    if (pid1 == 0) {
        const pid2 = posix_c.fork();
        if (pid2 == 0) {
            var argv = [_:null]?[*:0]const u8{
                "osascript",
                "-e",
                script.ptr,
            };
            _ = posix_c.execvp("osascript", &argv);
            posix_c._exit(127);
        }
        posix_c._exit(0);
    } else if (pid1 > 0) {
        var st: c_int = 0;
        _ = posix_c.waitpid(pid1, &st, 0);
    }
}
