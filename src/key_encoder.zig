const std = @import("std");
const builtin = @import("builtin");

const ghostty_vt = @import("ghostty-vt");

pub const sdl = @import("sdl");

pub const KeyContext = struct {
    app_cursor_keys: bool = false,
    /// Shift+Enter as its own key. A shell at its prompt does not know it and would print it.
    csi_enter: bool = false,
    /// The layout makes text with Alt (Option on macOS, AltGr): that text comes through
    /// `SDL_EVENT_TEXT_INPUT`, and an ESC + key next to it would type a second key.
    alt_is_text: bool = false,
};

/// Encodes SDL3 key events into standard VT / xterm escape sequences.
/// Printable characters (including Spanish accents, ñ, AltGr symbols) come through
/// `SDL_EVENT_TEXT_INPUT` so keyboard layouts work identically on Windows & macOS.
pub fn encodeKeyDown(
    key: sdl.SDL_Keycode,
    mod: sdl.SDL_Keymod,
    ctx: KeyContext,
    buf: *[32]u8,
) []const u8 {
    const app_cursor_keys = ctx.app_cursor_keys;
    const ctrl = (mod & sdl.SDL_KMOD_CTRL) != 0;
    const alt = (mod & sdl.SDL_KMOD_ALT) != 0;
    const shift = (mod & sdl.SDL_KMOD_SHIFT) != 0;
    if (ctx.alt_is_text and isPrintable(key)) return "";

    const mod_param: u8 = 1 +
        (if (shift) @as(u8, 1) else 0) +
        (if (alt) @as(u8, 2) else 0) +
        (if (ctrl) @as(u8, 4) else 0);

    switch (key) {
        sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => {
            if (shift and ctx.csi_enter) return "\x1b[13;2u"; // Shift+Enter (multiline in Claude Code / modern TUIs!)
            if (alt) return "\x1b\r";
            return "\r";
        },
        sdl.SDLK_BACKSPACE => {
            if (ctrl and shift) return "\x15"; // Ctrl+Shift+Backspace -> clear whole line (RevertLine / kill-whole-line)
            if (builtin.os.tag == .macos and (mod & sdl.SDL_KMOD_GUI) != 0) return "\x15"; // Cmd+Backspace on macOS
            if (ctrl) return "\x17"; // Ctrl+Backspace -> delete previous word (BackwardKillWord)
            if (alt) return "\x1b\x7f"; // Alt/Option+Backspace -> delete previous word
            return "\x7f";
        },
        sdl.SDLK_TAB => {
            if (shift) return "\x1b[Z";
            return "\t";
        },
        sdl.SDLK_ESCAPE => return "\x1b",

        // Arrow keys
        sdl.SDLK_UP => return encodeCursor('A', mod_param, app_cursor_keys, buf),
        sdl.SDLK_DOWN => return encodeCursor('B', mod_param, app_cursor_keys, buf),
        sdl.SDLK_RIGHT => return encodeCursor('C', mod_param, app_cursor_keys, buf),
        sdl.SDLK_LEFT => return encodeCursor('D', mod_param, app_cursor_keys, buf),

        // Navigation keys
        sdl.SDLK_HOME => return encodeCursor('H', mod_param, app_cursor_keys, buf),
        sdl.SDLK_END => return encodeCursor('F', mod_param, app_cursor_keys, buf),
        sdl.SDLK_INSERT => return encodeTilde(2, mod_param, buf),
        sdl.SDLK_DELETE => return encodeTilde(3, mod_param, buf),
        sdl.SDLK_PAGEUP => return encodeTilde(5, mod_param, buf),
        sdl.SDLK_PAGEDOWN => return encodeTilde(6, mod_param, buf),

        // Function keys F1-F12
        sdl.SDLK_F1 => return encodeSS3OrMod('P', mod_param, buf),
        sdl.SDLK_F2 => return encodeSS3OrMod('Q', mod_param, buf),
        sdl.SDLK_F3 => return encodeSS3OrMod('R', mod_param, buf),
        sdl.SDLK_F4 => return encodeSS3OrMod('S', mod_param, buf),
        sdl.SDLK_F5 => return encodeTilde(15, mod_param, buf),
        sdl.SDLK_F6 => return encodeTilde(17, mod_param, buf),
        sdl.SDLK_F7 => return encodeTilde(18, mod_param, buf),
        sdl.SDLK_F8 => return encodeTilde(19, mod_param, buf),
        sdl.SDLK_F9 => return encodeTilde(20, mod_param, buf),
        sdl.SDLK_F10 => return encodeTilde(21, mod_param, buf),
        sdl.SDLK_F11 => return encodeTilde(23, mod_param, buf),
        sdl.SDLK_F12 => return encodeTilde(24, mod_param, buf),

        else => {},
    }

    // Ctrl + letter / symbol (accept both lowercase and uppercase in case of Caps Lock / layout quirks)
    if (ctrl and !alt) {
        if (key >= 'a' and key <= 'z') {
            buf[0] = @intCast((key - 'a') + 1);
            return buf[0..1];
        }
        if (key >= 'A' and key <= 'Z') {
            buf[0] = @intCast((key - 'A') + 1);
            return buf[0..1];
        }
        switch (key) {
            sdl.SDLK_SPACE, sdl.SDLK_2 => {
                buf[0] = 0x00;
                return buf[0..1];
            },
            sdl.SDLK_LEFTBRACKET => {
                buf[0] = 0x1b;
                return buf[0..1];
            },
            sdl.SDLK_BACKSLASH => {
                buf[0] = 0x1c;
                return buf[0..1];
            },
            sdl.SDLK_RIGHTBRACKET => {
                buf[0] = 0x1d;
                return buf[0..1];
            },
            sdl.SDLK_6 => {
                buf[0] = 0x1e;
                return buf[0..1];
            },
            sdl.SDLK_MINUS, sdl.SDLK_SLASH => {
                buf[0] = 0x1f;
                return buf[0..1];
            },
            else => {},
        }
    }

    // Alt + ASCII letter (Meta prefix ESC + char)
    if (alt and !ctrl and key >= 0x20 and key < 0x7f) {
        buf[0] = 0x1b;
        var ch: u8 = @intCast(key);
        if (shift and ch >= 'a' and ch <= 'z') ch -= 32;
        buf[1] = ch;
        return buf[0..2];
    }

    return "";
}

/// True for a key that types a character: letters, digits, symbols and the space bar.
pub fn isPrintable(key: sdl.SDL_Keycode) bool {
    return key >= 0x20 and key != 0x7f and key <= 0x10ffff;
}

/// Encodes a key for a program that turned on the kitty keyboard protocol. Characters typed
/// without Ctrl or Alt stay text and come through `SDL_EVENT_TEXT_INPUT`.
pub fn encodeKitty(
    ev: sdl.SDL_KeyboardEvent,
    opts: ghostty_vt.input.KeyEncodeOptions,
    alt_is_text: bool,
    buf: *[64]u8,
) []const u8 {
    const ctrl = (ev.mod & sdl.SDL_KMOD_CTRL) != 0;
    const alt = (ev.mod & sdl.SDL_KMOD_ALT) != 0;
    const printable = isPrintable(ev.key);
    if (ev.down and printable and !ctrl and (!alt or alt_is_text)) return "";

    var w: std.Io.Writer = .fixed(buf);
    ghostty_vt.input.encodeKey(&w, .{
        .action = if (!ev.down) .release else if (ev.repeat) .repeat else .press,
        .key = kittyKey(ev.key),
        .mods = .{
            .shift = (ev.mod & sdl.SDL_KMOD_SHIFT) != 0,
            .ctrl = ctrl,
            .alt = alt,
            .super = (ev.mod & sdl.SDL_KMOD_GUI) != 0,
            .caps_lock = (ev.mod & sdl.SDL_KMOD_CAPS) != 0,
            .num_lock = (ev.mod & sdl.SDL_KMOD_NUM) != 0,
        },
        .unshifted_codepoint = if (printable) @intCast(ev.key) else 0,
    }, opts) catch return "";
    return w.buffered();
}

/// The keys that have a name in the protocol. The others are known by their character.
fn kittyKey(key: sdl.SDL_Keycode) ghostty_vt.input.Key {
    return switch (key) {
        sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => .enter,
        sdl.SDLK_BACKSPACE => .backspace,
        sdl.SDLK_TAB => .tab,
        sdl.SDLK_ESCAPE => .escape,
        sdl.SDLK_UP => .arrow_up,
        sdl.SDLK_DOWN => .arrow_down,
        sdl.SDLK_RIGHT => .arrow_right,
        sdl.SDLK_LEFT => .arrow_left,
        sdl.SDLK_HOME => .home,
        sdl.SDLK_END => .end,
        sdl.SDLK_INSERT => .insert,
        sdl.SDLK_DELETE => .delete,
        sdl.SDLK_PAGEUP => .page_up,
        sdl.SDLK_PAGEDOWN => .page_down,
        sdl.SDLK_F1 => .f1,
        sdl.SDLK_F2 => .f2,
        sdl.SDLK_F3 => .f3,
        sdl.SDLK_F4 => .f4,
        sdl.SDLK_F5 => .f5,
        sdl.SDLK_F6 => .f6,
        sdl.SDLK_F7 => .f7,
        sdl.SDLK_F8 => .f8,
        sdl.SDLK_F9 => .f9,
        sdl.SDLK_F10 => .f10,
        sdl.SDLK_F11 => .f11,
        sdl.SDLK_F12 => .f12,
        sdl.SDLK_LSHIFT => .shift_left,
        sdl.SDLK_RSHIFT => .shift_right,
        sdl.SDLK_LCTRL => .control_left,
        sdl.SDLK_RCTRL => .control_right,
        sdl.SDLK_LALT => .alt_left,
        sdl.SDLK_RALT => .alt_right,
        sdl.SDLK_LGUI => .meta_left,
        sdl.SDLK_RGUI => .meta_right,
        else => .unidentified,
    };
}

fn encodeCursor(letter: u8, mod_param: u8, app_mode: bool, buf: *[32]u8) []const u8 {
    if (mod_param > 1) {
        return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ mod_param, letter }) catch "";
    }
    buf[0] = 0x1b;
    buf[1] = if (app_mode) 'O' else '[';
    buf[2] = letter;
    return buf[0..3];
}

fn encodeSS3OrMod(letter: u8, mod_param: u8, buf: *[32]u8) []const u8 {
    if (mod_param > 1) {
        return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ mod_param, letter }) catch "";
    }
    buf[0] = 0x1b;
    buf[1] = 'O';
    buf[2] = letter;
    return buf[0..3];
}

fn encodeTilde(code: u8, mod_param: u8, buf: *[32]u8) []const u8 {
    if (mod_param > 1) {
        return std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ code, mod_param }) catch "";
    }
    return std.fmt.bufPrint(buf, "\x1b[{d}~", .{code}) catch "";
}

pub const MouseEventKind = enum {
    press,
    release,
    motion,
    wheel_up,
    wheel_down,
};

/// Encodes VT mouse events (SGR 1006 preferred, X10 fallback).
/// Enables hover previews (`1003` any-event motion), clicks, and scroll in fullscreen TUIs
/// like Claude Code + `image-preview@better-claude`.
pub fn encodeMouse(
    kind: MouseEventKind,
    button_code: u8, // 0=left, 1=middle, 2=right, 3=none(motion)
    col_zero_based: i32,
    row_zero_based: i32,
    mod: sdl.SDL_Keymod,
    sgr_mode: bool,
    buf: *[32]u8,
) []const u8 {
    var cb: u8 = switch (kind) {
        .press => button_code,
        .release => if (sgr_mode) button_code else 3,
        .motion => button_code + 32,
        .wheel_up => 64,
        .wheel_down => 65,
    };

    if ((mod & sdl.SDL_KMOD_SHIFT) != 0) cb |= 4;
    if ((mod & sdl.SDL_KMOD_ALT) != 0) cb |= 8;
    if ((mod & sdl.SDL_KMOD_CTRL) != 0) cb |= 16;

    const cx: u32 = @intCast(@max(@as(i32, 0), col_zero_based) + 1);
    const cy: u32 = @intCast(@max(@as(i32, 0), row_zero_based) + 1);

    if (sgr_mode) {
        const suffix: u8 = if (kind == .release) 'm' else 'M';
        return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ cb, cx, cy, suffix }) catch "";
    }

    // Legacy X10 encoding (clamped to 223)
    if (cx > 223 or cy > 223) return "";
    buf[0] = 0x1b;
    buf[1] = '[';
    buf[2] = 'M';
    buf[3] = cb + 32;
    buf[4] = @intCast(cx + 32);
    buf[5] = @intCast(cy + 32);
    return buf[0..6];
}
