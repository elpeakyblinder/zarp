//! Color emoji on macOS: CoreText draws a whole cluster (joined emoji, skin tone, flag, keycap) with
//! Apple Color Emoji into a small RGBA picture. Other systems have no such call; font_atlas.zig
//! uses a font there.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .macos;

const Ref = ?*anyopaque;
const CGPoint = extern struct { x: f64, y: f64 };
const CGSize = extern struct { width: f64, height: f64 };
const CGRect = extern struct { origin: CGPoint, size: CGSize };
const CFRange = extern struct { location: isize, length: isize };

const c = struct {
    extern "c" const kCTFontAttributeName: Ref;
    extern "c" const kCFTypeDictionaryKeyCallBacks: u8;
    extern "c" const kCFTypeDictionaryValueCallBacks: u8;
    extern "c" const kCGColorSpaceSRGB: Ref;

    extern "c" fn CFRelease(obj: Ref) void;
    extern "c" fn CFStringCreateWithCharacters(alloc: Ref, chars: [*]const u16, len: isize) Ref;
    extern "c" fn CFDictionaryCreate(alloc: Ref, keys: *const Ref, values: *const Ref, n: isize, key_cb: *const u8, value_cb: *const u8) Ref;
    extern "c" fn CFAttributedStringCreate(alloc: Ref, str: Ref, attrs: Ref) Ref;

    extern "c" fn CTFontCreateWithName(name: Ref, size: f64, matrix: ?*const anyopaque) Ref;
    extern "c" fn CTFontGetGlyphsForCharacters(font: Ref, chars: [*]const u16, glyphs: [*]u16, len: isize) bool;
    extern "c" fn CTFontGetBoundingRectsForGlyphs(font: Ref, orientation: u32, glyphs: [*]const u16, rects: ?[*]CGRect, len: isize) CGRect;
    extern "c" fn CTLineCreateWithAttributedString(str: Ref) Ref;
    extern "c" fn CTLineGetTypographicBounds(line: Ref, ascent: ?*f64, descent: ?*f64, leading: ?*f64) f64;
    extern "c" fn CTLineDraw(line: Ref, ctx: Ref) void;

    extern "c" fn CGColorSpaceCreateWithName(name: Ref) Ref;
    extern "c" fn CGBitmapContextCreate(data: [*]u8, w: usize, h: usize, bits: usize, row_bytes: usize, space: Ref, info: u32) Ref;
    extern "c" fn CGContextScaleCTM(ctx: Ref, x: f64, y: f64) void;
    extern "c" fn CGContextTranslateCTM(ctx: Ref, x: f64, y: f64) void;
    extern "c" fn CGContextSetTextPosition(ctx: Ref, x: f64, y: f64) void;
    extern "c" fn CGContextSetInterpolationQuality(ctx: Ref, quality: i32) void;
};

/// CoreText picks the right bitmap of the font for the size on screen, so one font object at one
/// size serves every text size.
const font_size = 64.0;

pub const Font = struct {
    font: Ref = null,
    space: Ref = null,
    /// The box that the font gives its pictures. Flags and keycaps are made of glyphs with boxes of
    /// their own, but their picture still has this one.
    box: CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 0, .height = 0 } },
    failed: bool = false,

    pub fn deinit(self: *Font) void {
        if (!supported) return;
        if (self.font) |f| c.CFRelease(f);
        if (self.space) |s| c.CFRelease(s);
        self.* = .{};
    }

    fn load(self: *Font) bool {
        if (self.failed) return false;
        if (self.font != null) return true;
        self.failed = true;
        const name = makeString(&std.unicode.utf8ToUtf16LeStringLiteral("Apple Color Emoji").*) orelse return false;
        defer c.CFRelease(name);
        self.space = c.CGColorSpaceCreateWithName(c.kCGColorSpaceSRGB) orelse return false;
        self.font = c.CTFontCreateWithName(name, font_size, null) orelse return false;
        const face = [_]u16{ 0xD83D, 0xDE00 }; // U+1F600
        var glyphs: [2]u16 = .{ 0, 0 };
        if (!c.CTFontGetGlyphsForCharacters(self.font, &face, &glyphs, 2)) return false;
        self.box = c.CTFontGetBoundingRectsForGlyphs(self.font, 0, &glyphs, null, 1);
        if (self.box.size.height <= 0) return false;
        self.failed = false;
        return true;
    }

    /// Draws the cluster `cps` as large as it fits into `w` by `h` pixels, centered, as straight
    /// (not premultiplied) RGBA. False when the emoji font does not have it.
    pub fn draw(self: *Font, cps: []const u21, w: usize, h: usize, pixels: []u8) bool {
        if (!supported) return false;
        if (w == 0 or h == 0 or pixels.len < w * h * 4 or !self.load()) return false;

        var utf16: [64]u16 = undefined;
        var n: usize = 0;
        for (cps) |cp| {
            if (n + 2 > utf16.len) return false;
            if (cp >= 0x10000) {
                utf16[n] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
                utf16[n + 1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
                n += 2;
            } else {
                utf16[n] = @intCast(cp);
                n += 1;
            }
        }

        // Without this check CoreText would take a glyph of another font.
        const first_units: usize = if (cps[0] >= 0x10000) 2 else 1;
        var glyphs: [2]u16 = .{ 0, 0 };
        if (!c.CTFontGetGlyphsForCharacters(self.font, &utf16, &glyphs, @intCast(first_units)) or glyphs[0] == 0) return false;

        const str = makeString(utf16[0..n]) orelse return false;
        defer c.CFRelease(str);
        const attrs = c.CFDictionaryCreate(null, &c.kCTFontAttributeName, &self.font, 1, &c.kCFTypeDictionaryKeyCallBacks, &c.kCFTypeDictionaryValueCallBacks) orelse return false;
        defer c.CFRelease(attrs);
        const attributed = c.CFAttributedStringCreate(null, str, attrs) orelse return false;
        defer c.CFRelease(attributed);
        const line = c.CTLineCreateWithAttributedString(attributed) orelse return false;
        defer c.CFRelease(line);

        const line_w = c.CTLineGetTypographicBounds(line, null, null, null);
        if (line_w <= 0) return false;
        const box = self.box;

        @memset(pixels[0 .. w * h * 4], 0);
        const premultiplied_last_rgba = 1 | (4 << 12); // kCGImageAlphaPremultipliedLast, big endian
        const ctx = c.CGBitmapContextCreate(pixels.ptr, w, h, 8, w * 4, self.space, premultiplied_last_rgba) orelse return false;
        defer c.CFRelease(ctx);

        const fw: f64 = @floatFromInt(w);
        const fh: f64 = @floatFromInt(h);
        const scale = @min(fw / line_w, fh / box.size.height);
        c.CGContextSetInterpolationQuality(ctx, 3); // high
        c.CGContextTranslateCTM(ctx, (fw - line_w * scale) * 0.5, (fh - box.size.height * scale) * 0.5);
        c.CGContextScaleCTM(ctx, scale, scale);
        c.CGContextSetTextPosition(ctx, 0, -box.origin.y);
        c.CTLineDraw(line, ctx);

        var any = false;
        var i: usize = 0;
        while (i < w * h * 4) : (i += 4) {
            const a: u32 = pixels[i + 3];
            if (a == 0) continue;
            any = true;
            if (a == 255) continue;
            for (pixels[i..][0..3]) |*v| v.* = @intCast(@min(255, (@as(u32, v.*) * 255 + a / 2) / a));
        }
        return any;
    }
};

fn makeString(units: []const u16) Ref {
    return c.CFStringCreateWithCharacters(null, units.ptr, @intCast(units.len));
}
