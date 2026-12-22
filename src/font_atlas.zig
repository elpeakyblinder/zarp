const std = @import("std");
const builtin = @import("builtin");
const text_mod = @import("text.zig");
const color_emoji = @import("color_emoji.zig");

pub const sdl = @import("sdl");
pub const ft = @import("freetype");

const font_mono_regular_bytes = @embedFile("font_mono_regular");
const font_mono_bold_bytes = @embedFile("font_mono_bold");
const font_nerd_symbols_bytes = @embedFile("font_nerd_symbols");

/// System fonts tried, in order, when neither JetBrains Mono nor the Nerd Fonts
/// symbols cover a codepoint. Claude Code alone prints several of these (⏺ ⎿ ✻ ✳ ✢ ✽).
/// They are opened lazily from disk on the first miss; paths that do not exist are skipped.
/// On Windows each path is relative to the Windows directory (usually C:\Windows).
const fallback_font_paths: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{
        "\\Fonts\\seguisym.ttf", // Segoe UI Symbol: misc technical, dingbats, arrows, shapes
        "\\Fonts\\seguiemj.ttf", // Segoe UI Emoji (monochrome outlines)
        "\\Fonts\\msyh.ttc", // Microsoft YaHei: CJK
        "\\Fonts\\YuGothM.ttc", // Yu Gothic: Japanese
        "\\Fonts\\malgun.ttf", // Malgun Gothic: Korean
    },
    .macos => &.{
        "/System/Library/Fonts/Apple Symbols.ttf",
        "/System/Library/Fonts/Menlo.ttc",
        "/System/Library/Fonts/ZapfDingbats.ttf",
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/System/Library/Fonts/AppleSDGothicNeo.ttc",
    },
    else => &.{
        "/usr/share/fonts/truetype/noto/NotoSansSymbols2-Regular.ttf",
        "/usr/share/fonts/noto/NotoSansSymbols2-Regular.ttf",
        "/usr/share/fonts/google-noto/NotoSansSymbols2-Regular.ttf",
        "/usr/share/fonts/truetype/noto/NotoEmoji-Regular.ttf",
        "/usr/share/fonts/noto/NotoEmoji-Regular.ttf",
        "/usr/share/fonts/google-noto-emoji-fonts/NotoEmoji-Regular.ttf",
        "/usr/share/fonts/truetype/ancient-scripts/Symbola_hint.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
        "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    },
};
const max_fallback_faces = 8;

/// A font with color emoji for systems without CoreText. FreeType draws the ones made of colored
/// outlines (Segoe UI Emoji, COLR builds of Noto Color Emoji). It has no PNG decoder here, so the
/// bitmap build of Noto Color Emoji does not load: Linux then shows the outlines of an installed
/// text font. No emoji font is embedded: the smallest free one adds more than Zarp's own fonts.
const emoji_font_paths: []const []const u8 = switch (builtin.os.tag) {
    .windows => &.{"\\Fonts\\seguiemj.ttf"},
    .macos => &.{},
    else => &.{
        "/usr/share/fonts/google-noto-color-emoji-fonts/Noto-COLRv1.ttf",
        "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
        "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    },
};

extern "kernel32" fn GetWindowsDirectoryA(buffer: [*]u8, size: u32) callconv(.winapi) u32;

/// Last resort when no font has the codepoint: a lookalike JetBrains Mono does have,
/// so the screen shows a close shape instead of U+FFFD.
fn lookalike(cp: u21) ?u21 {
    return switch (cp) {
        0x23FA => 0x25CF, // ⏺ -> ●
        0x23BF => 0x2514, // ⎿ -> └
        0x2722 => '+', // ✢
        0x2733 => '*', // ✳
        0x2731, 0x2732, 0x2734, 0x2735, 0x2737...0x273D, 0x2726, 0x2727 => 0x2736, // ✻ ✽ ✦ ... -> ✶
        0x23F5 => 0x25B8, // ⏵ -> ▸
        0x23F8 => 0x2016, // ⏸ -> ‖
        0x2714 => 0x2713, // ✔ -> ✓
        0x2718 => 0x2717, // ✘ -> ✗
        0x2610 => 0x25A1, // ☐ -> □
        0x2611 => 0x25A0, // ☑ -> ■
        0x2612 => 0x22A0, // ☒ -> ⊠
        0x21B5 => 0x23CE, // ↵ -> ⏎
        0x23BA => 0x203E, // ⎺ -> ‾
        // Half of a flag: without a font that has flags, the country code reads better than two boxes
        0x1F1E6...0x1F1FF => 'A' + (cp - 0x1F1E6),
        else => null,
    };
}

pub const GlyphKey = struct {
    cp: u21,
    px_size: u16,
    bold: bool,
    /// Terminal cell is double width (CJK, some emoji): fallback glyphs may fill two cells.
    wide: bool = false,
    /// The program asked for the plain shape of an emoji (U+FE0E).
    text: bool = false,
};

/// Marks repeated under every cell of a run. They are drawn here and not by a font.
pub const SpriteKind = enum { curly, dotted, dashed };

const SpriteKey = struct { kind: SpriteKind, w: u16, h: u16, line: u16 };

pub const Glyph = struct {
    tu0: f32,
    tv0: f32,
    tu1: f32,
    tv1: f32,
    w: f32,
    h: f32,
    bearing_x: f32,
    bearing_y: f32,
    advance: f32,
    has_pixels: bool,
    /// The pixels have their own colors: draw them with a white tint.
    color: bool = false,
    /// No font has the character: this is the replacement sign.
    missing: bool = false,

    const empty = Glyph{ .tu0 = 0, .tv0 = 0, .tu1 = 0, .tv1 = 0, .w = 0, .h = 0, .bearing_x = 0, .bearing_y = 0, .advance = 0, .has_pixels = false };
};

/// How to draw one grapheme cluster: a glyph and the marks that go over it.
pub const Shape = struct {
    base: ?Glyph,
    marks: []const u21 = &.{},
    advance: f32,
};

pub const FontMetrics = struct {
    cell_w: f32,
    cell_h: f32,
    ascender: f32,
    descender: f32,
};

/// The side of the glyph atlas, in pixels. It starts small (4 MB of texture) and doubles when it
/// fills, up to `max_atlas_size` (16 MB). A terminal font at one size fills a fraction of the
/// small one.
pub const initial_atlas_size: i32 = 1024;
pub const max_atlas_size: i32 = 2048;

/// Glyphs without pixels take no room in the atlas, so a full atlas alone does not bound the map.
const max_cached_glyphs = 16384;

pub const FontAtlas = struct {
    gpa: std.mem.Allocator,
    renderer: *sdl.SDL_Renderer,
    ft_lib: ft.FT_Library,
    face_regular: ft.FT_Face,
    face_bold: ft.FT_Face,
    face_nerd: ft.FT_Face,

    // System fallback fonts, opened on the first codepoint the embedded fonts lack
    fallback_faces: [max_fallback_faces]ft.FT_Face = @splat(null),
    fallback_count: usize = 0,
    fallbacks_loaded: bool = false,

    texture: *sdl.SDL_Texture,
    size: i32 = initial_atlas_size,
    /// Counts the times the atlas was emptied. Glyphs fetched before a change are stale.
    generation: u32 = 0,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, Glyph) = .empty,
    /// Color pictures of emoji clusters, by a hash of the codepoints and the size. Null: no font has it.
    pictures: std.AutoHashMapUnmanaged(u64, ?Glyph) = .empty,
    sprites: std.AutoHashMapUnmanaged(SpriteKey, Glyph) = .empty,

    emoji_font: color_emoji.Font = .{},
    face_emoji: ft.FT_Face = null,
    face_emoji_loaded: bool = false,

    // Shelf-packer cursor
    pen_x: i32 = 4,
    pen_y: i32 = 4,
    shelf_h: i32 = 0,

    // Scratch pixel buffer for uploading individual glyphs (RGBA32)
    upload_buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, renderer: *sdl.SDL_Renderer) !FontAtlas {
        var ft_lib: ft.FT_Library = null;
        if (ft.FT_Init_FreeType(&ft_lib) != 0) return error.FreeTypeInitFailed;
        errdefer _ = ft.FT_Done_FreeType(ft_lib);

        var face_reg: ft.FT_Face = null;
        if (ft.FT_New_Memory_Face(
            ft_lib,
            font_mono_regular_bytes.ptr,
            @intCast(font_mono_regular_bytes.len),
            0,
            &face_reg,
        ) != 0) return error.FontLoadFailed;
        errdefer _ = ft.FT_Done_Face(face_reg);

        var face_bold: ft.FT_Face = null;
        if (ft.FT_New_Memory_Face(
            ft_lib,
            font_mono_bold_bytes.ptr,
            @intCast(font_mono_bold_bytes.len),
            0,
            &face_bold,
        ) != 0) return error.FontLoadFailed;
        errdefer _ = ft.FT_Done_Face(face_bold);

        var face_nerd: ft.FT_Face = null;
        if (ft.FT_New_Memory_Face(
            ft_lib,
            font_nerd_symbols_bytes.ptr,
            @intCast(font_nerd_symbols_bytes.len),
            0,
            &face_nerd,
        ) != 0) return error.FontLoadFailed;
        errdefer _ = ft.FT_Done_Face(face_nerd);

        const tex = try createAtlasTexture(renderer, initial_atlas_size);
        errdefer sdl.SDL_DestroyTexture(tex);

        return .{
            .gpa = gpa,
            .renderer = renderer,
            .ft_lib = ft_lib,
            .face_regular = face_reg,
            .face_bold = face_bold,
            .face_nerd = face_nerd,
            .texture = tex,
        };
    }

    pub fn deinit(self: *FontAtlas) void {
        self.upload_buf.deinit(self.gpa);
        self.glyphs.deinit(self.gpa);
        self.pictures.deinit(self.gpa);
        self.sprites.deinit(self.gpa);
        self.emoji_font.deinit();
        sdl.SDL_DestroyTexture(self.texture);
        if (self.face_emoji) |face| _ = ft.FT_Done_Face(face);
        for (self.fallback_faces[0..self.fallback_count]) |face| _ = ft.FT_Done_Face(face);
        _ = ft.FT_Done_Face(self.face_nerd);
        _ = ft.FT_Done_Face(self.face_bold);
        _ = ft.FT_Done_Face(self.face_regular);
        _ = ft.FT_Done_FreeType(self.ft_lib);
    }

    fn createAtlasTexture(renderer: *sdl.SDL_Renderer, size: i32) !*sdl.SDL_Texture {
        const tex = sdl.SDL_CreateTexture(
            renderer,
            sdl.SDL_PIXELFORMAT_RGBA32,
            sdl.SDL_TEXTUREACCESS_STATIC,
            size,
            size,
        ) orelse return error.CreateTextureFailed;

        _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
        _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_NEAREST);

        // Seed (0,0)-(2,2) with solid white so we can optionally sample white
        const white: [16]u8 = @splat(255);
        const rect = sdl.SDL_Rect{ .x = 0, .y = 0, .w = 2, .h = 2 };
        _ = sdl.SDL_UpdateTexture(tex, &rect, &white, 2 * 4);
        return tex;
    }

    pub fn resetAtlas(self: *FontAtlas) void {
        self.emptyInto(self.size);
    }

    /// The atlas is full: a larger one if there is room to grow, else the same size, emptied.
    fn growOrReset(self: *FontAtlas) void {
        self.emptyInto(@min(self.size * 2, max_atlas_size));
    }

    fn emptyInto(self: *FontAtlas, size: i32) void {
        self.glyphs.clearRetainingCapacity();
        self.pictures.clearRetainingCapacity();
        self.sprites.clearRetainingCapacity();
        self.pen_x = 4;
        self.pen_y = 4;
        self.shelf_h = 0;
        self.generation +%= 1;
        if (createAtlasTexture(self.renderer, size)) |new_tex| {
            sdl.SDL_DestroyTexture(self.texture);
            self.texture = new_tex;
            self.size = size;
        } else |_| {}
    }

    pub fn measureMetrics(self: *FontAtlas, px_size: u16) FontMetrics {
        const clamped = @max(@as(u16, 8), px_size);
        _ = ft.FT_Set_Pixel_Sizes(self.face_regular, 0, clamped);
        const m = self.face_regular.*.size.*.metrics;
        const asc: f32 = @floatFromInt(m.ascender >> 6);
        const desc: f32 = @floatFromInt(-(m.descender >> 6));
        const raw_h: f32 = @floatFromInt(m.height >> 6);
        // JetBrains Mono already ships with ~1.32em natural line height; avoid inflating it further.
        const cell_h = @ceil(@max(raw_h, asc + desc));

        // Measure 'M' advance for exact monospace cell width
        const g_idx = ft.FT_Get_Char_Index(self.face_regular, 'M');
        var cell_w: f32 = @ceil(@as(f32, @floatFromInt(clamped)) * 0.6);
        if (g_idx != 0 and ft.FT_Load_Glyph(self.face_regular, g_idx, ft.FT_LOAD_DEFAULT) == 0) {
            const adv: f32 = @floatFromInt(self.face_regular.*.glyph.*.advance.x >> 6);
            if (adv > 0) cell_w = adv;
        }

        return .{
            .cell_w = @max(4.0, cell_w),
            .cell_h = @max(8.0, cell_h),
            .ascender = asc,
            .descender = desc,
        };
    }

    pub fn getGlyph(self: *FontAtlas, cp: u21, px_size: u16, bold: bool) ?Glyph {
        return self.getCellGlyph(cp, px_size, bold, false);
    }

    /// Same as getGlyph, for a terminal cell: `wide` lets a fallback glyph fill two cells.
    pub fn getCellGlyph(self: *FontAtlas, cp: u21, px_size: u16, bold: bool, wide: bool) ?Glyph {
        const clamped = @max(@as(u16, 8), px_size);
        const key = GlyphKey{ .cp = cp, .px_size = clamped, .bold = bold, .wide = wide };
        if (self.glyphs.get(key)) |g| return g;
        return self.rasterizeAndCache(key) catch null;
    }

    /// Same as getCellGlyph, for a whole grapheme cluster that takes `cells` cells. The marks of
    /// the result point into `cps`.
    pub fn shape(self: *FontAtlas, cps: []const u21, px_size: u16, bold: bool, cells: u8) Shape {
        const wide = cells == 2;
        const px = @max(@as(u16, 8), px_size);
        if (cps.len > 1) {
            if (text_mod.wantsColor(cps)) {
                if (self.getPicture(cps, px, cells)) |g| return .{ .base = g, .advance = g.advance };
                if (text_mod.isRegionalIndicator(cps[0])) {
                    // No picture of the flag: its two letters, a cell each.
                    const g = self.getCellGlyph(cps[0], px, bold, false);
                    return .{ .base = g, .marks = cps[1..], .advance = self.cellWidth(px) * 2.0 };
                }
                // The first emoji alone: a skin tone or a joined emoji is not a mark to draw over it.
                const g = self.getCellGlyph(cps[0], px, bold, wide);
                return .{ .base = g, .advance = if (g) |v| v.advance else self.cellWidth(px) };
            }
            if (text_mod.wantsText(cps)) {
                const key = GlyphKey{ .cp = cps[0], .px_size = px, .bold = bold, .wide = wide, .text = true };
                const g = self.glyphs.get(key) orelse self.rasterizeAndCache(key) catch null;
                return .{ .base = g, .advance = if (g) |v| v.advance else self.cellWidth(px) };
            }
            const whole = text_mod.composeCluster(cps);
            if (whole.cp != cps[0]) {
                if (self.getCellGlyph(whole.cp, px, bold, wide)) |g| {
                    if (!g.missing) return .{ .base = g, .marks = whole.marks, .advance = g.advance };
                }
            }
        }
        const g = self.getCellGlyph(cps[0], px, bold, wide);
        return .{ .base = g, .marks = cps[1..], .advance = if (g) |v| v.advance else self.cellWidth(px) };
    }

    fn cellWidth(self: *FontAtlas, px_size: u16) f32 {
        return self.measureMetrics(px_size).cell_w;
    }

    fn loadSystemFallbacks(self: *FontAtlas) void {
        if (self.fallbacks_loaded) return;
        self.fallbacks_loaded = true;
        for (fallback_font_paths) |rel| {
            if (self.fallback_count == self.fallback_faces.len) break;
            self.fallback_faces[self.fallback_count] = self.openSystemFont(rel) orelse continue;
            self.fallback_count += 1;
        }
    }

    fn openSystemFont(self: *FontAtlas, rel: []const u8) ?ft.FT_Face {
        var dir_buf: [260]u8 = undefined;
        const dir: []const u8 = if (builtin.os.tag == .windows) blk: {
            const n = GetWindowsDirectoryA(&dir_buf, dir_buf.len);
            break :blk if (n > 0 and n < dir_buf.len) dir_buf[0..n] else "C:\\Windows";
        } else "";

        var path_buf: [512]u8 = undefined;
        if (dir.len + rel.len + 1 > path_buf.len) return null;
        @memcpy(path_buf[0..dir.len], dir);
        @memcpy(path_buf[dir.len..][0..rel.len], rel);
        path_buf[dir.len + rel.len] = 0;
        var face: ft.FT_Face = null;
        if (ft.FT_New_Face(self.ft_lib, &path_buf, 0, &face) != 0) return null;
        return face;
    }

    /// The cluster as one color picture over `cells` cells, or null when no font has it in color.
    pub fn getPicture(self: *FontAtlas, cps: []const u21, px_size: u16, cells: u8) ?Glyph {
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.sliceAsBytes(cps));
        hash.update(&.{ @truncate(px_size), @truncate(px_size >> 8), cells });
        const key = hash.final();
        if (self.pictures.get(key)) |known| return known;
        const g = self.drawPicture(cps, px_size, cells) catch null;
        if (self.pictures.count() >= max_cached_glyphs) self.pictures.clearRetainingCapacity();
        self.pictures.put(self.gpa, key, g) catch {};
        return g;
    }

    fn drawPicture(self: *FontAtlas, cps: []const u21, px_size: u16, cells: u8) !?Glyph {
        const cell = self.measureMetrics(px_size);
        const box_w = cell.cell_w * @as(f32, @floatFromInt(cells));
        if (!color_emoji.supported) return self.drawOutlinePicture(cps[0], px_size, box_w, cell);

        // A square: the shape of the pictures. Flags are wider than tall inside their square.
        const side: i32 = @intFromFloat(@min(box_w, cell.cell_h));
        const bytes: usize = @intCast(side * side * 4);
        try self.upload_buf.resize(self.gpa, bytes);
        if (!self.emoji_font.draw(cps, @intCast(side), @intCast(side), self.upload_buf.items)) return null;
        // The font draws a few signs in plain near-black, which no dark theme shows: those take the
        // color of the text.
        const plain = text_mod.isInkEmoji(cps[0]);
        if (plain) {
            var i: usize = 0;
            while (i < bytes) : (i += 4) @memset(self.upload_buf.items[i..][0..3], 255);
        }
        var g = self.upload(side, side);
        g.color = !plain;
        g.advance = box_w;
        g.bearing_x = @floor((box_w - g.w) * 0.5);
        g.bearing_y = cellTop(cell) - @floor((cell.cell_h - g.h) * 0.5);
        return g;
    }

    /// The first emoji of a cluster from a font with colored outlines. Joined emoji and skin tones
    /// need a text shaper, which Zarp does not have: the first one stands for all.
    fn drawOutlinePicture(self: *FontAtlas, cp: u21, px_size: u16, box_w: f32, cell: FontMetrics) !?Glyph {
        if (!self.face_emoji_loaded) {
            self.face_emoji_loaded = true;
            for (emoji_font_paths) |path| {
                self.face_emoji = self.openSystemFont(path) orelse continue;
                break;
            }
        }
        const face = self.face_emoji orelse return null;
        const index = ft.FT_Get_Char_Index(face, cp);
        if (index == 0) return null;
        const at = try loadFitted(face, index, px_size, box_w, cell, ft.FT_LOAD_COLOR);
        const bmp = face.*.glyph.*.bitmap;
        if (bmp.pixel_mode != ft.FT_PIXEL_MODE_BGRA or bmp.width == 0 or bmp.rows == 0) return null;

        const bw: usize = bmp.width;
        const bh: usize = bmp.rows;
        try self.upload_buf.resize(self.gpa, bw * bh * 4);
        for (0..bh) |row| {
            const line = bmp.buffer + row * @as(usize, @intCast(bmp.pitch));
            for (0..bw) |col| {
                const src = line[col * 4 ..][0..4];
                const dst = self.upload_buf.items[(row * bw + col) * 4 ..][0..4];
                const a: u32 = src[3];
                // FreeType multiplies the colors by alpha; the texture wants them plain.
                for (0..3) |i| dst[i] = if (a == 0) 0 else @intCast(@min(255, (@as(u32, src[2 - i]) * 255 + a / 2) / a));
                dst[3] = src[3];
            }
        }
        var g = self.upload(@intCast(bw), @intCast(bh));
        g.color = true;
        g.advance = box_w;
        g.bearing_x = at.x;
        g.bearing_y = at.y;
        return g;
    }

    /// Height of the top of the cell above the baseline: the renderer pads the text the same way.
    fn cellTop(cell: FontMetrics) f32 {
        return cell.ascender + @round((cell.cell_h - (cell.ascender + cell.descender)) * 0.5);
    }

    /// Loads a glyph of a system font into its face, shrunk and centered into the cell. System fonts
    /// are proportional and sized differently from the terminal font.
    fn loadFitted(face: ft.FT_Face, glyph_index: c_uint, px_size: u16, box_w: f32, cell: FontMetrics, flags: c_long) !struct { x: f32, y: f32 } {
        const load_flags: ft.FT_Int32 = @intCast(ft.FT_LOAD_RENDER | ft.FT_LOAD_TARGET_LIGHT | flags);
        _ = ft.FT_Set_Pixel_Sizes(face, 0, px_size);
        if (ft.FT_Load_Glyph(face, glyph_index, load_flags) != 0) return error.LoadGlyphFailed;
        const slot = face.*.glyph;

        // Keep the glyph's designed vertical center while shrinking it
        const center_y = @as(f32, @floatFromInt(slot.*.bitmap_top)) - @as(f32, @floatFromInt(slot.*.bitmap.rows)) * 0.5;
        var px: u16 = px_size;
        var tries: u8 = 0;
        while (tries < 4) : (tries += 1) {
            const gw: f32 = @floatFromInt(slot.*.bitmap.width);
            const gh: f32 = @floatFromInt(slot.*.bitmap.rows);
            if (gw <= box_w and gh <= cell.cell_h) break;
            const scale = @min(box_w / @max(gw, 1.0), cell.cell_h / @max(gh, 1.0));
            var next: u16 = @intFromFloat(@floor(@as(f32, @floatFromInt(px)) * scale));
            if (next >= px) next = px - 1;
            if (next < 4) break;
            px = next;
            _ = ft.FT_Set_Pixel_Sizes(face, 0, px);
            if (ft.FT_Load_Glyph(face, glyph_index, load_flags) != 0) return error.LoadGlyphFailed;
        }

        const gw: f32 = @floatFromInt(slot.*.bitmap.width);
        const gh: f32 = @floatFromInt(slot.*.bitmap.rows);
        const y = if (px != px_size) @round(center_y + gh * 0.5) else @as(f32, @floatFromInt(slot.*.bitmap_top));
        // Keep the glyph inside the cell row
        const top = cellTop(cell);
        return .{ .x = @floor((box_w - gw) * 0.5), .y = @max(@min(y, top), gh - (cell.cell_h - top)) };
    }

    /// One cell of an underline, `w` by `h` pixels with a stroke of `line`. It joins its copies left
    /// and right without a seam.
    pub fn getSprite(self: *FontAtlas, kind: SpriteKind, w: u16, h: u16, line: u16) ?Glyph {
        const key = SpriteKey{ .kind = kind, .w = w, .h = h, .line = line };
        if (self.sprites.get(key)) |g| return g;
        if (w == 0 or h == 0) return null;
        const bytes = @as(usize, w) * h * 4;
        self.upload_buf.resize(self.gpa, bytes) catch return null;
        const fw: f32 = @floatFromInt(w);
        const fh: f32 = @floatFromInt(h);
        const fl: f32 = @floatFromInt(line);
        for (0..h) |row| {
            for (0..w) |col| {
                const x = @as(f32, @floatFromInt(col)) + 0.5;
                const y = @as(f32, @floatFromInt(row)) + 0.5;
                const alpha: f32 = switch (kind) {
                    .curly => blk: {
                        const amp = @max(0.5, (fh - fl) * 0.5);
                        const angle = x / fw * std.math.tau;
                        const slope = amp * std.math.tau / fw * @cos(angle);
                        const dist = @abs(y - (fh * 0.5 - amp * @sin(angle))) / @sqrt(1.0 + slope * slope);
                        break :blk std.math.clamp(fl * 0.5 + 0.5 - dist, 0.0, 1.0);
                    },
                    // As many dots as fit with gaps of the size of a dot.
                    .dotted => blk: {
                        const period = fw / @max(1.0, @round(fw / (fl * 2.0)));
                        break :blk if (@mod(x, period) < period * 0.5 and y <= fl) 1.0 else 0.0;
                    },
                    // One dash a cell, with half of the gap on each side.
                    .dashed => if (x > fw * 0.18 and x < fw * 0.82 and y <= fl) 1.0 else 0.0,
                };
                const at = (row * w + col) * 4;
                @memset(self.upload_buf.items[at..][0..3], 255);
                self.upload_buf.items[at + 3] = @intFromFloat(@round(alpha * 255.0));
            }
        }
        const g = self.upload(w, h);
        self.sprites.put(self.gpa, key, g) catch {};
        return g;
    }

    /// Copies `upload_buf`, `bw` by `bh` RGBA pixels, to a free place of the atlas.
    fn upload(self: *FontAtlas, bw: i32, bh: i32) Glyph {
        // Shelf pack with 1px padding to avoid texture bleeding
        if (self.pen_x + bw + 2 >= self.size) {
            self.pen_x = 4;
            self.pen_y += self.shelf_h + 2;
            self.shelf_h = 0;
        }
        if (self.pen_y + bh + 2 >= self.size) {
            self.growOrReset();
        }

        const x = self.pen_x;
        const y = self.pen_y;
        self.pen_x += bw + 2;
        if (bh > self.shelf_h) self.shelf_h = bh;

        const dst_rect = sdl.SDL_Rect{ .x = x, .y = y, .w = bw, .h = bh };
        _ = sdl.SDL_UpdateTexture(self.texture, &dst_rect, self.upload_buf.items.ptr, bw * 4);

        const inv_size: f32 = 1.0 / @as(f32, @floatFromInt(self.size));
        var g = Glyph.empty;
        g.tu0 = @as(f32, @floatFromInt(x)) * inv_size;
        g.tv0 = @as(f32, @floatFromInt(y)) * inv_size;
        g.tu1 = @as(f32, @floatFromInt(x + bw)) * inv_size;
        g.tv1 = @as(f32, @floatFromInt(y + bh)) * inv_size;
        g.w = @floatFromInt(bw);
        g.h = @floatFromInt(bh);
        g.has_pixels = true;
        return g;
    }

    fn cache(self: *FontAtlas, key: GlyphKey, g: Glyph) !Glyph {
        if (self.glyphs.count() >= max_cached_glyphs) self.glyphs.clearRetainingCapacity();
        try self.glyphs.put(self.gpa, key, g);
        return g;
    }

    fn rasterizeAndCache(self: *FontAtlas, key: GlyphKey) error{ LoadGlyphFailed, OutOfMemory }!Glyph {
        const cells: u8 = if (key.wide) 2 else 1;
        if (!key.text and text_mod.isEmojiPresentation(key.cp)) {
            if (self.getPicture(&.{key.cp}, key.px_size, cells)) |g| return self.cache(key, g);
        }

        const primary = if (key.bold) self.face_bold else self.face_regular;
        var chosen_face = primary;
        var glyph_index = ft.FT_Get_Char_Index(primary, key.cp);
        // System fonts are proportional and sized differently: shrink and center their glyphs into the cell
        var fit_to_cell = false;

        if (glyph_index == 0) {
            // Fallback 1: Nerd Font Symbols (git branch, folder, terminal, sparkle, checkmarks)
            glyph_index = ft.FT_Get_Char_Index(self.face_nerd, key.cp);
            if (glyph_index != 0) {
                chosen_face = self.face_nerd;
            } else if (key.bold) {
                // Fallback 2: regular JetBrains Mono
                glyph_index = ft.FT_Get_Char_Index(self.face_regular, key.cp);
                if (glyph_index != 0) chosen_face = self.face_regular;
            }
        }

        if (glyph_index == 0) {
            // Fallback 3: system fonts (Segoe UI Symbol, Apple Symbols, Noto, CJK, ...)
            self.loadSystemFallbacks();
            for (self.fallback_faces[0..self.fallback_count]) |face| {
                const idx = ft.FT_Get_Char_Index(face, key.cp);
                if (idx != 0) {
                    glyph_index = idx;
                    chosen_face = face;
                    fit_to_cell = true;
                    break;
                }
            }
        }

        if (glyph_index == 0) {
            // Fallback 4: a lookalike shape from JetBrains Mono
            if (lookalike(key.cp)) |sub| {
                glyph_index = ft.FT_Get_Char_Index(primary, sub);
                chosen_face = primary;
            }
        }

        if (glyph_index == 0) {
            // A symbol that is text by default and that no text font has: its color picture
            if (self.getPicture(&.{key.cp}, key.px_size, cells)) |g| return self.cache(key, g);
        }

        if (glyph_index == 0) {
            // Replacement box or space. All missing characters share its place in the atlas.
            if (key.cp != text_mod.replacement) {
                var g = self.getCellGlyph(text_mod.replacement, key.px_size, false, false) orelse Glyph.empty;
                g.missing = true;
                return self.cache(key, g);
            }
            var none = Glyph.empty;
            none.advance = @as(f32, @floatFromInt(key.px_size)) * 0.6;
            return self.cache(key, none);
        }

        var bearing_x: f32 = 0;
        var bearing_y: f32 = 0;
        var adv: f32 = 0;
        if (fit_to_cell) {
            const cell = self.measureMetrics(key.px_size);
            adv = cell.cell_w * @as(f32, if (key.wide) 2.0 else 1.0);
            const at = try loadFitted(chosen_face, glyph_index, key.px_size, adv, cell, 0);
            bearing_x = at.x;
            bearing_y = at.y;
        } else {
            _ = ft.FT_Set_Pixel_Sizes(chosen_face, 0, key.px_size);
            if (ft.FT_Load_Glyph(chosen_face, glyph_index, ft.FT_LOAD_RENDER | ft.FT_LOAD_TARGET_LIGHT) != 0) {
                return error.LoadGlyphFailed;
            }
            const slot = chosen_face.*.glyph;
            bearing_x = @floatFromInt(slot.*.bitmap_left);
            bearing_y = @floatFromInt(slot.*.bitmap_top);
            adv = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0;
        }

        const bmp = chosen_face.*.glyph.*.bitmap;
        const bw: i32 = @intCast(bmp.width);
        const bh: i32 = @intCast(bmp.rows);
        // A bitmap that is not 8-bit gray (a font with 1-bit strikes) cannot be read as one.
        const readable = bmp.buffer != null and bmp.pixel_mode == ft.FT_PIXEL_MODE_GRAY;

        if (bw == 0 or bh == 0 or !readable) {
            var blank = Glyph.empty;
            blank.bearing_x = bearing_x;
            blank.bearing_y = bearing_y;
            blank.advance = adv;
            return self.cache(key, blank);
        }

        // Convert 8-bit grayscale alpha -> RGBA32 (white RGB + alpha)
        const needed: usize = @intCast(bw * bh * 4);
        try self.upload_buf.resize(self.gpa, needed);
        const pitch: i32 = bmp.pitch;
        const src_ptr = bmp.buffer;

        var row: i32 = 0;
        while (row < bh) : (row += 1) {
            var col: i32 = 0;
            while (col < bw) : (col += 1) {
                const src_idx: usize = @intCast(row * pitch + col);
                const dst_idx: usize = @intCast((row * bw + col) * 4);
                self.upload_buf.items[dst_idx + 0] = 255;
                self.upload_buf.items[dst_idx + 1] = 255;
                self.upload_buf.items[dst_idx + 2] = 255;
                self.upload_buf.items[dst_idx + 3] = src_ptr[src_idx];
            }
        }

        var g = self.upload(bw, bh);
        g.bearing_x = bearing_x;
        g.bearing_y = bearing_y;
        g.advance = adv;
        return self.cache(key, g);
    }

    /// Measure UTF-8 text width in pixels at given pixel size.
    pub fn measureTextWidth(self: *FontAtlas, text: []const u8, px_size: u16, bold: bool) f32 {
        var total: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const cluster = text_mod.nextCluster(text, i);
            i = cluster.end;
            total += self.shape(cluster.codepoints(), px_size, bold, cluster.cells).advance;
        }
        return total;
    }
};
