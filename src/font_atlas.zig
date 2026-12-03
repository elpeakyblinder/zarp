const std = @import("std");

pub const sdl = @import("sdl");
pub const ft = @import("freetype");

const font_mono_regular_bytes = @embedFile("font_mono_regular");
const font_mono_bold_bytes = @embedFile("font_mono_bold");
const font_nerd_symbols_bytes = @embedFile("font_nerd_symbols");

pub const GlyphKey = struct {
    cp: u21,
    px_size: u16,
    bold: bool,
};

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
};

pub const FontMetrics = struct {
    cell_w: f32,
    cell_h: f32,
    ascender: f32,
    descender: f32,
};

pub const ATLAS_SIZE: i32 = 2048;

pub const FontAtlas = struct {
    gpa: std.mem.Allocator,
    renderer: *sdl.SDL_Renderer,
    ft_lib: ft.FT_Library,
    face_regular: ft.FT_Face,
    face_bold: ft.FT_Face,
    face_nerd: ft.FT_Face,

    texture: *sdl.SDL_Texture,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, Glyph) = .empty,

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

        const tex = try createAtlasTexture(renderer);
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
        sdl.SDL_DestroyTexture(self.texture);
        _ = ft.FT_Done_Face(self.face_nerd);
        _ = ft.FT_Done_Face(self.face_bold);
        _ = ft.FT_Done_Face(self.face_regular);
        _ = ft.FT_Done_FreeType(self.ft_lib);
    }

    fn createAtlasTexture(renderer: *sdl.SDL_Renderer) !*sdl.SDL_Texture {
        const tex = sdl.SDL_CreateTexture(
            renderer,
            sdl.SDL_PIXELFORMAT_RGBA32,
            sdl.SDL_TEXTUREACCESS_STATIC,
            ATLAS_SIZE,
            ATLAS_SIZE,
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
        self.glyphs.clearRetainingCapacity();
        self.pen_x = 4;
        self.pen_y = 4;
        self.shelf_h = 0;
        if (createAtlasTexture(self.renderer)) |new_tex| {
            sdl.SDL_DestroyTexture(self.texture);
            self.texture = new_tex;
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
        const clamped = @max(@as(u16, 8), px_size);
        const key = GlyphKey{ .cp = cp, .px_size = clamped, .bold = bold };
        if (self.glyphs.get(key)) |g| return g;
        return self.rasterizeAndCache(key) catch null;
    }

    fn rasterizeAndCache(self: *FontAtlas, key: GlyphKey) !Glyph {
        const primary = if (key.bold) self.face_bold else self.face_regular;
        var chosen_face = primary;
        var glyph_index = ft.FT_Get_Char_Index(primary, key.cp);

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
            // Replacement box or space
            glyph_index = ft.FT_Get_Char_Index(self.face_regular, 0xFFFD);
            chosen_face = self.face_regular;
            if (glyph_index == 0) {
                const empty = Glyph{
                    .tu0 = 0,
                    .tv0 = 0,
                    .tu1 = 0,
                    .tv1 = 0,
                    .w = 0,
                    .h = 0,
                    .bearing_x = 0,
                    .bearing_y = 0,
                    .advance = @as(f32, @floatFromInt(key.px_size)) * 0.6,
                    .has_pixels = false,
                };
                try self.glyphs.put(self.gpa, key, empty);
                return empty;
            }
        }

        _ = ft.FT_Set_Pixel_Sizes(chosen_face, 0, key.px_size);
        if (ft.FT_Load_Glyph(chosen_face, glyph_index, ft.FT_LOAD_RENDER | ft.FT_LOAD_TARGET_LIGHT) != 0) {
            return error.LoadGlyphFailed;
        }

        const slot = chosen_face.*.glyph;
        const bmp = slot.*.bitmap;
        const bw: i32 = @intCast(bmp.width);
        const bh: i32 = @intCast(bmp.rows);
        const adv: f32 = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0;

        if (bw == 0 or bh == 0) {
            const blank = Glyph{
                .tu0 = 0,
                .tv0 = 0,
                .tu1 = 0,
                .tv1 = 0,
                .w = 0,
                .h = 0,
                .bearing_x = @floatFromInt(slot.*.bitmap_left),
                .bearing_y = @floatFromInt(slot.*.bitmap_top),
                .advance = adv,
                .has_pixels = false,
            };
            try self.glyphs.put(self.gpa, key, blank);
            return blank;
        }

        // Shelf pack with 1px padding to avoid texture bleeding
        if (self.pen_x + bw + 2 >= ATLAS_SIZE) {
            self.pen_x = 4;
            self.pen_y += self.shelf_h + 2;
            self.shelf_h = 0;
        }
        if (self.pen_y + bh + 2 >= ATLAS_SIZE) {
            // Atlas full (very rare — reset and re-pack fresh)
            self.resetAtlas();
        }

        const x = self.pen_x;
        const y = self.pen_y;
        self.pen_x += bw + 2;
        if (bh > self.shelf_h) self.shelf_h = bh;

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
                const alpha: u8 = if (src_ptr != null) src_ptr[src_idx] else 0;
                self.upload_buf.items[dst_idx + 0] = 255;
                self.upload_buf.items[dst_idx + 1] = 255;
                self.upload_buf.items[dst_idx + 2] = 255;
                self.upload_buf.items[dst_idx + 3] = alpha;
            }
        }

        const dst_rect = sdl.SDL_Rect{ .x = x, .y = y, .w = bw, .h = bh };
        _ = sdl.SDL_UpdateTexture(self.texture, &dst_rect, self.upload_buf.items.ptr, bw * 4);

        const inv_size: f32 = 1.0 / @as(f32, @floatFromInt(ATLAS_SIZE));
        const g = Glyph{
            .tu0 = @as(f32, @floatFromInt(x)) * inv_size,
            .tv0 = @as(f32, @floatFromInt(y)) * inv_size,
            .tu1 = @as(f32, @floatFromInt(x + bw)) * inv_size,
            .tv1 = @as(f32, @floatFromInt(y + bh)) * inv_size,
            .w = @floatFromInt(bw),
            .h = @floatFromInt(bh),
            .bearing_x = @floatFromInt(slot.*.bitmap_left),
            .bearing_y = @floatFromInt(slot.*.bitmap_top),
            .advance = adv,
            .has_pixels = true,
        };
        try self.glyphs.put(self.gpa, key, g);
        return g;
    }

    /// Measure UTF-8 text width in pixels at given pixel size.
    pub fn measureTextWidth(self: *FontAtlas, text: []const u8, px_size: u16, bold: bool) f32 {
        var total: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const end = @min(i + len, text.len);
            const cp = std.unicode.utf8Decode(text[i..end]) catch '?';
            i = end;
            if (self.getGlyph(cp, px_size, bold)) |g| {
                total += g.advance;
            } else {
                total += @as(f32, @floatFromInt(px_size)) * 0.6;
            }
        }
        return total;
    }
};
