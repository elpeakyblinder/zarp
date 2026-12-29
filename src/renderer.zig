const std = @import("std");
const ghostty_vt = @import("ghostty-vt");
const config = @import("config.zig");
const git_info = @import("git_info.zig");
const session_mod = @import("session.zig");
const url_detect = @import("url_detect.zig");
const image_preview = @import("image_preview.zig");
const history_mod = @import("history.zig");
const workspace_mod = @import("workspace.zig");
const project_commands = @import("project_commands.zig");
const font_mod = @import("font_atlas.zig");
const line_edit = @import("line_edit.zig");
const text_mod = @import("text.zig");
const sanitize = @import("sanitize.zig");

pub const sdl = font_mod.sdl;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn toSDL(self: Rect) sdl.SDL_FRect {
        return .{ .x = self.x, .y = self.y, .w = self.w, .h = self.h };
    }

    pub fn toClipSDL(self: Rect) sdl.SDL_Rect {
        return .{
            .x = @intFromFloat(@max(0.0, @floor(self.x))),
            .y = @intFromFloat(@max(0.0, @floor(self.y))),
            .w = @intFromFloat(@max(0.0, @ceil(self.w))),
            .h = @intFromFloat(@max(0.0, @ceil(self.h))),
        };
    }
};

pub const HitKind = enum {
    search_box,
    search_clear,
    new_tab_btn,
    collapse_sidebar_btn,
    expand_sidebar_btn,
    group_header,
    group_color_swatch,
    group_new_tab,
    tab_row,
    tab_tag_btn,
    tab_color_btn,
    tab_close,
    color_swatch_pick,
    split_divider,
    sidebar_edge,
    pane_close,
    sidebar_scrollbar,
    ac_item,
    hist_item,
    hist_scope_toggle,
    hist_pin_toggle,
    cmd_item,
    cmd_toggle_pin,
    cmd_pin_typed,
    status_branch_btn,
    branch_item,
    branch_create_item,
    status_venv_btn,
    status_relaunch_btn,
    status_update_btn,
    status_theme_btn,
};

pub const HitRegion = struct {
    rect: Rect,
    kind: HitKind,
    id: u64 = 0,     // tab_id, group_id, or divider_index
    extra: u32 = 0,  // group_id for tab_row, color enum index for color_swatch_pick
};

pub const PaneLayout = struct {
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    grid_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    cols: u16 = 80,
    rows: u16 = 24,
};

pub const LayoutMetrics = struct {
    fb_w: f32 = 1280,
    fb_h: f32 = 800,
    dpi_scale: f32 = 1.0,
    sidebar_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    term_rect: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 },
    statusbar_rect: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 24 },
    pane_count: usize = 1,
    panes: [workspace_mod.MAX_PANES]PaneLayout = .{ .{}, .{}, .{}, .{} },
    dividers: [workspace_mod.MAX_PANES]Rect = .{
        .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    },
    cols: u16 = 80,
    rows: u16 = 24,
    cell_w: f32 = 8,
    cell_h: f32 = 16,
    ascender: f32 = 12,
};

pub const CachedKittyTex = struct {
    texture: *sdl.SDL_Texture,
    generation: u64,
    width: u32,
    height: u32,
    last_used_ms: i64 = 0,
};

/// A picture that no pane has shown for this long gives its texture back. Long enough to look at
/// another tab and return without loading it again.
const kitty_idle_ms = 10_000;

pub const HoveredLink = struct {
    pane_idx: usize = 0,
    start_row: i32 = 0,
    start_col: i32 = 0,
    end_row: i32 = 0,
    end_col: i32 = 0,
    url_buf: [url_detect.max_url_bytes]u8 = undefined,
    url_len: usize = 0,

    pub fn urlSlice(self: *const HoveredLink) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

const PaneRenderSlot = struct {
    state: ghostty_vt.RenderState = .empty,
    session_id: u64 = 0,
    /// `state` holds a frame of this session.
    drawn: bool = false,
};

/// How long one step of the animated tab states lasts. The main loop redraws at this pace while
/// a tab works or waits for the user.
pub const status_anim_ms = 90;

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    sdl_renderer: *sdl.SDL_Renderer,
    atlas: font_mod.FontAtlas,

    // Small crisp SDF textures (3px corner radius aesthetic — no puffy bubbles!)
    rounded_tex: *sdl.SDL_Texture,
    rounded_border_tex: *sdl.SDL_Texture,
    circle_tex: *sdl.SDL_Texture,
    // Official Claude starburst mark texture (loaded once from embedded PNG)
    claude_tex: ?*sdl.SDL_Texture = null,

    // Multi-pane Ghostty RenderState pool: ONLY active tab's 1..4 visible panes use GPU!
    // All 19+ background tabs consume ZERO GPU memory and ZERO render work.
    pane_slots: [workspace_mod.MAX_PANES]PaneRenderSlot = .{ .{}, .{}, .{}, .{} },

    // Kitty Graphics Protocol GPU texture cache
    kitty_textures: std.AutoHashMapUnmanaged(u64, CachedKittyTex) = .empty,
    kitty_placements: std.ArrayList(ghostty_vt.RenderState.ImagePlacement) = .empty,
    kitty_rgba_scratch: std.ArrayList(u8) = .empty,
    kitty_last_sweep_ms: i64 = 0,

    // Reused GPU batching buffers
    glyph_verts: std.ArrayList(sdl.SDL_Vertex) = .empty,
    glyph_indices: std.ArrayList(c_int) = .empty,

    hits: std.ArrayList(HitRegion) = .empty,
    layout: LayoutMetrics = .{},
    sidebar_content_h: f32 = 0,
    sidebar_max_scroll: f32 = 0,
    sidebar_list_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    // Anchor position of the focused pane's cursor for Warp-style inline autocomplete dropdown
    ac_anchor_x: f32 = 0,
    ac_anchor_y: f32 = 0,
    ac_pane_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    hist_palette_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    // Inline rename/tag field: horizontal scroll and where its text starts (for click-to-place caret)
    edit_view_start: usize = 0,
    edit_text_origin_x: f32 = 0,
    edit_px: u16 = 12,
    edit_bold: bool = false,
    cmd_palette_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    branch_btn_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    branch_picker_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    hover_hint: []const u8 = "",
    hover_hint_y: f32 = 0,
    hovered_link: ?HoveredLink = null,
    /// Whether the window has the keyboard. Without it the cursor stays lit instead of blinking,
    /// so the window has nothing to animate and can draw less often.
    window_focused: bool = true,
    /// The chip of the updater in the status bar, written by the main loop. Empty: no chip.
    update_label_buf: [48]u8 = undefined,
    update_label_len: usize = 0,
    update_clickable: bool = false,
    /// The picture of the `[Image #N]` under the pointer, shown by the pointer. Owned here.
    img_preview_tex: ?*sdl.SDL_Texture = null,
    img_preview_w: f32 = 0,
    img_preview_h: f32 = 0,

    cached_term_px: u16 = 0,
    term_metrics: font_mod.FontMetrics = .{ .cell_w = 8, .cell_h = 16, .ascender = 12, .descender = 4 },

    pub fn init(gpa: std.mem.Allocator, sdl_renderer: *sdl.SDL_Renderer) !Renderer {
        var atlas = try font_mod.FontAtlas.init(gpa, sdl_renderer);
        errdefer atlas.deinit();

        const rounded_tex = try buildRoundedBoxTexture(sdl_renderer, 64, 16.0, false);
        errdefer sdl.SDL_DestroyTexture(rounded_tex);

        const rounded_border_tex = try buildRoundedBoxTexture(sdl_renderer, 64, 16.0, true);
        errdefer sdl.SDL_DestroyTexture(rounded_border_tex);

        const circle_tex = try buildCircleTexture(sdl_renderer, 32);
        errdefer sdl.SDL_DestroyTexture(circle_tex);

        const claude_tex = loadEmbeddedPngTexture(sdl_renderer, @embedFile("claude_icon_png"));

        return .{
            .gpa = gpa,
            .sdl_renderer = sdl_renderer,
            .atlas = atlas,
            .rounded_tex = rounded_tex,
            .rounded_border_tex = rounded_border_tex,
            .circle_tex = circle_tex,
            .claude_tex = claude_tex,
        };
    }

    pub fn deinit(self: *Renderer) void {
        var kit = self.kitty_textures.valueIterator();
        while (kit.next()) |entry| {
            sdl.SDL_DestroyTexture(entry.texture);
        }
        self.kitty_textures.deinit(self.gpa);
        self.kitty_placements.deinit(self.gpa);
        self.kitty_rgba_scratch.deinit(self.gpa);
        for (&self.pane_slots) |*slot| {
            slot.state.deinit(self.gpa);
        }
        self.glyph_verts.deinit(self.gpa);
        self.glyph_indices.deinit(self.gpa);
        self.hits.deinit(self.gpa);
        if (self.claude_tex) |ct| sdl.SDL_DestroyTexture(ct);
        sdl.SDL_DestroyTexture(self.circle_tex);
        self.clearImagePreview();
        sdl.SDL_DestroyTexture(self.rounded_border_tex);
        sdl.SDL_DestroyTexture(self.rounded_tex);
        self.atlas.deinit();
    }

    pub fn computeLayout(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        fb_w: i32,
        fb_h: i32,
        dpi_scale: f32,
    ) LayoutMetrics {
        const s = @max(1.0, dpi_scale);
        const w: f32 = @floatFromInt(@max(1, fb_w));
        const h: f32 = @floatFromInt(@max(1, fb_h));

        const term_px: u16 = @intFromFloat(@round(ws.cfg.term_font_size * s));
        if (term_px != self.cached_term_px) {
            self.cached_term_px = term_px;
            self.term_metrics = self.atlas.measureMetrics(term_px);
        }

        const sidebar_w: f32 = if (ws.cfg.sidebar_visible)
            @min(@round(ws.cfg.sidebar_width * s), w * config.max_sidebar_share)
        else
            0.0;
        const status_h: f32 = @round(24.0 * s);
        const pad_x: f32 = @round(12.0 * s);
        const pad_y: f32 = @round(8.0 * s);

        const term_x = sidebar_w;
        const term_w = @max(120.0, w - sidebar_w);
        const term_h = @max(80.0, h - status_h);

        var m = LayoutMetrics{
            .fb_w = w,
            .fb_h = h,
            .dpi_scale = s,
            .sidebar_rect = .{ .x = 0, .y = 0, .w = sidebar_w, .h = h },
            .term_rect = .{ .x = term_x, .y = 0, .w = term_w, .h = term_h },
            .statusbar_rect = .{ .x = term_x, .y = term_h, .w = term_w, .h = status_h },
            .cell_w = self.term_metrics.cell_w,
            .cell_h = self.term_metrics.cell_h,
            .ascender = self.term_metrics.ascender,
        };

        const full_cols: u16 = @intCast(@max(@as(i32, 16), @as(i32, @intFromFloat(@floor(@max(64.0, term_w - pad_x * 2) / m.cell_w)))));
        const full_rows: u16 = @intCast(@max(@as(i32, 4), @as(i32, @intFromFloat(@floor(@max(48.0, term_h - pad_y * 2) / m.cell_h)))));
        m.cols = full_cols;
        m.rows = full_rows;

        if (ws.activeTab()) |tab| {
            const count = @min(tab.panes.items.len, workspace_mod.MAX_PANES);
            m.pane_count = @max(@as(usize, 1), count);
            const div_px: f32 = @max(1.0, @round(1.0 * s));

            if (count <= 1) {
                const gx = term_x + pad_x;
                const gy = pad_y;
                const gw = @max(64.0, term_w - pad_x * 2.0);
                const gh = @max(48.0, term_h - pad_y * 2.0);
                m.panes[0] = .{
                    .rect = m.term_rect,
                    .grid_rect = .{ .x = gx, .y = gy, .w = gw, .h = gh },
                    .cols = full_cols,
                    .rows = full_rows,
                };
            } else {
                tab.normalizeWeights();
                const total_div = div_px * @as(f32, @floatFromInt(count - 1));
                const avail = if (tab.split_dir == .horizontal) @max(64.0, term_w - total_div) else @max(48.0, term_h - total_div);
                var cursor: f32 = if (tab.split_dir == .horizontal) term_x else 0.0;

                for (0..count) |i| {
                    const span = if (i + 1 == count)
                        (if (tab.split_dir == .horizontal) (term_x + term_w) - cursor else term_h - cursor)
                    else
                        @round(avail * tab.pane_weights[i]);

                    const pr = if (tab.split_dir == .horizontal)
                        Rect{ .x = cursor, .y = 0, .w = @max(40.0, span), .h = term_h }
                    else
                        Rect{ .x = term_x, .y = cursor, .w = term_w, .h = @max(32.0, span) };

                    const split_hdr_h: f32 = @round(22.0 * s);
                    const gx = pr.x + pad_x;
                    const gy = pr.y + split_hdr_h + 4.0 * s;
                    const gw = @max(32.0, pr.w - pad_x * 2.0);
                    const gh = @max(24.0, pr.h - split_hdr_h - 4.0 * s - pad_y);

                    m.panes[i] = .{
                        .rect = pr,
                        .grid_rect = .{ .x = gx, .y = gy, .w = gw, .h = gh },
                        .cols = @intCast(@max(@as(i32, 10), @as(i32, @intFromFloat(@floor(gw / m.cell_w))))),
                        .rows = @intCast(@max(@as(i32, 4), @as(i32, @intFromFloat(@floor(gh / m.cell_h))))),
                    };

                    if (i + 1 < count) {
                        const hit_pad = 4.0 * s;
                        m.dividers[i] = if (tab.split_dir == .horizontal)
                            Rect{ .x = cursor + span - hit_pad, .y = 0, .w = div_px + hit_pad * 2.0, .h = term_h }
                        else
                            Rect{ .x = term_x, .y = cursor + span - hit_pad, .w = term_w, .h = div_px + hit_pad * 2.0 };
                    }
                    cursor += span + div_px;
                }
            }
        } else {
            m.pane_count = 1;
            m.panes[0] = .{
                .rect = m.term_rect,
                .grid_rect = .{ .x = term_x + pad_x, .y = pad_y, .w = term_w - pad_x * 2, .h = term_h - pad_y * 2 },
                .cols = full_cols,
                .rows = full_rows,
            };
        }

        self.layout = m;
        return m;
    }

    pub fn paneIndexAt(self: *const Renderer, px: f32, py: f32) ?usize {
        for (0..self.layout.pane_count) |i| {
            if (self.layout.panes[i].rect.contains(px, py)) return i;
        }
        return null;
    }

    pub fn hitTest(self: *const Renderer, px: f32, py: f32) ?HitRegion {
        var i = self.hits.items.len;
        while (i > 0) {
            i -= 1;
            const h = self.hits.items[i];
            if (h.rect.contains(px, py)) return h;
        }
        return null;
    }

    pub fn renderFrame(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        fb_w: i32,
        fb_h: i32,
        dpi_scale: f32,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        const m = self.computeLayout(ws, fb_w, fb_h, dpi_scale);
        self.hits.clearRetainingCapacity();
        self.hover_hint = "";

        self.setDrawColor(config.theme.app_bg);
        _ = sdl.SDL_RenderClear(self.sdl_renderer);

        // 1. Multi-pane Terminal Viewport (pure, clean raw terminal output!)
        self.renderTerminalArea(ws, m, mouse_x, mouse_y, now_ms);
        self.sweepKittyTextures(ws, now_ms);

        // 2. Flat 24px Engineering Bottom Status Bar
        self.renderStatusBar(ws, m, mouse_x, mouse_y);

        // 3. Sharp Linear Warp-style Sidebar
        if (ws.cfg.sidebar_visible) {
            self.renderSidebar(ws, m, mouse_x, mouse_y, now_ms);
        } else {
            // A slim handle in the margin left of the text, so it never covers a cell. With split
            // panes it sits below the pane header.
            const s = m.dpi_scale;
            const top = if (m.pane_count > 1) @round(22.0 * s) + 4.0 * s else 6.0 * s;
            const btn = Rect{ .x = 0, .y = top, .w = @round(10.0 * s), .h = 30 * s };
            const hovered = btn.contains(mouse_x, mouse_y);
            self.fillRect(btn, if (hovered) config.theme.hairline_strong else config.theme.sidebar_bg);
            self.drawBorder1px(btn, config.theme.hairline);
            self.drawTextCentered(">", btn, @intFromFloat(@round(12 * s)), true, if (hovered) config.theme.text_primary else config.theme.text_secondary);
            self.pushHit(btn, .expand_sidebar_btn, 0, 0);
        }

        // 4. Floating Hover Tooltip (suppressed during drag, modals, or color picker)
        if (ws.cfg.sidebar_visible and ws.edit_mode == .none and ws.dragging_tab_id == 0 and ws.dragging_group_id == 0 and ws.color_picker_target == .none and !ws.history_palette_open and !ws.cmd_palette_open and !ws.branch_picker_open) {
            if (self.hover_hint.len > 0) {
                self.renderButtonHint(ws, m);
            } else if (ws.hovered_tab_id != 0 and (now_ms - ws.hover_start_ms) >= 240) {
                self.renderHoverTooltip(ws, m, mouse_y);
            }
        }

        // 5. Warp-style Inline Autocomplete Dropdown (floats cleanly below cursor at shell prompt)
        if (!ws.history_palette_open and !ws.cmd_palette_open and !ws.branch_picker_open and !ws.ac_dismissed and ws.ac_count > 0 and ws.ac_prefix_len > 0) {
            self.renderAutocompleteDropdown(ws, m, mouse_x, mouse_y);
        }

        // 6. Ctrl+R Fuzzy Command History Palette
        if (ws.history_palette_open) {
            self.renderHistoryPalette(ws, m, mouse_x, mouse_y, now_ms);
        }

        // 6b. Ctrl+P Project Commands & Memory Palette
        if (ws.cmd_palette_open) {
            self.renderCommandPalette(ws, m, mouse_x, mouse_y, now_ms);
        }

        // 6c. Warp-style Git Branch Switcher Popover (anchored above status bar branch chip)
        if (ws.branch_picker_open) {
            self.renderBranchPickerPopover(ws, m, mouse_x, mouse_y, now_ms);
        }

        // 7. Floating Inline 7-Color Swatch Popover (top-most layer)
        if (ws.color_picker_target != .none) {
            self.renderColorPickerPopover(ws, m, mouse_x, mouse_y);
        }

        // 8. Floating Ghost Row while drag-reordering a tab
        if (ws.dragging_tab_id != 0 or ws.dragging_group_id != 0) {
            self.renderDragGhost(ws, m, mouse_y);
        }

        // 9. Ctrl+Click URL hover preview bar (bottom-left of terminal viewport)
        if (self.hovered_link) |*hl| {
            self.renderLinkPreviewPill(ws, m, hl.urlSlice());
        }

        // 10. The picture of the `[Image #N]` under the pointer (top-most layer)
        self.renderImagePreview(m, mouse_x, mouse_y);

        _ = sdl.SDL_RenderPresent(self.sdl_renderer);
    }

    fn renderTerminalArea(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        self.fillRect(m.term_rect, config.theme.term_bg);

        const tab = ws.activeTab() orelse return;
        const s = m.dpi_scale;
        const count = @min(tab.panes.items.len, workspace_mod.MAX_PANES);

        for (0..count) |pi| {
            const pane_sess = tab.panes.items[pi];
            const pl = m.panes[pi];
            const is_focused = (pi == tab.active_pane_idx);
            self.renderSinglePane(&self.pane_slots[pi], ws, pane_sess, pi, pl, m, is_focused, count > 1, now_ms);

            // Sleek 22px flat architectural split-pane bar (ONLY when split; zero overlap with row 0!)
            if (count > 1) {
                const hdr_h = @round(22.0 * s);
                const hdr = Rect{ .x = pl.rect.x, .y = pl.rect.y, .w = pl.rect.w, .h = hdr_h };
                self.fillRect(hdr, config.theme.statusbar_bg);
                self.fillRect(.{ .x = hdr.x, .y = hdr.y + hdr.h - 1, .w = hdr.w, .h = 1 }, config.theme.hairline);
                if (is_focused) {
                    self.fillRect(.{ .x = hdr.x, .y = hdr.y, .w = hdr.w, .h = @max(2.0, @round(2.0 * s)) }, config.theme.pane_focus_bar);
                }

                const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.5) * s));
                const btn_sz = 16.0 * s;
                const close_r = Rect{
                    .x = hdr.x + hdr.w - btn_sz - 4 * s,
                    .y = hdr.y + (hdr.h - btn_sz) * 0.5,
                    .w = btn_sz,
                    .h = btn_sz,
                };
                const hov = close_r.contains(mouse_x, mouse_y);
                if (hov) {
                    self.drawRoundedRect(close_r, 2 * s, config.GroupColor.crimson.palette().row_active);
                }
                self.drawTextCentered(
                    "x",
                    close_r,
                    xs_px,
                    true,
                    if (hov) config.theme.text_primary else if (is_focused) config.theme.text_secondary else config.theme.text_muted,
                );
                self.pushHit(close_r, .pane_close, tab.id, @intCast(pi));

                // Left pane label: "1  <name>"
                var lbl_buf: [96]u8 = undefined;
                var name_copy: [64]u8 = undefined;
                var name_len: usize = 0;
                {
                    pane_sess.mutex.lockUncancelable(ws.io);
                    const dn = sanitize.truncateUtf8(pane_sess.displayName(), name_copy.len);
                    name_len = dn.len;
                    @memcpy(name_copy[0..name_len], dn);
                    pane_sess.mutex.unlock(ws.io);
                }
                const lbl = std.fmt.bufPrint(&lbl_buf, "{d}  {s}", .{ pi + 1, name_copy[0..name_len] }) catch "";
                const ty = hdr.y + (hdr.h - @as(f32, @floatFromInt(xs_px))) * 0.5 - 0.5;
                self.drawTextTruncated(
                    lbl,
                    hdr.x + 8 * s,
                    ty,
                    @max(24.0, close_r.x - (hdr.x + 12 * s)),
                    xs_px,
                    is_focused,
                    if (is_focused) config.theme.text_secondary else config.theme.text_muted,
                );
            }
        }

        // Draw crisp 1px split dividers & register drag handles
        if (count > 1) {
            for (0..count - 1) |di| {
                const hit_r = m.dividers[di];
                const hov = hit_r.contains(mouse_x, mouse_y);
                const line_col = if (hov) config.theme.pane_focus_bar else config.theme.pane_divider;
                if (tab.split_dir == .horizontal) {
                    const cx = @floor(hit_r.x + hit_r.w * 0.5);
                    self.fillRect(.{ .x = cx, .y = 0, .w = @max(1.0, @round(1.0 * s)), .h = m.term_rect.h }, line_col);
                } else {
                    const cy = @floor(hit_r.y + hit_r.h * 0.5);
                    self.fillRect(.{ .x = m.term_rect.x, .y = cy, .w = m.term_rect.w, .h = @max(1.0, @round(1.0 * s)) }, line_col);
                }
                self.pushHit(hit_r, .split_divider, di, 0);
            }
        }
    }

    fn renderSinglePane(
        self: *Renderer,
        slot: *PaneRenderSlot,
        ws: *workspace_mod.Workspace,
        sess: *session_mod.Session,
        pane_idx: usize,
        pl: PaneLayout,
        m: LayoutMetrics,
        is_focused: bool,
        is_split: bool,
        now_ms: i64,
    ) void {
        const io = ws.io;
        const s = m.dpi_scale;

        if (slot.session_id != sess.id) {
            slot.state.deinit(self.gpa);
            slot.state = .empty;
            slot.session_id = sess.id;
            slot.drawn = false;
        }

        var update_ok = true;
        // A program that draws in parts asks to keep the last frame until the new one is whole.
        var keep_frame = false;
        self.kitty_placements.clearRetainingCapacity();
        {
            sess.mutex.lockUncancelable(io);
            defer sess.mutex.unlock(io);
            keep_frame = slot.drawn and sess.holdsFrame();
            if (!keep_frame) slot.state.beginUpdate(self.gpa, &sess.terminal) catch {
                update_ok = false;
            };
            if (update_ok) {
                var pit = slot.state.imagePlacementIterator();
                while (pit.next()) |placement| {
                    self.kitty_placements.append(self.gpa, placement) catch break;
                    self.ensureKittyTexture(sess, placement, now_ms);
                }
            }
        }
        if (!update_ok) return;
        if (!keep_frame) {
            slot.state.endUpdate();
            slot.drawn = true;
            sess.dirty.store(false, .release);
        }

        if (self.kitty_placements.items.len > 1) {
            std.mem.sort(ghostty_vt.RenderState.ImagePlacement, self.kitty_placements.items, {}, struct {
                fn lessThan(_: void, a: ghostty_vt.RenderState.ImagePlacement, b: ghostty_vt.RenderState.ImagePlacement) bool {
                    return a.z < b.z;
                }
            }.lessThan);
        }

        const clip = pl.rect.toClipSDL();
        _ = sdl.SDL_SetRenderClipRect(self.sdl_renderer, &clip);
        defer _ = sdl.SDL_SetRenderClipRect(self.sdl_renderer, null);

        // A program can change the default colors (OSC 10/11) or swap them (DECSCNM). The pane then
        // has that background up to its edges, and not only behind the text.
        const def_fg = rgbToRgba(slot.state.colors.foreground);
        const def_bg = rgbToRgba(slot.state.colors.background);
        const own_bg = !sameColor(def_bg, config.theme.term_bg);
        if (own_bg) self.fillRect(pl.rect, def_bg);

        // Very faint tint on unfocused split panes for instant focus readability
        if (is_split and !is_focused) {
            self.fillRect(pl.rect, .{ .r = 0, .g = 0, .b = 0, .a = 28 });
        }

        if (self.kitty_placements.items.len > 0) {
            self.drawKittyLayer(sess.id, pl, m, .below_background);
        }

        const term_px: u16 = self.cached_term_px;
        const rows_slice = slot.state.row_data.slice();
        const row_cells_list = rows_slice.items(.cells);
        const row_selections = rows_slice.items(.selection);
        const num_rows: usize = @min(slot.state.rows, rows_slice.len);
        const num_cols: usize = slot.state.cols;
        const palette = &slot.state.colors.palette;

        self.glyph_verts.clearRetainingCapacity();
        self.glyph_indices.clearRetainingCapacity();

        var y: usize = 0;
        while (y < num_rows) : (y += 1) {
            const row_y = pl.grid_rect.y + @as(f32, @floatFromInt(y)) * m.cell_h;
            const cells_slice = row_cells_list[y].slice();
            const raw_cells = cells_slice.items(.raw);
            const styles = cells_slice.items(.style);
            const col_count = @min(num_cols, raw_cells.len);

            // Pass A: Pure cell backgrounds (NO block chrome, 100% pure lines!)
            var x: usize = 0;
            while (x < col_count) : (x += 1) {
                const raw = raw_cells[x];
                const style = if (raw.style_id != 0) styles[x] else ghostty_vt.Style{};

                var bg_opt: ?config.RGBA = null;
                if (style.bg(&raw, palette)) |bg_rgb| {
                    bg_opt = rgbToRgba(bg_rgb);
                }
                if (style.flags.inverse) {
                    bg_opt = resolveFg(style, palette, def_fg);
                }

                if (bg_opt) |bg| {
                    if (!sameColor(bg, def_bg)) {
                        const cell_x = pl.grid_rect.x + @as(f32, @floatFromInt(x)) * m.cell_w;
                        const span: f32 = if (raw.wide == .wide) 2.0 else 1.0;
                        self.fillRect(.{ .x = cell_x, .y = row_y, .w = m.cell_w * span + 0.5, .h = m.cell_h + 0.5 }, bg);
                    }
                }
            }

            // Ghostty-tracked selection span for this row (stays synced across scrollback & wide glyphs!)
            if (row_selections[y]) |sel_range| {
                const sx0: usize = @min(@as(usize, sel_range[0]), col_count);
                const sx1: usize = @min(@as(usize, sel_range[1]) + 1, col_count);
                if (sx1 > sx0) {
                    self.fillRect(.{
                        .x = pl.grid_rect.x + @as(f32, @floatFromInt(sx0)) * m.cell_w,
                        .y = row_y,
                        .w = @as(f32, @floatFromInt(sx1 - sx0)) * m.cell_w + 0.5,
                        .h = m.cell_h + 0.5,
                    }, config.theme.selection_bg);
                }
            }

            // Pass B: Batched text glyphs + gapless Unicode Block Elements
            var joined_until: usize = 0; // cells before this one belong to an emoji already drawn
            x = 0;
            while (x < col_count) : (x += 1) {
                const raw = raw_cells[x];
                if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
                if (raw.content_tag != .codepoint and raw.content_tag != .codepoint_grapheme) continue;

                const cp = raw.content.codepoint.data;
                const has_marks = raw.content_tag == .codepoint_grapheme;
                const blank = (cp == 0 or cp == ' ') and !has_marks;
                if (blank and raw.style_id == 0) continue;

                const style = if (raw.style_id != 0) styles[x] else ghostty_vt.Style{};
                if (style.flags.invisible) continue;
                // A blank cell can still have a line under or through it.
                if (blank and style.flags.underline == .none and !style.flags.strikethrough) continue;

                var fg = if (style.flags.inverse)
                    if (style.bg(&raw, palette)) |bg_rgb| rgbToRgba(bg_rgb) else def_bg
                else
                    resolveFg(style, palette, def_fg);

                if (style.flags.faint) fg.a = 155;

                const cell_x = pl.grid_rect.x + @as(f32, @floatFromInt(x)) * m.cell_w;
                const baseline_y = row_y + m.ascender + @round((m.cell_h - (m.ascender + self.term_metrics.descender)) * 0.5);

                const cells: u8 = if (raw.wide == .wide) 2 else 1;
                if (blank or x < joined_until) {
                    // Only its lines, below.
                } else if (has_marks or cp >= 0x1F1E6 or (cp >= 0x261D and cp <= 0x270D)) {
                    // An emoji, or a hand sign that can take a skin tone, may go on in the next cells.
                    var cps: [text_mod.max_cluster]u21 = undefined;
                    var n = appendCell(&cps, 0, cells_slice, x);
                    var next = x + cells;
                    while (next < col_count and n < cps.len) {
                        const more = raw_cells[next];
                        if (more.content_tag != .codepoint and more.content_tag != .codepoint_grapheme) break;
                        if (!text_mod.continuesEmoji(cps[0..n], more.content.codepoint.data)) break;
                        n = appendCell(&cps, n, cells_slice, next);
                        next += if (more.wide == .wide) 2 else 1;
                        joined_until = next;
                    }
                    const span: u8 = if (joined_until > x) 2 else cells;
                    const shape = self.atlas.shape(cps[0..n], term_px, style.flags.bold, span);
                    self.pushShape(shape, cell_x, baseline_y, term_px, style.flags.bold, fg);
                } else if (cp >= 0x2580 and cp <= 0x259F and self.drawBlockElement(cp, cell_x, row_y, m.cell_w, m.cell_h, fg)) {
                    // Drawn as rectangles, so neighbors join without gaps.
                } else if (self.atlas.getCellGlyph(cp, term_px, style.flags.bold, cells == 2)) |g| {
                    self.pushGlyph(g, cell_x, baseline_y, fg);
                }

                if (style.flags.underline != .none) {
                    var line_col = if (style.underlineColor(palette)) |c| rgbToRgba(c) else fg;
                    line_col.a = fg.a;
                    self.pushUnderline(style.flags.underline, cell_x, baseline_y, row_y + m.cell_h, cells, m, line_col);
                }
                if (style.flags.strikethrough) {
                    self.pushSolid(.{ .x = cell_x, .y = @round(row_y + m.cell_h * 0.5), .w = m.cell_w * @as(f32, @floatFromInt(cells)), .h = @max(1.0, @round(1.0 * s)) }, fg);
                }
            }
        }

        if (self.kitty_placements.items.len > 0) {
            self.drawKittyLayer(sess.id, pl, m, .below_text);
        }

        self.flushGlyphBatch();

        // Ctrl+Click hovered URL underline highlight (works across soft-wrapped rows!)
        if (self.hovered_link) |hl| {
            if (hl.pane_idx == pane_idx) {
                const ul_h = @max(1.5, @round(1.5 * s));
                const baseline_off = m.ascender + @round((m.cell_h - (m.ascender + self.term_metrics.descender)) * 0.5) + 2.0 * s;
                var ry = hl.start_row;
                while (ry <= hl.end_row) : (ry += 1) {
                    if (ry < 0 or ry >= @as(i32, @intCast(num_rows))) continue;
                    const c0: i32 = if (ry == hl.start_row) hl.start_col else 0;
                    const c1: i32 = if (ry == hl.end_row) hl.end_col else @as(i32, @intCast(num_cols)) - 1;
                    if (c1 < c0) continue;
                    const ux = pl.grid_rect.x + @as(f32, @floatFromInt(c0)) * m.cell_w;
                    const uy = pl.grid_rect.y + @as(f32, @floatFromInt(ry)) * m.cell_h + baseline_off;
                    const uw = @as(f32, @floatFromInt(c1 - c0 + 1)) * m.cell_w;
                    self.fillRect(.{ .x = ux, .y = uy, .w = uw, .h = ul_h }, config.theme.pane_focus_bar);
                }
            }
        }

        if (self.kitty_placements.items.len > 0) {
            self.drawKittyLayer(sess.id, pl, m, .above_text);
        }

        // Cursor (solid/blinking in focused pane, hollow dim outline in unfocused split pane)
        const cursor = slot.state.cursor;
        // With the view scrolled up, the cursor's row is not where its text is: no suggestions there.
        const at_bottom = if (cursor.viewport) |vp| vp.y == cursor.active.y else false;
        if (is_focused) {
            if (!cursor.visible) clearSuggestions(ws) else if (!at_bottom) ws.ac_count = 0;
        }
        if (cursor.visible) {
            if (cursor.viewport) |vp| {
                const cx = pl.grid_rect.x + @as(f32, @floatFromInt(vp.x)) * m.cell_w;
                const cy = pl.grid_rect.y + @as(f32, @floatFromInt(vp.y)) * m.cell_h;
                // On a background of the program's own, the theme's cursor color may not show.
                const cur_col = if (slot.state.colors.cursor) |c| rgbToRgba(c) else if (own_bg) def_fg else config.theme.cursor_bg;
                if (!is_focused) {
                    self.drawBorder1px(.{ .x = cx, .y = cy, .w = m.cell_w, .h = m.cell_h }, cur_col.withAlpha(90));
                } else {
                    // Warp-style inline ghost text completion right at the prompt cursor!
                    if (at_bottom) self.updateAndDrawInlineAutocomplete(ws, slot, sess, pl, m, vp.x, vp.y, cx, cy);

                    const blink_on = !cursor.blinking or !self.window_focused or (@mod(@divTrunc(now_ms, 530), 2) == 0);
                    if (blink_on) {
                        switch (cursor.visual_style) {
                            .bar => self.fillRect(.{ .x = cx, .y = cy + 1, .w = @max(2.0, @round(2.0 * s)), .h = m.cell_h - 2 }, cur_col),
                            .underline => self.fillRect(.{ .x = cx, .y = cy + m.cell_h - @max(2.0, @round(2.0 * s)), .w = m.cell_w, .h = @max(2.0, @round(2.0 * s)) }, cur_col),
                            .block, .block_hollow => self.fillRect(.{ .x = cx, .y = cy, .w = m.cell_w, .h = m.cell_h }, cur_col.withAlpha(140)),
                        }
                    }
                }
            }
        }
    }

    /// Adds the characters of cell `x` to `cps` after the first `n`, as many as fit.
    fn appendCell(cps: *[text_mod.max_cluster]u21, n: usize, cells: anytype, x: usize) usize {
        if (n >= cps.len) return n;
        const raw = cells.items(.raw)[x];
        cps[n] = if (raw.content.codepoint.data == 0) ' ' else raw.content.codepoint.data;
        if (raw.content_tag != .codepoint_grapheme) return n + 1;
        const marks = cells.items(.grapheme)[x];
        const fit = @min(marks.len, cps.len - n - 1);
        @memcpy(cps[n + 1 ..][0..fit], marks[0..fit]);
        return n + 1 + fit;
    }

    fn clearSuggestions(ws: *workspace_mod.Workspace) void {
        ws.ac_count = 0;
        ws.ac_prefix_len = 0;
    }

    /// Reads the live typed input on the active shell prompt row directly from Ghostty's RenderState
    /// (zero keystroke desync!), queries per-project + global history, and draws inline ghost text.
    fn updateAndDrawInlineAutocomplete(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        slot: *const PaneRenderSlot,
        sess: *session_mod.Session,
        pl: PaneLayout,
        m: LayoutMetrics,
        cur_x: u16,
        cur_y: u16,
        cursor_px_x: f32,
        cursor_px_y: f32,
    ) void {
        if (slot.state.screen != .primary or ws.history_palette_open or ws.cmd_palette_open) {
            clearSuggestions(ws);
            return;
        }

        var at_prompt = false;
        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        {
            sess.mutex.lockUncancelable(ws.io);
            at_prompt = sess.at_prompt;
            cwd_len = sess.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], sess.cwd[0..cwd_len]);
            sess.mutex.unlock(ws.io);
        }

        if (!at_prompt) {
            clearSuggestions(ws);
            return;
        }

        var input_buf: [256]u8 = undefined;
        const typed = text_mod.typedCommand(&slot.state, cur_x, cur_y, &input_buf) orelse {
            clearSuggestions(ws);
            return;
        };

        // Preserve exact prefix up to cursor (including a typed trailing space like `git `),
        // but ignore empty or whitespace-only prompts.
        const raw_prefix = std.mem.trimStart(u8, typed.text, " \t");
        if (std.mem.trim(u8, raw_prefix, " \t").len == 0) {
            clearSuggestions(ws);
            ws.ac_dismissed = false;
            return;
        }

        // Reset dismissal if the user kept typing/editing a different prefix
        const prev = ws.ac_prefix[0..ws.ac_prefix_len];
        if (!std.mem.eql(u8, prev, raw_prefix)) {
            ws.ac_dismissed = false;
            ws.ac_selected_idx = 0;
        }

        @memcpy(ws.ac_prefix[0..raw_prefix.len], raw_prefix);
        ws.ac_prefix_len = raw_prefix.len;
        ws.ac_cursor_at_end = typed.at_end;

        // Merge pinned/detected project commands FIRST, then history suggestions!
        var pin_buf: [5]project_commands.PaletteItem = undefined;
        const pin_n = ws.commands.queryInlinePrefix(raw_prefix, cwd_buf[0..cwd_len], &pin_buf);
        var hist_buf: [5]history_mod.Suggestion = undefined;
        const hist_n = ws.history.query(raw_prefix, cwd_buf[0..cwd_len], true, false, &hist_buf);

        var out_n: usize = 0;
        for (0..pin_n) |pi| {
            if (out_n >= ws.ac_suggestions.len) break;
            ws.ac_suggestions[out_n] = .{
                .cmd = pin_buf[pi].cmd,
                .cwd = "", // not shown, and a slice of the local buffer would outlive it
                .score = pin_buf[pi].score,
                .from_same_project = true,
                .count = 1,
            };
            ws.ac_is_pinned[out_n] = pin_buf[pi].source.isPinned();
            out_n += 1;
        }
        for (0..hist_n) |hi| {
            if (out_n >= ws.ac_suggestions.len) break;
            var dup = false;
            for (0..out_n) |k| {
                if (std.mem.eql(u8, ws.ac_suggestions[k].cmd, hist_buf[hi].cmd)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            ws.ac_suggestions[out_n] = hist_buf[hi];
            ws.ac_is_pinned[out_n] = false;
            out_n += 1;
        }
        ws.ac_count = out_n;
        if (ws.ac_count == 0 or ws.ac_dismissed) return;
        if (ws.ac_selected_idx >= ws.ac_count) ws.ac_selected_idx = 0;

        self.ac_anchor_x = cursor_px_x;
        self.ac_anchor_y = cursor_px_y + m.cell_h;
        self.ac_pane_rect = pl.rect;

        // Draw muted inline ghost completion right after the cursor when cursor is at end of typed line
        const best = ws.ac_suggestions[ws.ac_selected_idx].cmd;
        if (ws.ac_cursor_at_end and best.len > raw_prefix.len and std.ascii.eqlIgnoreCase(best[0..raw_prefix.len], raw_prefix)) {
            const suffix = best[raw_prefix.len..];
            const avail_w = (pl.grid_rect.x + pl.grid_rect.w) - cursor_px_x;
            if (avail_w > m.cell_w) {
                const ghost_col = config.RGBA{ .r = 96, .g = 104, .b = 122, .a = 215 };
                const baseline_y = cursor_px_y + m.ascender + @round((m.cell_h - (m.ascender + self.term_metrics.descender)) * 0.5);
                var gx = cursor_px_x;
                var i: usize = 0;
                self.glyph_verts.clearRetainingCapacity();
                self.glyph_indices.clearRetainingCapacity();
                while (i < suffix.len) {
                    const cluster = text_mod.nextCluster(suffix, i);
                    const cluster_w = m.cell_w * @as(f32, @floatFromInt(cluster.cells));
                    if (gx + cluster_w > pl.grid_rect.x + pl.grid_rect.w) break;
                    const shape = self.atlas.shape(cluster.codepoints(), self.cached_term_px, false, cluster.cells);
                    self.pushShape(shape, gx, baseline_y, self.cached_term_px, false, ghost_col);
                    gx += cluster_w;
                    i = cluster.end;
                }
                self.flushGlyphBatch();
            }
        }
    }

    fn renderSidebar(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        const s = m.dpi_scale * ws.cfg.sidebar_zoom;
        const sb = m.sidebar_rect;
        const pad = 8.0 * s;

        self.fillRect(sb, config.theme.sidebar_bg);
        // The edge resizes the sidebar. It is next to the scrollbar, and ends in the margin left of
        // the terminal text.
        const edge = Rect{ .x = sb.x + sb.w - 1.0 * m.dpi_scale, .y = sb.y, .w = 5.0 * m.dpi_scale, .h = sb.h };
        if (edge.contains(mouse_x, mouse_y)) {
            self.fillRect(.{ .x = sb.x + sb.w - 1, .y = sb.y, .w = @max(2.0, @round(2.0 * m.dpi_scale)), .h = sb.h }, config.theme.pane_focus_bar);
        } else {
            self.fillRect(.{ .x = sb.x + sb.w - 1, .y = sb.y, .w = 1, .h = sb.h }, config.theme.hairline);
        }
        self.pushHit(edge, .sidebar_edge, 0, 0);

        const ui_px: u16 = @intFromFloat(@round(ws.cfg.ui_font_size * s));
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 1.5) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.5) * s));

        // ---- Flat Linear Top Bar (no bulky bordered pills!) ----
        const top_h = 34.0 * s;
        self.fillRect(.{ .x = 0, .y = top_h - 1, .w = sb.w - 1, .h = 1 }, config.theme.hairline);

        const btn_sz = 24.0 * s;
        const btn_y = (top_h - btn_sz) * 0.5;
        const collapse_rect = Rect{ .x = sb.w - pad - btn_sz, .y = btn_y, .w = btn_sz, .h = btn_sz };
        const new_btn_rect = Rect{ .x = collapse_rect.x - 4 * s - btn_sz, .y = btn_y, .w = btn_sz, .h = btn_sz };
        const search_rect = Rect{ .x = pad, .y = 3 * s, .w = @max(60.0, new_btn_rect.x - 6 * s - pad), .h = top_h - 6 * s };

        if (ws.search_focused) {
            self.fillRect(.{ .x = search_rect.x, .y = top_h - 2 * s, .w = search_rect.w, .h = 2 * s }, config.theme.pane_focus_bar);
        }
        self.pushHit(search_rect, .search_box, 0, 0);

        const q = ws.searchSlice();
        const search_text_y = search_rect.y + (search_rect.h - @as(f32, @floatFromInt(sm_px))) * 0.5 - 1;
        if (q.len == 0) {
            self.drawTextTruncated("Search tabs...", search_rect.x + 4 * s, search_text_y, search_rect.w - 8 * s, sm_px, false, config.theme.text_muted);
        } else {
            self.drawTextTruncated(q, search_rect.x + 4 * s, search_text_y, search_rect.w - 22 * s, sm_px, false, config.theme.text_primary);
            const clear_r = Rect{ .x = search_rect.x + search_rect.w - 18 * s, .y = search_rect.y + 4 * s, .w = 16 * s, .h = search_rect.h - 8 * s };
            self.drawTextCentered("x", clear_r, xs_px, true, config.theme.text_secondary);
            self.pushHit(clear_r, .search_clear, 0, 0);
        }

        if (ws.search_focused and @mod(@divTrunc(now_ms, 500), 2) == 0) {
            const tw = self.atlas.measureTextWidth(q, sm_px, false);
            const cx = @min(search_rect.x + 4 * s + tw + 1, search_rect.x + search_rect.w - 18 * s);
            self.fillRect(.{ .x = cx, .y = search_rect.y + 5 * s, .w = @max(1.5, 1.5 * s), .h = search_rect.h - 10 * s }, config.theme.text_primary);
        }

        const new_hov = new_btn_rect.contains(mouse_x, mouse_y);
        if (new_hov) {
            self.drawRoundedRect(new_btn_rect, 3 * s, config.theme.hairline_strong);
            self.hover_hint = "New group (Ctrl+Shift+T)";
            self.hover_hint_y = new_btn_rect.y;
        }
        self.drawTextCentered("+", new_btn_rect, ui_px + 2, true, if (new_hov) config.theme.text_primary else config.theme.text_secondary);
        self.pushHit(new_btn_rect, .new_tab_btn, 0, 0);

        const col_hov = collapse_rect.contains(mouse_x, mouse_y);
        if (col_hov) {
            self.drawRoundedRect(collapse_rect, 3 * s, config.theme.hairline_strong);
            self.hover_hint = "Hide sidebar (Ctrl+Shift+B)";
            self.hover_hint_y = collapse_rect.y;
        }
        self.drawTextCentered("<", collapse_rect, sm_px, true, if (col_hov) config.theme.text_primary else config.theme.text_muted);
        self.pushHit(collapse_rect, .collapse_sidebar_btn, 0, 0);

        // ---- Scrollable Linear Project Groups & High-Density Tab Rows ----
        const list_top = top_h + 6.0 * s;
        const list_clip = Rect{ .x = 0, .y = list_top, .w = sb.w - 1, .h = @max(10.0, sb.h - list_top - 4 * s) };
        self.sidebar_list_rect = list_clip;

        // Pre-clamp scroll BEFORE laying out rows so there is ZERO 1-frame bounce/jump!
        ws.sidebar_scroll_y = std.math.clamp(ws.sidebar_scroll_y, 0.0, self.sidebar_max_scroll);

        const sdl_clip = list_clip.toClipSDL();
        _ = sdl.SDL_SetRenderClipRect(self.sdl_renderer, &sdl_clip);
        defer _ = sdl.SDL_SetRenderClipRect(self.sdl_renderer, null);

        var cur_y = list_top - ws.sidebar_scroll_y;
        const scrollbar_reserve = if (self.sidebar_max_scroll > 0.5) 7.0 * s else 0.0;
        const inner_w = sb.w - pad * 2.0 - scrollbar_reserve;

        var new_hovered_tab_id: u64 = 0;
        var drop_indicator_y: ?f32 = null;
        var active_row_top_content: ?f32 = null;
        var active_row_bot_content: ?f32 = null;

        // A tab dropped on a tab row goes next to that tab, and joins its group if both are of one
        // project. Dropped anywhere else (another project, a group header, above or below the
        // list) it goes there on its own, out of the group that it was in.
        const dragged_tab: ?*workspace_mod.Tab = if (ws.dragging_tab_id != 0) ws.findTab(ws.dragging_tab_id) else null;
        const dragged_tab_gid: u32 = if (dragged_tab) |dt| dt.group_id else 0;
        const leaves_group = dragged_tab != null and ws.groupTabCount(dragged_tab_gid) > 1;
        ws.drag_drop_target_tab_id = 0;
        ws.drag_drop_target_group_id = 0;
        ws.drag_drop_effect = null;
        const drag_gid: u32 = if (ws.dragging_group_id != 0) ws.dragging_group_id else dragged_tab_gid;
        var first_gid: u32 = 0;
        var last_gid: u32 = 0;

        for (ws.groups.items) |group| {
            var match_count: usize = 0;
            for (ws.tabs.items) |tab| {
                if (tab.group_id == group.id and ws.matchesSearch(tab)) match_count += 1;
            }
            if (match_count == 0) continue;

            const gpal = group.color.palette();
            const group_top_y = cur_y;
            if (first_gid == 0) first_gid = group.id;
            last_gid = group.id;
            const takes_dragged = if (dragged_tab) |dt| ws.canJoin(dt, group.id) else false;

            // Linear Group Header Bar (`■ ~\projects\my-app\...  +`)
            const hdr_h = 20.0 * s;
            const hdr_rect = Rect{ .x = pad, .y = cur_y, .w = inner_w, .h = hdr_h };

            var short_buf: [512]u8 = undefined;
            const short_path = git_info.shortenHome(group.pathSlice(), ws.home_dir, &short_buf);

            const sw_r = Rect{ .x = hdr_rect.x + 2 * s, .y = hdr_rect.y + 6 * s, .w = 8 * s, .h = 8 * s };
            self.drawRoundedRect(sw_r, 2 * s, gpal.accent);
            self.pushClippedHit(.{ .x = hdr_rect.x, .y = hdr_rect.y, .w = 14 * s, .h = hdr_h }, list_clip, .group_color_swatch, group.id, 0);

            const grp_plus = Rect{ .x = hdr_rect.x + hdr_rect.w - 16 * s, .y = hdr_rect.y + 2 * s, .w = 16 * s, .h = 16 * s };
            const grp_plus_hov = list_clip.contains(mouse_x, mouse_y) and grp_plus.contains(mouse_x, mouse_y);
            if (grp_plus_hov) {
                self.drawRoundedRect(grp_plus, 2 * s, config.theme.hairline_strong);
                self.hover_hint = "New tab in this group";
                self.hover_hint_y = grp_plus.y;
            }
            self.drawTextCentered("+", grp_plus, sm_px, true, if (grp_plus_hov) config.theme.text_primary else config.theme.text_muted);

            const label_x = sw_r.x + sw_r.w + 6 * s;
            const label_w = @max(20.0, grp_plus.x - label_x - 4 * s);
            self.drawPathTruncated(short_path, label_x, hdr_rect.y + 3 * s, label_w, xs_px, config.theme.text_path);
            self.pushClippedHit(.{ .x = label_x, .y = hdr_rect.y, .w = label_w, .h = hdr_h }, list_clip, .group_header, group.id, 0);
            self.pushClippedHit(grp_plus, list_clip, .group_new_tab, group.id, 0);

            // The top of its own header is the way out for a tab of the first group.
            if (leaves_group and group.id == dragged_tab_gid and list_clip.contains(mouse_x, mouse_y) and
                mouse_y >= cur_y and mouse_y < cur_y + hdr_h * 0.5)
            {
                ws.drag_drop_target_group_id = group.id;
                ws.drag_drop_after = false;
                drop_indicator_y = group_top_y - 2.0;
            }

            cur_y += hdr_h + 2 * s;

            if (group.collapsed) {
                cur_y += 6 * s;
                self.markGroupDropTarget(ws, drag_gid, group.id, group_top_y, cur_y, list_clip, mouse_x, mouse_y, &drop_indicator_y);
                continue;
            }

            const row_h = 38.0 * s;
            const group_box_h = @as(f32, @floatFromInt(match_count)) * row_h;
            const group_box = Rect{ .x = pad, .y = cur_y, .w = inner_w, .h = group_box_h };
            self.drawRoundedRect(group_box, 3.0 * s, gpal.group_bg);

            var row_y = cur_y;
            var visible_idx: usize = 0;
            var active_row_border_rect: ?Rect = null;
            var active_row_border_col: config.RGBA = config.theme.hairline_strong;
            for (ws.tabs.items) |tab| {
                if (tab.group_id != group.id or !ws.matchesSearch(tab)) continue;

                const row_rect = Rect{ .x = group_box.x, .y = row_y, .w = group_box.w, .h = row_h };
                const tcol = ws.effectiveColor(tab);
                const tpal = tcol.palette();

                const is_active = (tab.id == ws.active_tab_id);
                if (is_active) {
                    active_row_top_content = (row_y + ws.sidebar_scroll_y) - list_top;
                    active_row_bot_content = active_row_top_content.? + row_h;
                }
                const is_dragged = (tab.id == ws.dragging_tab_id);
                const is_hovered = list_clip.contains(mouse_x, mouse_y) and row_rect.contains(mouse_x, mouse_y);
                if (is_hovered) new_hovered_tab_id = tab.id;

                if (takes_dragged and is_hovered and !is_dragged) {
                    const mid_y = row_rect.y + row_rect.h * 0.5;
                    ws.drag_drop_target_tab_id = tab.id;
                    ws.drag_drop_after = (mouse_y >= mid_y);
                    drop_indicator_y = if (ws.drag_drop_after) row_rect.y + row_rect.h else row_rect.y;
                    if (group.id != dragged_tab_gid) ws.drag_drop_effect = .join;
                }

                const row_bg = if (is_active)
                    tpal.row_active
                else if (is_hovered)
                    tpal.row_hover
                else if (tab.color_override != null)
                    tpal.row_bg
                else
                    gpal.row_bg;

                self.fillRect(row_rect, if (is_dragged) row_bg.withAlpha(110) else row_bg);

                if (visible_idx > 0) {
                    self.fillRect(.{ .x = row_rect.x + 1, .y = row_rect.y, .w = row_rect.w - 2, .h = 1 }, gpal.divider);
                }

                if (is_active) {
                    active_row_border_rect = row_rect;
                    active_row_border_col = tpal.border_active;
                }

                var name_buf: [128]u8 = undefined;
                const display_name = tab.displayName(ws.io, &name_buf);
                var branch_buf: [96]u8 = undefined;
                var branch_len: usize = 0;
                var is_claude = false;
                var unread = false;
                var status: session_mod.TaskStatus = .idle;
                for (tab.panes.items, 0..) |p, pi| {
                    p.mutex.lockUncancelable(ws.io);
                    if (pi == tab.active_pane_idx) {
                        const br = p.git.branchSlice();
                        branch_len = sanitize.truncateUtf8(br, branch_buf.len).len;
                        @memcpy(branch_buf[0..branch_len], br[0..branch_len]);
                    }
                    if (p.is_claude) is_claude = true;
                    if (p.unread) unread = true;
                    if (p.status == .waiting_input) {
                        status = .waiting_input;
                    } else if (p.status == .done and status != .waiting_input) {
                        status = .done;
                    } else if (p.status == .running and status == .idle) {
                        status = .running;
                    } else if (p.status == .exited and tab.panes.items.len == 1) {
                        status = .exited;
                    }
                    p.mutex.unlock(ws.io);
                }

                const icon_sz = 20.0 * s;
                const icon_rect = Rect{
                    .x = row_rect.x + 8 * s,
                    .y = row_rect.y + (row_h - icon_sz) * 0.5,
                    .w = icon_sz,
                    .h = icon_sz,
                };
                if (is_claude) {
                    self.drawRoundedRect(icon_rect, 3 * s, .{ .r = 36, .g = 24, .b = 20, .a = 255 });
                    if (self.claude_tex) |ct| {
                        const pad_i = 2.0 * s;
                        const dst = sdl.SDL_FRect{
                            .x = icon_rect.x + pad_i,
                            .y = icon_rect.y + pad_i,
                            .w = icon_rect.w - pad_i * 2.0,
                            .h = icon_rect.h - pad_i * 2.0,
                        };
                        _ = sdl.SDL_RenderTexture(self.sdl_renderer, ct, null, &dst);
                    } else {
                        self.drawTextCentered("*", icon_rect, ui_px, true, config.theme.claude_accent);
                    }
                } else {
                    self.drawRoundedRect(icon_rect, 3 * s, config.theme.app_bg.withAlpha(170));
                    self.drawTextCentered(">_", icon_rect, xs_px, true, config.theme.text_secondary);
                }

                self.drawStatusBadge(icon_rect, status, row_bg, s, now_ms);

                const close_rect = Rect{ .x = row_rect.x + row_rect.w - 19 * s, .y = row_rect.y + (row_h - 16 * s) * 0.5, .w = 16 * s, .h = 16 * s };
                const col_btn_rect = Rect{ .x = close_rect.x - 16 * s, .y = close_rect.y, .w = 15 * s, .h = 16 * s };
                const tag_btn_rect = Rect{ .x = col_btn_rect.x - 16 * s, .y = close_rect.y, .w = 15 * s, .h = 16 * s };

                const text_x = icon_rect.x + icon_sz + 7 * s;
                const right_limit = if (is_hovered and ws.dragging_tab_id == 0) tag_btn_rect.x - 4 * s else row_rect.x + row_rect.w - 14 * s;
                var line1_w = @max(24.0, right_limit - text_x);

                if (tab.panes.items.len > 1 and !is_hovered) {
                    var sp_buf: [8]u8 = undefined;
                    const sp_lbl = std.fmt.bufPrint(&sp_buf, "{d}P", .{tab.panes.items.len}) catch "2P";
                    const sp_w = self.atlas.measureTextWidth(sp_lbl, xs_px, true) + 6 * s;
                    const sp_r = Rect{ .x = right_limit - sp_w, .y = row_rect.y + 4 * s, .w = sp_w, .h = 14 * s };
                    self.drawRoundedRect(sp_r, 2 * s, tpal.tag_bg);
                    self.drawTextCentered(sp_lbl, sp_r, xs_px, true, tpal.accent);
                    line1_w = @max(20.0, sp_r.x - text_x - 4 * s);
                }

                const tag_txt = tab.tagSlice();
                if (ws.edit_tab_id == tab.id and ws.edit_mode == .edit_tag) {
                    const er = Rect{ .x = text_x - 2 * s, .y = row_rect.y + 3 * s, .w = line1_w + 4 * s, .h = 17 * s };
                    self.fillRect(er, config.theme.app_bg);
                    self.drawBorder1px(er, config.theme.pane_focus_bar);
                    self.drawEditField(ws, "#", text_x + 1 * s, row_rect.y + 5 * s, line1_w, xs_px, true, tpal.accent, s);
                } else if (ws.edit_tab_id == tab.id and ws.edit_mode == .rename_tab) {
                    const er = Rect{ .x = text_x - 2 * s, .y = row_rect.y + 3 * s, .w = line1_w + 4 * s, .h = 17 * s };
                    self.fillRect(er, config.theme.app_bg);
                    self.drawBorder1px(er, config.theme.pane_focus_bar);
                    self.drawEditField(ws, "", text_x + 1 * s, row_rect.y + 5 * s, line1_w, sm_px, false, config.theme.text_primary, s);
                } else {
                    if (tag_txt.len > 0 and !is_hovered) {
                        const tw = @min(62 * s, self.atlas.measureTextWidth(tag_txt, xs_px, true) + 8 * s);
                        const tag_r = Rect{ .x = text_x + line1_w - tw, .y = row_rect.y + 4 * s, .w = tw, .h = 14 * s };
                        self.drawRoundedRect(tag_r, 2 * s, tpal.tag_bg);
                        self.drawTextCentered(tag_txt, tag_r, xs_px, true, tpal.accent);
                        line1_w = @max(18.0, tag_r.x - text_x - 4 * s);
                    }
                    self.drawTextTruncated(
                        display_name,
                        text_x,
                        row_rect.y + 4 * s,
                        line1_w,
                        sm_px,
                        is_active,
                        if (is_active) config.theme.text_primary else config.theme.text_secondary,
                    );
                }

                const line2_w = @max(24.0, right_limit - text_x);
                const line2_y = row_rect.y + 21 * s;
                // The state in words, in the color of its badge, so the badge is not the only cue.
                const status_word: ?[]const u8 = switch (status) {
                    .running => "working",
                    .done => "done",
                    .waiting_input => "needs you",
                    .exited => "exited",
                    .idle => null,
                };
                var line2_x = text_x;
                if (status_word) |word| {
                    self.drawTextTruncated(word, line2_x, line2_y, line2_w, xs_px, true, statusColor(status));
                    line2_x += self.atlas.measureTextWidth(word, xs_px, true) + 6 * s;
                }
                const rest_w = line2_w - (line2_x - text_x);
                if (branch_len > 0) {
                    if (rest_w > 28 * s) {
                        var br_line: [110]u8 = undefined;
                        const br_str = std.fmt.bufPrint(&br_line, "\xee\x82\xa0 {s}", .{branch_buf[0..branch_len]}) catch branch_buf[0..branch_len];
                        self.drawTextTruncated(br_str, line2_x, line2_y, rest_w, xs_px, false, config.theme.text_muted);
                    }
                } else if (status_word == null) {
                    const status_hint = if (tab.panes.items.len > 1) "split" else "shell";
                    self.drawTextTruncated(status_hint, text_x, line2_y, line2_w, xs_px, false, config.theme.text_muted);
                }

                self.pushClippedHit(row_rect, list_clip, .tab_row, tab.id, group.id);

                if (is_hovered and ws.dragging_tab_id == 0) {
                    const tag_hov = tag_btn_rect.contains(mouse_x, mouse_y);
                    if (tag_hov) self.fillRect(tag_btn_rect, config.theme.hairline_strong);
                    self.drawTextCentered("#", tag_btn_rect, xs_px, true, if (tag_hov) config.theme.text_primary else config.theme.text_muted);
                    self.pushClippedHit(tag_btn_rect, list_clip, .tab_tag_btn, tab.id, 0);

                    const col_hov_btn = col_btn_rect.contains(mouse_x, mouse_y);
                    if (col_hov_btn) self.fillRect(col_btn_rect, config.theme.hairline_strong);
                    const mini_sw = Rect{ .x = col_btn_rect.x + 4 * s, .y = col_btn_rect.y + 4 * s, .w = 7 * s, .h = 7 * s };
                    self.fillRect(mini_sw, tpal.accent);
                    self.pushClippedHit(col_btn_rect, list_clip, .tab_color_btn, tab.id, 0);

                    const x_hov = close_rect.contains(mouse_x, mouse_y);
                    if (x_hov) self.fillRect(close_rect, config.theme.hairline_strong);
                    self.drawTextCentered("x", close_rect, xs_px, true, if (x_hov) config.theme.text_primary else config.theme.text_muted);
                    self.pushClippedHit(close_rect, list_clip, .tab_close, tab.id, 0);
                } else if (unread) {
                    const dot = Rect{ .x = row_rect.x + row_rect.w - 10 * s, .y = row_rect.y + (row_h - 6 * s) * 0.5, .w = 6 * s, .h = 6 * s };
                    self.drawCircle(dot, config.theme.unread_dot);
                }

                row_y += row_h;
                visible_idx += 1;
            }

            self.drawBorder1px(group_box, gpal.divider);
            if (active_row_border_rect) |ar| {
                self.drawBorder1px(ar, active_row_border_col);
            }
            cur_y += group_box_h + 9 * s;
            self.markGroupDropTarget(ws, drag_gid, group.id, group_top_y, cur_y, list_clip, mouse_x, mouse_y, &drop_indicator_y);
        }

        // Above the first group or below the last one.
        if (drag_gid != 0 and drop_indicator_y == null and first_gid != 0 and mouse_x >= 0 and mouse_x < sb.w) {
            const above = mouse_y < list_top;
            const edge_gid = if (above) first_gid else last_gid;
            if ((above or mouse_y >= cur_y) and (edge_gid != drag_gid or leaves_group)) {
                ws.drag_drop_target_group_id = edge_gid;
                ws.drag_drop_after = !above;
                drop_indicator_y = if (above) list_top else cur_y - 4.0;
            }
        }
        if (ws.drag_drop_target_group_id != 0 and leaves_group) ws.drag_drop_effect = .take_out;

        if (drop_indicator_y) |iy| {
            self.fillRect(.{ .x = pad, .y = iy - 1.0 * s, .w = inner_w, .h = @max(2.0, @round(2.0 * s)) }, config.theme.drag_insert_line);
        }

        self.sidebar_content_h = @max(0.0, (cur_y + ws.sidebar_scroll_y) - list_top);
        self.sidebar_max_scroll = @max(0.0, self.sidebar_content_h - list_clip.h);

        // Smoothly bring newly selected tab into view if requested
        if (ws.ensure_active_tab_visible) {
            ws.ensure_active_tab_visible = false;
            if (active_row_top_content) |top_c| {
                const bot_c = active_row_bot_content.?;
                if (top_c < ws.sidebar_scroll_y) {
                    ws.sidebar_scroll_y = @max(0.0, top_c - 8 * s);
                } else if (bot_c > ws.sidebar_scroll_y + list_clip.h) {
                    ws.sidebar_scroll_y = @min(self.sidebar_max_scroll, bot_c - list_clip.h + 8 * s);
                }
            }
        }
        ws.sidebar_scroll_y = std.math.clamp(ws.sidebar_scroll_y, 0.0, self.sidebar_max_scroll);

        // Slim 3px linear scrollbar thumb (draggable!) whenever content overflows
        if (self.sidebar_max_scroll > 0.5) {
            const track = Rect{
                .x = sb.w - 6 * s,
                .y = list_clip.y + 2 * s,
                .w = 5 * s,
                .h = @max(16.0, list_clip.h - 4 * s),
            };
            const visible_ratio = std.math.clamp(list_clip.h / self.sidebar_content_h, 0.08, 1.0);
            const thumb_h = @max(22 * s, track.h * visible_ratio);
            const scroll_ratio = ws.sidebar_scroll_y / self.sidebar_max_scroll;
            const thumb_y = track.y + (track.h - thumb_h) * scroll_ratio;
            const thumb = Rect{ .x = sb.w - 4.5 * s, .y = thumb_y, .w = 3 * s, .h = thumb_h };
            const sb_hov = track.contains(mouse_x, mouse_y);
            self.fillRect(thumb, if (sb_hov) config.theme.text_secondary else config.theme.hairline_strong);
            self.pushHit(track, .sidebar_scrollbar, 0, 0);
        }

        if (new_hovered_tab_id != ws.hovered_tab_id) {
            ws.hovered_tab_id = new_hovered_tab_id;
            ws.hover_start_ms = now_ms;
        }
    }

    fn renderAutocompleteDropdown(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
    ) void {
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 1.0) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.5) * s));

        const row_h = 24.0 * s;
        const foot_h = 18.0 * s;
        const box_w = @min(440.0 * s, @max(220.0 * s, self.ac_pane_rect.w - 24 * s));
        const box_h = @as(f32, @floatFromInt(ws.ac_count)) * row_h + foot_h + 6 * s;

        // Place below cursor if space, otherwise flip cleanly above cursor
        const min_x = self.ac_pane_rect.x + 8 * s;
        const max_x = @max(min_x, self.ac_pane_rect.x + self.ac_pane_rect.w - box_w - 8 * s);
        const bx = clampInside(self.ac_anchor_x - 24 * s, min_x, max_x);
        const by = if (self.ac_anchor_y + box_h + 6 * s <= m.term_rect.h)
            self.ac_anchor_y + 3 * s
        else
            @max(8 * s, self.ac_anchor_y - m.cell_h - box_h - 3 * s);

        const box = Rect{ .x = bx, .y = by, .w = box_w, .h = box_h };
        self.fillRect(.{ .x = box.x + 2 * s, .y = box.y + 3 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 150 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.popover_border);

        var ry = box.y + 3 * s;
        for (0..ws.ac_count) |i| {
            const sug = ws.ac_suggestions[i];
            const rr = Rect{ .x = box.x + 3 * s, .y = ry, .w = box.w - 6 * s, .h = row_h };
            const is_sel = (i == ws.ac_selected_idx);
            const is_hov = rr.contains(mouse_x, mouse_y);

            if (is_sel) {
                self.fillRect(rr, config.theme.pick_bg);
                self.drawBorder1px(rr, config.theme.pick_border);
            } else if (is_hov) {
                self.fillRect(rr, config.theme.hairline);
            }

            var text_max_w = rr.w - 16 * s;
            if (ws.ac_is_pinned[i]) {
                const bw = 34.0 * s;
                const br = Rect{ .x = rr.x + rr.w - bw - 6 * s, .y = rr.y + 4 * s, .w = bw, .h = row_h - 8 * s };
                self.drawRoundedRect(br, 2 * s, config.theme.status_wait_bg);
                self.drawTextCentered("pin", br, xs_px, true, config.theme.status_wait_fg);
                text_max_w = @max(40.0, br.x - (rr.x + 8 * s) - 6 * s);
            } else if (sug.from_same_project) {
                const bw = 38.0 * s;
                const br = Rect{ .x = rr.x + rr.w - bw - 6 * s, .y = rr.y + 4 * s, .w = bw, .h = row_h - 8 * s };
                self.drawRoundedRect(br, 2 * s, config.theme.status_done_bg);
                self.drawTextCentered("proj", br, xs_px, true, config.theme.status_done_fg);
                text_max_w = @max(40.0, br.x - (rr.x + 8 * s) - 6 * s);
            }

            self.drawTextTruncated(
                sug.cmd,
                rr.x + 8 * s,
                rr.y + 5 * s,
                text_max_w,
                sm_px,
                is_sel,
                if (is_sel) config.theme.text_primary else config.theme.text_secondary,
            );
            self.pushHit(rr, .ac_item, i, 0);
            ry += row_h;
        }

        // Crisp footer hint strip
        self.fillRect(.{ .x = box.x + 1, .y = ry + 1, .w = box.w - 2, .h = 1 }, config.theme.hairline);
        self.drawTextTruncated(
            "Tab/Right accept  |  Alt+Up/Down pick  |  Ctrl+R history  |  Esc hide",
            box.x + 8 * s,
            ry + 4 * s,
            box.w - 16 * s,
            xs_px,
            false,
            config.theme.text_muted,
        );
    }

    fn renderHistoryPalette(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 0.5) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));

        const pal_w = @min(560.0 * s, m.term_rect.w - 32 * s);
        const row_h = 26.0 * s;
        const max_rows = @max(@as(usize, 1), ws.history_count);
        const head_h = 34.0 * s;
        const foot_h = 22.0 * s;
        const pal_h = head_h + @as(f32, @floatFromInt(max_rows)) * row_h + foot_h + 8 * s;

        const px = m.term_rect.x + (m.term_rect.w - pal_w) * 0.5;
        const py = @max(18 * s, (m.term_rect.h - pal_h) * 0.28);
        const box = Rect{ .x = px, .y = py, .w = pal_w, .h = pal_h };
        self.hist_palette_rect = box;

        self.fillRect(.{ .x = box.x + 3 * s, .y = box.y + 5 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 165 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.pane_focus_bar);

        // Input header + scope toggle chip ([This project] / [All history])
        const scope_lbl = if (ws.history_project_only) "This project" else "All history";
        const scope_w = self.atlas.measureTextWidth(scope_lbl, xs_px, true) + 14 * s;
        const scope_r = Rect{ .x = box.x + box.w - scope_w - 8 * s, .y = box.y + 7 * s, .w = scope_w, .h = 20 * s };
        const scope_hov = scope_r.contains(mouse_x, mouse_y);
        self.drawRoundedRect(
            scope_r,
            2 * s,
            if (ws.history_project_only) config.theme.status_done_bg else if (scope_hov) config.theme.hairline_strong else config.theme.hairline,
        );
        self.drawTextCentered(
            scope_lbl,
            scope_r,
            xs_px,
            true,
            if (ws.history_project_only) config.theme.status_done_fg else config.theme.text_secondary,
        );
        self.pushHit(scope_r, .hist_scope_toggle, 0, 0);

        const q = ws.history_query[0..ws.history_query_len];
        const qx = box.x + 10 * s;
        const qy = box.y + 10 * s;
        const qw = @max(40.0, scope_r.x - qx - 8 * s);
        if (q.len == 0) {
            self.drawTextTruncated("Search command history...", qx, qy, qw, sm_px, false, config.theme.text_muted);
        } else {
            self.drawTextTruncated(q, qx, qy, qw, sm_px, false, config.theme.text_primary);
        }
        if (@mod(@divTrunc(now_ms, 500), 2) == 0) {
            const tw = self.atlas.measureTextWidth(q, sm_px, false);
            self.fillRect(.{ .x = @min(qx + tw + 1, qx + qw), .y = box.y + 8 * s, .w = @max(1.5, 1.5 * s), .h = 18 * s }, config.theme.text_primary);
        }

        self.fillRect(.{ .x = box.x + 1, .y = box.y + head_h, .w = box.w - 2, .h = 1 }, config.theme.hairline);

        var active_cwd_buf: [512]u8 = undefined;
        const active_cwd = ws.activeCwdCopy(&active_cwd_buf);

        var ry = box.y + head_h + 4 * s;
        if (ws.history_count == 0) {
            self.drawTextTruncated("No matching commands yet — run commands and they'll save automatically.", box.x + 10 * s, ry + 6 * s, box.w - 20 * s, xs_px, false, config.theme.text_muted);
            ry += row_h;
        } else {
            for (0..ws.history_count) |i| {
                const item = ws.history_results[i];
                const rr = Rect{ .x = box.x + 4 * s, .y = ry, .w = box.w - 8 * s, .h = row_h };
                const is_sel = (i == ws.history_selected_idx);
                const is_hov = rr.contains(mouse_x, mouse_y);
                if (is_sel) {
                    self.fillRect(rr, config.theme.pick_bg);
                    self.drawBorder1px(rr, config.theme.pick_border);
                } else if (is_hov) {
                    self.fillRect(rr, config.theme.hairline);
                }

                // Right-most clickable Pin toggle (`pin` / `+`) to bookmark into this project!
                const is_pinned = ws.commands.isPinned(active_cwd, item.cmd);
                const pin_w = 28.0 * s;
                const pin_r = Rect{ .x = rr.x + rr.w - pin_w - 6 * s, .y = rr.y + 4 * s, .w = pin_w, .h = row_h - 8 * s };
                const pin_hov = pin_r.contains(mouse_x, mouse_y);
                if (is_pinned) {
                    self.drawRoundedRect(pin_r, 2 * s, config.theme.status_wait_bg);
                    self.drawTextCentered("pin", pin_r, xs_px, true, config.theme.status_wait_fg);
                } else if (pin_hov or is_hov or is_sel) {
                    if (pin_hov) self.drawRoundedRect(pin_r, 2 * s, config.theme.hairline_strong);
                    self.drawTextCentered("+pin", pin_r, xs_px, false, if (pin_hov) config.theme.text_primary else config.theme.text_muted);
                }

                var right_x = pin_r.x - 6 * s;
                if (item.count > 1) {
                    var cb: [16]u8 = undefined;
                    const cs = std.fmt.bufPrint(&cb, "x{d}", .{item.count}) catch "";
                    const cw = self.atlas.measureTextWidth(cs, xs_px, false);
                    self.drawTextTruncated(cs, right_x - cw, rr.y + 6 * s, cw + 4, xs_px, false, config.theme.text_muted);
                    right_x -= cw + 8 * s;
                }
                if (item.from_same_project) {
                    const bw = 38.0 * s;
                    const br = Rect{ .x = right_x - bw, .y = rr.y + 5 * s, .w = bw, .h = row_h - 10 * s };
                    self.drawRoundedRect(br, 2 * s, config.theme.status_done_bg);
                    self.drawTextCentered("proj", br, xs_px, true, config.theme.status_done_fg);
                    right_x = br.x - 6 * s;
                }

                self.drawTextTruncated(
                    item.cmd,
                    rr.x + 8 * s,
                    rr.y + 6 * s,
                    @max(40.0, right_x - (rr.x + 8 * s)),
                    sm_px,
                    is_sel,
                    if (is_sel) config.theme.text_primary else config.theme.text_secondary,
                );
                self.pushHit(rr, .hist_item, i, 0);
                self.pushHit(pin_r, .hist_pin_toggle, i, 0);
                ry += row_h;
            }
        }

        self.fillRect(.{ .x = box.x + 1, .y = ry + 2 * s, .w = box.w - 2, .h = 1 }, config.theme.hairline);
        self.drawTextTruncated(
            "Enter run  |  Shift+Enter insert  |  Ctrl+S pin  |  Tab scope  |  Esc close",
            box.x + 10 * s,
            ry + 6 * s,
            box.w - 20 * s,
            xs_px,
            false,
            config.theme.text_muted,
        );
    }

    fn renderCommandPalette(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 0.5) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));

        const pal_w = @min(600.0 * s, m.term_rect.w - 32 * s);
        const row_h = 28.0 * s;
        const max_rows = @max(@as(usize, 1), ws.cmd_count);
        const head_h = 36.0 * s;
        const foot_h = 22.0 * s;
        const pal_h = head_h + @as(f32, @floatFromInt(max_rows)) * row_h + foot_h + 8 * s;

        const px = m.term_rect.x + (m.term_rect.w - pal_w) * 0.5;
        const py = @max(18 * s, (m.term_rect.h - pal_h) * 0.24);
        const box = Rect{ .x = px, .y = py, .w = pal_w, .h = pal_h };
        self.cmd_palette_rect = box;

        self.fillRect(.{ .x = box.x + 3 * s, .y = box.y + 5 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 170 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.pane_focus_bar);

        var cwd_buf: [512]u8 = undefined;
        const cwd = ws.activeCwdCopy(&cwd_buf);
        const proj_key = project_commands.ProjectCommandStore.projectKeyForDir(cwd);

        // Right-side chip: [+ Pin] when user typed text, otherwise project name badge
        const q = ws.cmd_query[0..ws.cmd_query_len];
        const q_trimmed = std.mem.trim(u8, q, " \t");
        var right_limit = box.x + box.w - 8 * s;
        if (q_trimmed.len > 0) {
            const btn_lbl = "+ Pin";
            const bw = self.atlas.measureTextWidth(btn_lbl, xs_px, true) + 14 * s;
            const br = Rect{ .x = right_limit - bw, .y = box.y + 8 * s, .w = bw, .h = 20 * s };
            const hov = br.contains(mouse_x, mouse_y);
            self.drawRoundedRect(br, 2 * s, if (hov) config.theme.status_wait_fg else config.theme.status_wait_bg);
            self.drawTextCentered(btn_lbl, br, xs_px, true, if (hov) config.theme.app_bg else config.theme.status_wait_fg);
            self.pushHit(br, .cmd_pin_typed, 0, 0);
            right_limit = br.x - 8 * s;
        } else {
            const pw = @min(140 * s, self.atlas.measureTextWidth(proj_key, xs_px, true) + 14 * s);
            const pr = Rect{ .x = right_limit - pw, .y = box.y + 8 * s, .w = pw, .h = 20 * s };
            self.drawRoundedRect(pr, 2 * s, config.theme.hairline);
            self.drawTextCentered(proj_key, pr, xs_px, true, config.theme.text_secondary);
            right_limit = pr.x - 8 * s;
        }

        const qx = box.x + 10 * s;
        const qy = box.y + 11 * s;
        const qw = @max(60.0, right_limit - qx);
        if (q.len == 0) {
            self.drawTextTruncated("Project commands (filter or type `alias :: cmd` + Ctrl+S to pin)...", qx, qy, qw, sm_px, false, config.theme.text_muted);
        } else {
            self.drawTextTruncated(q, qx, qy, qw, sm_px, false, config.theme.text_primary);
        }
        if (@mod(@divTrunc(now_ms, 500), 2) == 0) {
            const tw = self.atlas.measureTextWidth(q, sm_px, false);
            self.fillRect(.{ .x = @min(qx + tw + 1, qx + qw), .y = box.y + 9 * s, .w = @max(1.5, 1.5 * s), .h = 18 * s }, config.theme.text_primary);
        }

        self.fillRect(.{ .x = box.x + 1, .y = box.y + head_h, .w = box.w - 2, .h = 1 }, config.theme.hairline);

        var ry = box.y + head_h + 4 * s;
        if (ws.cmd_count == 0) {
            self.drawTextTruncated("No saved or detected commands yet — type one above and press Ctrl+S to pin it here.", box.x + 10 * s, ry + 7 * s, box.w - 20 * s, xs_px, false, config.theme.text_muted);
            ry += row_h;
        } else {
            for (0..ws.cmd_count) |i| {
                const item = ws.cmd_results[i];
                const rr = Rect{ .x = box.x + 4 * s, .y = ry, .w = box.w - 8 * s, .h = row_h };
                const is_sel = (i == ws.cmd_selected_idx);
                const is_hov = rr.contains(mouse_x, mouse_y);
                if (is_sel) {
                    self.fillRect(rr, config.theme.pick_bg);
                    self.drawBorder1px(rr, config.theme.pick_border);
                } else if (is_hov) {
                    self.fillRect(rr, config.theme.hairline);
                }

                // Source badge (pin / venv / py / pnpm / deno / zig / docker)
                const badge_txt = item.source.badge();
                const bw = @max(34.0 * s, self.atlas.measureTextWidth(badge_txt, xs_px, true) + 10 * s);
                const br = Rect{ .x = rr.x + rr.w - bw - 6 * s, .y = rr.y + 5 * s, .w = bw, .h = row_h - 10 * s };
                const b_bg = switch (item.source) {
                    .pinned_project, .pinned_global => config.theme.status_wait_bg,
                    .detected_venv => config.theme.status_done_bg,
                    else => config.theme.hairline,
                };
                const b_fg = switch (item.source) {
                    .pinned_project, .pinned_global => config.theme.status_wait_fg,
                    .detected_venv => config.theme.status_done_fg,
                    else => config.theme.text_secondary,
                };
                self.drawRoundedRect(br, 2 * s, b_bg);
                self.drawTextCentered(badge_txt, br, xs_px, true, b_fg);

                var tx = rr.x + 8 * s;
                const max_right = br.x - 8 * s;
                if (item.label.len > 0) {
                    const lw = @min(130 * s, self.atlas.measureTextWidth(item.label, sm_px, true) + 4 * s);
                    self.drawTextTruncated(item.label, tx, rr.y + 7 * s, lw, sm_px, true, config.theme.text_primary);
                    tx += lw + 8 * s;
                }
                if (max_right > tx + 24 * s) {
                    self.drawTextTruncated(
                        item.cmd,
                        tx,
                        rr.y + 7 * s,
                        max_right - tx,
                        sm_px,
                        is_sel and item.label.len == 0,
                        if (is_sel) config.theme.text_primary else config.theme.text_secondary,
                    );
                }

                self.pushHit(rr, .cmd_item, i, 0);
                self.pushHit(br, .cmd_toggle_pin, i, 0);
                ry += row_h;
            }
        }

        self.fillRect(.{ .x = box.x + 1, .y = ry + 2 * s, .w = box.w - 2, .h = 1 }, config.theme.hairline);
        self.drawTextTruncated(
            "Enter run  |  Shift+Enter insert  |  Ctrl+S pin  |  Del unpin  |  Esc close",
            box.x + 10 * s,
            ry + 6 * s,
            box.w - 20 * s,
            xs_px,
            false,
            config.theme.text_muted,
        );
    }

    fn renderBranchPickerPopover(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
        now_ms: i64,
    ) void {
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 0.5) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));

        const max_visible: usize = 8;
        const total = ws.branchTotalRows();
        const visible_rows = @max(@as(usize, 1), @min(total, max_visible));
        const has_scroll = total > max_visible;

        const pop_w = @min(296.0 * s, @max(180.0 * s, m.term_rect.w - 16 * s));
        const head_h = 32.0 * s;
        const row_h = 26.0 * s;
        const foot_h = 20.0 * s;
        const pop_h = head_h + @as(f32, @floatFromInt(visible_rows)) * row_h + foot_h + 8 * s;

        const anchor_x = if (self.branch_btn_rect.w > 0) self.branch_btn_rect.x else (m.term_rect.x + 12 * s);
        const min_x = m.term_rect.x + 6 * s;
        const max_x = @max(min_x, m.term_rect.x + m.term_rect.w - pop_w - 6 * s);
        const px = std.math.clamp(anchor_x, min_x, max_x);
        const py = @max(8 * s, m.statusbar_rect.y - pop_h - 4 * s);
        const box = Rect{ .x = px, .y = py, .w = pop_w, .h = pop_h };
        self.branch_picker_rect = box;

        self.fillRect(.{ .x = box.x + 2 * s, .y = box.y + 4 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 165 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.popover_border);

        // Header filter input + branch count badge
        var cnt_buf: [16]u8 = undefined;
        const cnt_str = std.fmt.bufPrint(&cnt_buf, "{d}", .{ws.branch_all_count}) catch "";
        const cnt_w = @max(22.0 * s, self.atlas.measureTextWidth(cnt_str, xs_px, true) + 10 * s);
        const cnt_r = Rect{ .x = box.x + box.w - cnt_w - 8 * s, .y = box.y + 7 * s, .w = cnt_w, .h = 18 * s };
        self.drawRoundedRect(cnt_r, 2 * s, config.theme.hairline);
        self.drawTextCentered(cnt_str, cnt_r, xs_px, true, config.theme.text_secondary);

        const q = ws.branch_query[0..ws.branch_query_len];
        const qx = box.x + 10 * s;
        const qy = box.y + 9 * s;
        const qw = @max(60.0, cnt_r.x - qx - 8 * s);
        if (q.len == 0) {
            self.drawTextTruncated("Switch or create branch...", qx, qy, qw, sm_px, false, config.theme.text_muted);
        } else {
            self.drawTextTruncated(q, qx, qy, qw, sm_px, false, config.theme.text_primary);
        }
        if (@mod(@divTrunc(now_ms, 500), 2) == 0) {
            const tw = self.atlas.measureTextWidth(q, sm_px, false);
            self.fillRect(.{ .x = @min(qx + tw + 1, qx + qw), .y = box.y + 8 * s, .w = @max(1.5, 1.5 * s), .h = 16 * s }, config.theme.branch_gold);
        }

        self.fillRect(.{ .x = box.x + 1, .y = box.y + head_h, .w = box.w - 2, .h = 1 }, config.theme.hairline);

        const list_top = box.y + head_h + 4 * s;
        const row_right_pad: f32 = if (has_scroll) 10 * s else 4 * s;
        var ry = list_top;

        if (total == 0) {
            self.drawTextTruncated("No matching branches", box.x + 10 * s, ry + 6 * s, box.w - 20 * s, xs_px, false, config.theme.text_muted);
            ry += row_h;
        } else {
            const max_off = if (total > max_visible) total - max_visible else 0;
            const start_i = @min(ws.branch_scroll_offset, max_off);
            const end_i = @min(total, start_i + max_visible);
            var idx = start_i;
            while (idx < end_i) : (idx += 1) {
                const rr = Rect{ .x = box.x + 4 * s, .y = ry, .w = box.w - 4 * s - row_right_pad, .h = row_h };
                const is_sel = (idx == ws.branch_selected_idx);
                const is_hov = rr.contains(mouse_x, mouse_y);
                if (is_sel) {
                    self.fillRect(rr, config.theme.pick_bg);
                    self.drawBorder1px(rr, config.theme.pick_border);
                } else if (is_hov) {
                    self.fillRect(rr, config.theme.hairline);
                }

                if (idx < ws.branch_filtered_count) {
                    const entry = ws.branch_all[ws.branch_filtered[idx]];
                    const name = entry.slice();

                    // Active dot / git branch glyph
                    const dot_r = Rect{ .x = rr.x + 8 * s, .y = rr.y + (row_h - 6 * s) * 0.5, .w = 6 * s, .h = 6 * s };
                    if (entry.is_current) {
                        self.drawCircle(dot_r, config.theme.branch_gold);
                    }

                    var right_limit = rr.x + rr.w - 8 * s;
                    if (entry.is_current) {
                        const cur_lbl = "current";
                        const cw = self.atlas.measureTextWidth(cur_lbl, xs_px, true) + 8 * s;
                        const cr = Rect{ .x = right_limit - cw, .y = rr.y + 5 * s, .w = cw, .h = row_h - 10 * s };
                        self.drawRoundedRect(cr, 2 * s, config.theme.hairline_strong);
                        self.drawTextCentered(cur_lbl, cr, xs_px, true, config.theme.branch_gold);
                        right_limit = cr.x - 6 * s;
                    }

                    const tx = rr.x + 20 * s;
                    const text_col = if (entry.is_current)
                        config.theme.branch_gold
                    else if (is_sel or is_hov)
                        config.theme.text_primary
                    else
                        config.theme.text_secondary;
                    self.drawTextTruncated(name, tx, rr.y + 6 * s, @max(24.0, right_limit - tx), sm_px, entry.is_current or is_sel, text_col);
                    self.pushHit(rr, .branch_item, idx, 0);
                } else {
                    // Create new branch row (`git checkout -b <query>`)
                    const new_name = ws.branchQueryTrimmed();
                    var create_buf: [128]u8 = undefined;
                    const create_str = std.fmt.bufPrint(&create_buf, "+ Create \"{s}\"", .{new_name}) catch "+ Create branch";
                    const new_lbl = "new";
                    const nw = self.atlas.measureTextWidth(new_lbl, xs_px, true) + 10 * s;
                    const nr = Rect{ .x = rr.x + rr.w - nw - 6 * s, .y = rr.y + 5 * s, .w = nw, .h = row_h - 10 * s };
                    self.drawRoundedRect(nr, 2 * s, config.theme.status_done_bg);
                    self.drawTextCentered(new_lbl, nr, xs_px, true, config.theme.status_done_fg);

                    self.drawTextTruncated(
                        create_str,
                        rr.x + 8 * s,
                        rr.y + 6 * s,
                        @max(24.0, nr.x - rr.x - 14 * s),
                        sm_px,
                        true,
                        config.theme.status_done_fg,
                    );
                    self.pushHit(rr, .branch_create_item, 0, 0);
                }
                ry += row_h;
            }

            if (has_scroll) {
                const track_h = @as(f32, @floatFromInt(visible_rows)) * row_h - 4 * s;
                const thumb_h = @max(18 * s, track_h * (@as(f32, @floatFromInt(max_visible)) / @as(f32, @floatFromInt(total))));
                const frac = @as(f32, @floatFromInt(start_i)) / @as(f32, @floatFromInt(max_off));
                const thumb_y = list_top + 2 * s + frac * (track_h - thumb_h);
                self.fillRect(.{ .x = box.x + box.w - 5 * s, .y = thumb_y, .w = 3 * s, .h = thumb_h }, config.theme.hairline_strong);
            }
        }

        self.fillRect(.{ .x = box.x + 1, .y = ry + 2 * s, .w = box.w - 2, .h = 1 }, config.theme.hairline);
        self.drawTextTruncated(
            "Enter switch  |  Type to filter/create  |  Esc close",
            box.x + 10 * s,
            ry + 5 * s,
            box.w - 20 * s,
            xs_px,
            false,
            config.theme.text_muted,
        );
    }

    fn renderColorPickerPopover(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        m: LayoutMetrics,
        mouse_x: f32,
        mouse_y: f32,
    ) void {
        const s = m.dpi_scale;
        const sw_sz = 16.0 * s;
        const gap = 5.0 * s;
        const pad = 7.0 * s;
        const count = config.GroupColor.all.len;
        const pop_w = pad * 2.0 + @as(f32, @floatFromInt(count)) * sw_sz + @as(f32, @floatFromInt(count - 1)) * gap;
        const pop_h = sw_sz + pad * 2.0;

        const px = clampInside(ws.color_picker_anchor_x, 8 * s, m.fb_w - pop_w - 8 * s);
        const py = clampInside(ws.color_picker_anchor_y, 8 * s, m.fb_h - pop_h - 8 * s);
        const box = Rect{ .x = px, .y = py, .w = pop_w, .h = pop_h };

        self.fillRect(.{ .x = box.x + 2 * s, .y = box.y + 3 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 140 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.popover_border);

        var sx = box.x + pad;
        for (config.GroupColor.all, 0..) |col, ci| {
            const sr = Rect{ .x = sx, .y = box.y + pad, .w = sw_sz, .h = sw_sz };
            // The swatches share the whole popover, so a click between two of them picks the
            // nearest and does not reach what is behind.
            const left = if (ci == 0) box.x else sr.x - gap * 0.5;
            const right = if (ci + 1 == count) box.x + box.w else sr.x + sr.w + gap * 0.5;
            const target = Rect{ .x = left, .y = box.y, .w = right - left, .h = box.h };
            const hov = target.contains(mouse_x, mouse_y);
            self.drawRoundedRect(sr, 2 * s, col.palette().accent);
            if (hov) self.drawBorder1px(sr, config.theme.text_primary);
            self.pushHit(target, .color_swatch_pick, ws.color_picker_id, @intFromEnum(col));
            sx += sw_sz + gap;
        }
    }

    /// While group `drag_gid` is dragged, by its header or by one of its tabs, makes another
    /// hovered group block (header + rows) the drop target. A dragged tab that is over a row that
    /// takes it already has that row as its target, so the group is not one.
    fn markGroupDropTarget(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        drag_gid: u32,
        group_id: u32,
        top_y: f32,
        bottom_y: f32,
        list_clip: Rect,
        mouse_x: f32,
        mouse_y: f32,
        drop_indicator_y: *?f32,
    ) void {
        _ = self;
        if (drag_gid == 0 or drag_gid == group_id) return;
        if (ws.dragging_tab_id != 0 and ws.drag_drop_target_tab_id != 0) return;
        if (!list_clip.contains(mouse_x, mouse_y)) return;
        if (mouse_y < top_y or mouse_y >= bottom_y) return;
        ws.drag_drop_target_group_id = group_id;
        ws.drag_drop_after = mouse_y >= (top_y + bottom_y) * 0.5;
        drop_indicator_y.* = if (ws.drag_drop_after) bottom_y - 4.0 else top_y - 2.0;
    }

    fn renderDragGhost(self: *Renderer, ws: *workspace_mod.Workspace, m: LayoutMetrics, mouse_y: f32) void {
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 1.5) * s));
        var nbuf: [512]u8 = undefined;
        var name: []const u8 = undefined;
        var pal: config.GroupColor.Palette = undefined;
        if (ws.dragging_group_id != 0) {
            const group = ws.findGroup(ws.dragging_group_id) orelse return;
            var count: usize = 0;
            for (ws.tabs.items) |t| {
                if (t.group_id == group.id) count += 1;
            }
            var short_buf: [512]u8 = undefined;
            const short_path = git_info.shortenHome(group.pathSlice(), ws.home_dir, &short_buf);
            name = std.fmt.bufPrint(&nbuf, "{s}  ({d})", .{ short_path, count }) catch short_path;
            pal = group.color.palette();
        } else {
            const tab = ws.findTab(ws.dragging_tab_id) orelse return;
            name = tab.displayName(ws.io, nbuf[0..128]);
            pal = ws.effectiveColor(tab).palette();
        }

        const gh = 32.0 * s;
        const ghost = Rect{
            .x = 10 * s,
            .y = clampInside(mouse_y - gh * 0.5, 36 * s, m.fb_h - gh - 6 * s),
            .w = m.sidebar_rect.w - 20 * s,
            .h = gh,
        };
        self.fillRect(ghost, pal.row_active.withAlpha(220));
        self.drawBorder1px(ghost, pal.border_active);
        // In words, because the line alone does not tell a new place from a new group.
        const effect: ?[]const u8 = if (ws.drag_drop_effect) |e| switch (e) {
            .join => "join group",
            .take_out => "take out",
        } else null;
        var name_w = ghost.w - 20 * s;
        if (effect) |txt| {
            const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));
            const tw = self.atlas.measureTextWidth(txt, xs_px, true);
            self.drawTextTruncated(txt, ghost.x + ghost.w - 10 * s - tw, ghost.y + 10 * s, tw + 1, xs_px, true, pal.accent);
            name_w = @max(20.0, name_w - tw - 8 * s);
        }
        self.drawTextTruncated(name, ghost.x + 10 * s, ghost.y + 9 * s, name_w, sm_px, true, config.theme.text_primary);
    }

    fn renderLinkPreviewPill(self: *Renderer, ws: *workspace_mod.Workspace, m: LayoutMetrics, url: []const u8) void {
        if (url.len == 0) return;
        const s = m.dpi_scale;
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));
        var label_buf: [560]u8 = undefined;
        const prefix = if (@import("builtin").os.tag == .macos) "Cmd+Click  " else "Ctrl+Click  ";
        const label = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ prefix, url }) catch url;
        const max_w = @max(120.0, m.term_rect.w - 24 * s);
        const tw = @min(max_w - 16 * s, self.atlas.measureTextWidth(label, xs_px, false));
        const box = Rect{
            .x = m.term_rect.x + 8 * s,
            .y = m.term_rect.y + m.term_rect.h - 24 * s,
            .w = tw + 16 * s,
            .h = 20 * s,
        };
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.popover_border);
        const ty = box.y + (box.h - @as(f32, @floatFromInt(xs_px))) * 0.5 - 1;
        self.drawTextTruncated(label, box.x + 8 * s, ty, box.w - 16 * s, xs_px, false, config.theme.pane_focus_bar);
    }

    fn renderButtonHint(self: *Renderer, ws: *workspace_mod.Workspace, m: LayoutMetrics) void {
        if (self.hover_hint.len == 0) return;
        const s = m.dpi_scale;
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));
        const tw = self.atlas.measureTextWidth(self.hover_hint, xs_px, false);
        const bw = tw + 14 * s;
        const bh = 22 * s;
        const bx = m.sidebar_rect.w + 6 * s;
        const by = clampInside(self.hover_hint_y, 6 * s, m.fb_h - bh - 6 * s);
        const box = Rect{ .x = bx, .y = by, .w = bw, .h = bh };
        self.fillRect(.{ .x = box.x + 2 * s, .y = box.y + 2 * s, .w = box.w, .h = box.h }, .{ .r = 0, .g = 0, .b = 0, .a = 130 });
        self.fillRect(box, config.theme.popover_bg);
        self.drawBorder1px(box, config.theme.popover_border);
        self.drawTextCentered(self.hover_hint, box, xs_px, false, config.theme.text_secondary);
    }

    fn renderHoverTooltip(self: *Renderer, ws: *workspace_mod.Workspace, m: LayoutMetrics, mouse_y: f32) void {
        const tab = ws.findTab(ws.hovered_tab_id) orelse return;
        const sess = tab.activePane() orelse return;
        const s = m.dpi_scale;
        const sm_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 1.0) * s));
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));

        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        var title_buf: [160]u8 = undefined;
        var title_len: usize = 0;
        var branch_buf: [96]u8 = undefined;
        var branch_len: usize = 0;
        var is_claude = false;
        var status: session_mod.TaskStatus = .idle;
        {
            sess.mutex.lockUncancelable(ws.io);
            cwd_len = sess.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], sess.cwd[0..cwd_len]);
            const msg = if (sess.last_notification_len > 0)
                sess.last_notification[0..sess.last_notification_len]
            else if (tab.custom_name_len > 0)
                tab.customNameSlice()
            else
                sess.displayName();
            title_len = sanitize.truncateUtf8(msg, title_buf.len).len;
            @memcpy(title_buf[0..title_len], msg[0..title_len]);
            const br = sess.git.branchSlice();
            branch_len = sanitize.truncateUtf8(br, branch_buf.len).len;
            @memcpy(branch_buf[0..branch_len], br[0..branch_len]);
            is_claude = sess.is_claude;
            status = sess.status;
            sess.mutex.unlock(ws.io);
        }

        const tip_w = 264.0 * s;
        const tip_h = (if (is_claude) @as(f32, 102.0) else 84.0) * s;
        const tip_x = m.sidebar_rect.w + 6.0 * s;
        const tip_y = clampInside(mouse_y - 20.0 * s, 10.0 * s, m.fb_h - tip_h - 10.0 * s);
        const card = Rect{ .x = tip_x, .y = tip_y, .w = tip_w, .h = tip_h };

        self.fillRect(.{ .x = card.x + 2 * s, .y = card.y + 3 * s, .w = card.w, .h = card.h }, .{ .r = 0, .g = 0, .b = 0, .a = 135 });
        self.fillRect(card, config.theme.popover_bg);
        self.drawBorder1px(card, config.theme.popover_border);

        const pad = 10.0 * s;
        var cy = card.y + 8.0 * s;

        const pill_label = switch (status) {
            .done => "Done",
            .running => "Running",
            .waiting_input => "Waiting input",
            .exited => "Exited",
            .idle => "Ready",
        };
        const pill_bg = switch (status) {
            .done => config.theme.status_done_bg,
            .running => config.theme.status_run_bg,
            .waiting_input => config.theme.status_wait_bg,
            else => config.theme.hairline,
        };
        const pill_fg = switch (status) {
            .done => config.theme.status_done_fg,
            .running => config.theme.status_run_fg,
            .waiting_input => config.theme.status_wait_fg,
            else => config.theme.text_secondary,
        };
        const pw = self.atlas.measureTextWidth(pill_label, xs_px, true) + 12 * s;
        const pr = Rect{ .x = card.x + pad, .y = cy, .w = pw, .h = 16 * s };
        self.drawRoundedRect(pr, 2 * s, pill_bg);
        self.drawTextCentered(pill_label, pr, xs_px, true, pill_fg);

        if (tab.panes.items.len > 1) {
            var pb: [16]u8 = undefined;
            const ps = std.fmt.bufPrint(&pb, "{d} panes", .{tab.panes.items.len}) catch "";
            self.drawTextTruncated(ps, pr.x + pr.w + 8 * s, cy + 2 * s, 80 * s, xs_px, false, config.theme.text_muted);
        }
        cy += 21 * s;

        var short_buf: [512]u8 = undefined;
        const sp = git_info.shortenHome(cwd_buf[0..cwd_len], ws.home_dir, &short_buf);
        self.drawPathTruncated(sp, card.x + pad, cy, tip_w - pad * 2, xs_px, config.theme.text_path);
        cy += 15 * s;

        if (branch_len > 0) {
            var br_line: [110]u8 = undefined;
            const br_str = std.fmt.bufPrint(&br_line, "\xee\x82\xa0 {s}", .{branch_buf[0..branch_len]}) catch branch_buf[0..branch_len];
            self.drawTextTruncated(br_str, card.x + pad, cy, tip_w - pad * 2, xs_px, false, config.theme.branch_gold);
            cy += 15 * s;
        }

        self.drawTextTruncated(title_buf[0..title_len], card.x + pad, cy, tip_w - pad * 2, sm_px, true, config.theme.text_primary);
        cy += 17 * s;

        if (is_claude) {
            if (self.claude_tex) |ct| {
                const icon_d = 12.0 * s;
                const dst = sdl.SDL_FRect{ .x = card.x + pad, .y = cy + 1 * s, .w = icon_d, .h = icon_d };
                _ = sdl.SDL_RenderTexture(self.sdl_renderer, ct, null, &dst);
                self.drawTextTruncated("Claude Code", card.x + pad + icon_d + 5 * s, cy, tip_w - pad * 2 - icon_d - 5 * s, xs_px, true, config.theme.claude_accent);
            } else {
                self.drawTextTruncated("* Claude Code", card.x + pad, cy, tip_w - pad * 2, xs_px, true, config.theme.claude_accent);
            }
        }
    }

    fn renderStatusBar(self: *Renderer, ws: *workspace_mod.Workspace, m: LayoutMetrics, mouse_x: f32, mouse_y: f32) void {
        const s = m.dpi_scale;
        const bar = m.statusbar_rect;
        const xs_px: u16 = @intFromFloat(@round((ws.cfg.ui_font_size - 2.0) * s));

        self.fillRect(bar, config.theme.statusbar_bg);
        self.fillRect(.{ .x = bar.x, .y = bar.y, .w = bar.w, .h = 1 }, config.theme.hairline);

        const active = ws.activeSession() orelse return;
        const tab = ws.activeTab() orelse return;
        var cwd_buf: [512]u8 = undefined;
        var cwd_len: usize = 0;
        var branch_buf: [96]u8 = undefined;
        var branch_len: usize = 0;
        var active_venv_buf: [48]u8 = undefined;
        var active_venv_len: usize = 0;
        var relaunch_buf: [256]u8 = undefined;
        var relaunch_len: usize = 0;
        var has_run_in_session = false;
        var exit_code: ?i32 = null;
        var duration_ms: u64 = 0;
        {
            active.mutex.lockUncancelable(ws.io);
            cwd_len = active.cwd_len;
            @memcpy(cwd_buf[0..cwd_len], active.cwd[0..cwd_len]);
            const br = active.git.branchSlice();
            branch_len = sanitize.truncateUtf8(br, branch_buf.len).len;
            @memcpy(branch_buf[0..branch_len], br[0..branch_len]);
            const av = active.activeVenvSlice();
            active_venv_len = sanitize.truncateUtf8(av, active_venv_buf.len).len;
            @memcpy(active_venv_buf[0..active_venv_len], av[0..active_venv_len]);
            const rc = if (active.cwd_held) "" else active.relaunchSlice();
            relaunch_len = sanitize.truncateUtf8(rc, relaunch_buf.len).len;
            @memcpy(relaunch_buf[0..relaunch_len], rc[0..relaunch_len]);
            has_run_in_session = active.has_run_in_session;
            exit_code = active.last_exit_code;
            duration_ms = active.last_duration_ms;
            active.mutex.unlock(ws.io);
        }

        const ty = bar.y + (bar.h - @as(f32, @floatFromInt(xs_px))) * 0.5 - 1;
        var cx = bar.x + 10.0 * s;

        // Flat linear CWD path (right-biased so folder name is always crisp)
        var short_buf: [512]u8 = undefined;
        const sp = git_info.shortenHome(cwd_buf[0..cwd_len], ws.home_dir, &short_buf);
        const max_cwd_w = @min(bar.w * 0.30, self.atlas.measureTextWidth(sp, xs_px, false) + 4 * s);
        self.drawPathTruncated(sp, cx, ty, @max(40 * s, max_cwd_w), xs_px, config.theme.text_secondary);
        cx += @max(40 * s, max_cwd_w) + 10 * s;

        // Clickable Git branch chip (Warp-style branch switcher!)
        self.branch_btn_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        if (branch_len > 0) {
            self.fillRect(.{ .x = cx - 5 * s, .y = bar.y + 5 * s, .w = 1, .h = bar.h - 10 * s }, config.theme.hairline);
            var br_line: [120]u8 = undefined;
            const caret = if (ws.branch_picker_open) "\xe2\x96\xb4" else "\xe2\x96\xbe";
            const br_str = std.fmt.bufPrint(&br_line, "\xee\x82\xa0 {s} {s}", .{ branch_buf[0..branch_len], caret }) catch branch_buf[0..branch_len];
            const bw = @min(156 * s, self.atlas.measureTextWidth(br_str, xs_px, false) + 12 * s);
            const br_rect = Rect{ .x = cx, .y = bar.y + 3 * s, .w = bw, .h = bar.h - 6 * s };
            const br_hov = br_rect.contains(mouse_x, mouse_y);
            if (ws.branch_picker_open) {
                self.fillRect(br_rect, config.theme.hairline_strong);
                self.drawBorder1px(br_rect, config.theme.branch_gold);
            } else if (br_hov) {
                self.fillRect(br_rect, config.theme.hairline);
                self.drawBorder1px(br_rect, config.theme.hairline_strong);
            }
            self.drawTextTruncated(
                br_str,
                br_rect.x + 6 * s,
                ty,
                br_rect.w - 10 * s,
                xs_px,
                ws.branch_picker_open or br_hov,
                config.theme.branch_gold,
            );
            self.branch_btn_rect = br_rect;
            self.pushHit(br_rect, .status_branch_btn, 0, 0);
            cx += bw + 10 * s;
        }

        // A newer release: offer it, then show its download and its installation. It comes before the
        // other chips, so a narrow window cuts those and not this one.
        const update_max_w = bar.x + bar.w - 10 * s - cx;
        if (self.update_label_len > 0 and update_max_w > 40 * s) {
            const us = self.update_label_buf[0..self.update_label_len];
            const uw = @min(update_max_w, self.atlas.measureTextWidth(us, xs_px, true) + 12 * s);
            const ur = Rect{ .x = cx, .y = bar.y + 4 * s, .w = uw, .h = bar.h - 8 * s };
            const u_hov = self.update_clickable and ur.contains(mouse_x, mouse_y);
            self.drawRoundedRect(ur, 2 * s, if (u_hov) config.theme.status_done_fg else config.theme.status_done_bg);
            self.drawTextTruncated(us, ur.x + 6 * s, ty, uw - 10 * s, xs_px, true, if (u_hov) config.theme.app_bg else config.theme.status_done_fg);
            if (self.update_clickable) self.pushHit(ur, .status_update_btn, 0, 0);
            cx += uw + 10 * s;
        }

        // Python .venv indicator & 1-click activator chip
        const venv_info = &ws.commands.cached_venv;
        const venv_dir_matches = ws.commands.cached_dir_len > 0 and git_info.pathsEqual(ws.commands.cached_dir[0..ws.commands.cached_dir_len], cwd_buf[0..cwd_len]);
        if (active_venv_len > 0) {
            self.fillRect(.{ .x = cx - 5 * s, .y = bar.y + 5 * s, .w = 1, .h = bar.h - 10 * s }, config.theme.hairline);
            var vb: [64]u8 = undefined;
            const vs = std.fmt.bufPrint(&vb, "venv:{s}", .{active_venv_buf[0..active_venv_len]}) catch "venv";
            const vw = self.atlas.measureTextWidth(vs, xs_px, true) + 10 * s;
            const vr = Rect{ .x = cx, .y = bar.y + 4 * s, .w = vw, .h = bar.h - 8 * s };
            self.drawRoundedRect(vr, 2 * s, config.theme.status_done_bg);
            self.drawTextCentered(vs, vr, xs_px, true, config.theme.status_done_fg);
            cx += vw + 10 * s;
        } else if (venv_dir_matches and venv_info.found) {
            self.fillRect(.{ .x = cx - 5 * s, .y = bar.y + 5 * s, .w = 1, .h = bar.h - 10 * s }, config.theme.hairline);
            var vb: [64]u8 = undefined;
            const vs = std.fmt.bufPrint(&vb, "+ {s}", .{venv_info.nameSlice()}) catch "+ .venv";
            const vw = self.atlas.measureTextWidth(vs, xs_px, true) + 10 * s;
            const vr = Rect{ .x = cx, .y = bar.y + 4 * s, .w = vw, .h = bar.h - 8 * s };
            const v_hov = vr.contains(mouse_x, mouse_y);
            self.drawRoundedRect(vr, 2 * s, if (v_hov) config.theme.hairline_strong else config.theme.hairline);
            self.drawTextCentered(vs, vr, xs_px, true, if (v_hov) config.theme.text_primary else config.theme.text_secondary);
            self.pushHit(vr, .status_venv_btn, 0, 0);
            cx += vw + 10 * s;
        }

        // 1-click Relaunch saved command chip (shown after restarting Zarp until user runs a command)
        if (!has_run_in_session and relaunch_len > 0) {
            self.fillRect(.{ .x = cx - 5 * s, .y = bar.y + 5 * s, .w = 1, .h = bar.h - 10 * s }, config.theme.hairline);
            var rb: [80]u8 = undefined;
            const preview = sanitize.truncateUtf8(relaunch_buf[0..relaunch_len], 28);
            const rs = std.fmt.bufPrint(&rb, "> {s}", .{preview}) catch "> run";
            const rw = @min(190 * s, self.atlas.measureTextWidth(rs, xs_px, true) + 12 * s);
            const rr = Rect{ .x = cx, .y = bar.y + 4 * s, .w = rw, .h = bar.h - 8 * s };
            const r_hov = rr.contains(mouse_x, mouse_y);
            self.drawRoundedRect(rr, 2 * s, if (r_hov) config.theme.pane_focus_bar else config.theme.pick_bg);
            self.drawTextTruncated(rs, rr.x + 6 * s, ty, rw - 10 * s, xs_px, true, if (r_hov) config.theme.app_bg else config.theme.text_primary);
            self.pushHit(rr, .status_relaunch_btn, 0, 0);
            cx += rw + 10 * s;
        }

        // Exit status (subtle flat text, no pill clutter)
        if (exit_code) |code| {
            self.fillRect(.{ .x = cx - 5 * s, .y = bar.y + 5 * s, .w = 1, .h = bar.h - 10 * s }, config.theme.hairline);
            var st_buf: [48]u8 = undefined;
            const st_str = if (duration_ms >= 1000)
                std.fmt.bufPrint(&st_buf, "{s} {d} ({d:.1}s)", .{ if (code == 0) "ok" else "err", code, @as(f64, @floatFromInt(duration_ms)) / 1000.0 }) catch "ok"
            else
                std.fmt.bufPrint(&st_buf, "{s} {d}", .{ if (code == 0) "ok" else "err", code }) catch "ok";
            const sw = self.atlas.measureTextWidth(st_str, xs_px, true) + 4 * s;
            self.drawTextTruncated(st_str, cx, ty, sw, xs_px, true, if (code == 0) config.theme.status_done_fg else config.theme.status_err_fg);
            cx += sw + 10 * s;
        }

        // Right side: crisp linear telemetry & shortcuts
        var info_buf: [128]u8 = undefined;
        const tab_word = if (ws.tabs.items.len == 1) "tab" else "tabs";
        const info_str = if (tab.panes.items.len > 1)
            std.fmt.bufPrint(&info_buf, "{d} {s}  |  pane {d}/{d}  |  Ctrl+P cmds  |  Ctrl+R hist", .{ ws.tabs.items.len, tab_word, tab.active_pane_idx + 1, tab.panes.items.len }) catch ""
        else
            std.fmt.bufPrint(&info_buf, "{d} {s}  |  Ctrl+P cmds  |  Ctrl+R hist  |  Ctrl+Space split", .{ ws.tabs.items.len, tab_word }) catch "";

        // Theme chip at the right edge: a swatch of the accent and the theme's name. A click
        // switches to the next theme, like Ctrl+Shift+Y.
        var right_x = bar.x + bar.w - 10 * s;
        {
            const label = config.theme_id.label();
            const sw_d = 7 * s;
            const tw = self.atlas.measureTextWidth(label, xs_px, true) + sw_d + 16 * s;
            const tr = Rect{ .x = right_x - tw, .y = bar.y + 4 * s, .w = tw, .h = bar.h - 8 * s };
            if (tr.x > cx + 8 * s) {
                const t_hov = tr.contains(mouse_x, mouse_y);
                self.drawRoundedRect(tr, 2 * s, if (t_hov) config.theme.hairline_strong else config.theme.hairline);
                self.drawDot(tr.x + 6 * s + sw_d * 0.5, tr.y + tr.h * 0.5, sw_d, config.theme.pane_focus_bar);
                const lr = Rect{ .x = tr.x + sw_d + 6 * s, .y = tr.y, .w = tw - sw_d - 6 * s, .h = tr.h };
                self.drawTextCentered(label, lr, xs_px, true, if (t_hov) config.theme.text_primary else config.theme.text_secondary);
                self.pushHit(tr, .status_theme_btn, 0, 0);
                right_x = tr.x - 10 * s;
            }
        }

        const info_w = self.atlas.measureTextWidth(info_str, xs_px, false);
        const info_x = right_x - info_w;
        if (info_x > cx + 8 * s) {
            self.drawTextTruncated(info_str, info_x, ty, info_w + 16 * s, xs_px, false, config.theme.text_muted);
        }
    }

    // ---- Kitty Graphics Protocol + Seamless Block Elements ----

    fn ensureKittyTexture(
        self: *Renderer,
        active: *session_mod.Session,
        p: ghostty_vt.RenderState.ImagePlacement,
        now_ms: i64,
    ) void {
        const cache_key = (active.id << 32) | @as(u64, p.image_id);
        if (self.kitty_textures.getPtr(cache_key)) |existing| {
            existing.last_used_ms = now_ms;
            if (existing.generation == p.image_generation) return;
        }

        const img = active.terminal.screens.active.kitty_images.imageById(p.image_id) orelse return;
        const pixels = switch (img.data) {
            .complete => |slice| slice,
            .pending => return,
        };
        if (img.width == 0 or img.height == 0 or pixels.len == 0) return;

        const w: c_int = @intCast(img.width);
        const h: c_int = @intCast(img.height);
        const pixel_count: usize = @as(usize, img.width) * @as(usize, img.height);

        const rgba_slice: []const u8 = switch (img.format) {
            .rgba => blk: {
                if (pixels.len < pixel_count * 4) return;
                break :blk pixels[0 .. pixel_count * 4];
            },
            .rgb => blk: {
                if (pixels.len < pixel_count * 3) return;
                self.kitty_rgba_scratch.resize(self.gpa, pixel_count * 4) catch return;
                var i: usize = 0;
                while (i < pixel_count) : (i += 1) {
                    self.kitty_rgba_scratch.items[i * 4 + 0] = pixels[i * 3 + 0];
                    self.kitty_rgba_scratch.items[i * 4 + 1] = pixels[i * 3 + 1];
                    self.kitty_rgba_scratch.items[i * 4 + 2] = pixels[i * 3 + 2];
                    self.kitty_rgba_scratch.items[i * 4 + 3] = 255;
                }
                break :blk self.kitty_rgba_scratch.items;
            },
            .gray => blk: {
                if (pixels.len < pixel_count) return;
                self.kitty_rgba_scratch.resize(self.gpa, pixel_count * 4) catch return;
                var i: usize = 0;
                while (i < pixel_count) : (i += 1) {
                    const v = pixels[i];
                    self.kitty_rgba_scratch.items[i * 4 + 0] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 1] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 2] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 3] = 255;
                }
                break :blk self.kitty_rgba_scratch.items;
            },
            .gray_alpha => blk: {
                if (pixels.len < pixel_count * 2) return;
                self.kitty_rgba_scratch.resize(self.gpa, pixel_count * 4) catch return;
                var i: usize = 0;
                while (i < pixel_count) : (i += 1) {
                    const v = pixels[i * 2 + 0];
                    const a = pixels[i * 2 + 1];
                    self.kitty_rgba_scratch.items[i * 4 + 0] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 1] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 2] = v;
                    self.kitty_rgba_scratch.items[i * 4 + 3] = a;
                }
                break :blk self.kitty_rgba_scratch.items;
            },
            else => return,
        };

        const tex = sdl.SDL_CreateTexture(self.sdl_renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STATIC, w, h) orelse return;
        _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
        _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
        _ = sdl.SDL_UpdateTexture(tex, null, rgba_slice.ptr, w * 4);

        if (self.kitty_textures.fetchPut(self.gpa, cache_key, .{
            .texture = tex,
            .generation = p.image_generation,
            .width = img.width,
            .height = img.height,
            .last_used_ms = now_ms,
        })) |old_opt| {
            if (old_opt) |old| sdl.SDL_DestroyTexture(old.value.texture);
        } else |_| {
            sdl.SDL_DestroyTexture(tex);
        }
    }

    /// Frees the textures of closed sessions, and those that no pane shows any more: the program
    /// deleted the picture, it scrolled out of the history, or its tab is hidden. A picture that
    /// comes back is loaded again from the terminal, which keeps the pixels.
    fn sweepKittyTextures(self: *Renderer, ws: *workspace_mod.Workspace, now_ms: i64) void {
        // One large picture must not keep its conversion buffer for good.
        if (self.kitty_rgba_scratch.capacity > 4 * 1024 * 1024) self.kitty_rgba_scratch.clearAndFree(self.gpa);
        if (self.kitty_textures.count() == 0 or @abs(now_ms - self.kitty_last_sweep_ms) < 1000) return;
        self.kitty_last_sweep_ms = now_ms;

        while (true) {
            var it = self.kitty_textures.iterator();
            const stale = while (it.next()) |entry| {
                const idle = now_ms - entry.value_ptr.last_used_ms > kitty_idle_ms;
                if (idle or !sessionExists(ws, entry.key_ptr.* >> 32)) break entry.key_ptr.*;
            } else break;
            // Removing an entry ends the iterator, so look again from the start.
            if (self.kitty_textures.fetchRemove(stale)) |old| sdl.SDL_DestroyTexture(old.value.texture);
        }
    }

    fn sessionExists(ws: *workspace_mod.Workspace, id: u64) bool {
        for (ws.tabs.items) |tab| {
            for (tab.panes.items) |p| if (p.id == id) return true;
        }
        return false;
    }

    fn drawKittyLayer(
        self: *Renderer,
        session_id: u64,
        pl: PaneLayout,
        m: LayoutMetrics,
        layer: ghostty_vt.RenderState.ImageLayer,
    ) void {
        for (self.kitty_placements.items) |p| {
            if (p.layer != layer) continue;
            const cache_key = (session_id << 32) | @as(u64, p.image_id);
            const cached = self.kitty_textures.get(cache_key) orelse continue;

            const src = sdl.SDL_FRect{
                .x = @floatFromInt(p.source_x),
                .y = @floatFromInt(p.source_y),
                .w = @floatFromInt(p.source_width),
                .h = @floatFromInt(p.source_height),
            };
            const dst = sdl.SDL_FRect{
                .x = pl.grid_rect.x + @as(f32, @floatFromInt(p.x)) * m.cell_w + @as(f32, @floatFromInt(p.offset_x)),
                .y = pl.grid_rect.y + @as(f32, @floatFromInt(p.y)) * m.cell_h + @as(f32, @floatFromInt(p.offset_y)),
                .w = @floatFromInt(p.width),
                .h = @floatFromInt(p.height),
            };
            _ = sdl.SDL_RenderTexture(self.sdl_renderer, cached.texture, &src, &dst);
        }
    }

    fn drawBlockElement(self: *Renderer, cp: u21, x: f32, y: f32, w: f32, h: f32, col: config.RGBA) bool {
        const hw = w * 0.5;
        const hh = h * 0.5;
        const cw = w + 0.5;
        const ch = h + 0.5;
        switch (cp) {
            0x2580 => self.fillRect(.{ .x = x, .y = y, .w = cw, .h = hh + 0.5 }, col),
            0x2581...0x2587 => {
                const frac = @as(f32, @floatFromInt(cp - 0x2580)) / 8.0;
                const bh = h * frac;
                self.fillRect(.{ .x = x, .y = y + h - bh, .w = cw, .h = bh + 0.5 }, col);
            },
            0x2588 => self.fillRect(.{ .x = x, .y = y, .w = cw, .h = ch }, col),
            0x2589...0x258F => {
                const frac = @as(f32, @floatFromInt(0x2590 - cp)) / 8.0;
                self.fillRect(.{ .x = x, .y = y, .w = w * frac + 0.5, .h = ch }, col);
            },
            0x2590 => self.fillRect(.{ .x = x + hw, .y = y, .w = hw + 0.5, .h = ch }, col),
            0x2594 => self.fillRect(.{ .x = x, .y = y, .w = cw, .h = h * 0.125 + 0.5 }, col),
            0x2595 => self.fillRect(.{ .x = x + w * 0.875, .y = y, .w = w * 0.125 + 0.5, .h = ch }, col),
            0x2596 => self.fillRect(.{ .x = x, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col),
            0x2597 => self.fillRect(.{ .x = x + hw, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col),
            0x2598 => self.fillRect(.{ .x = x, .y = y, .w = hw + 0.5, .h = hh + 0.5 }, col),
            0x2599 => {
                self.fillRect(.{ .x = x, .y = y, .w = hw + 0.5, .h = ch }, col);
                self.fillRect(.{ .x = x + hw, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            0x259A => {
                self.fillRect(.{ .x = x, .y = y, .w = hw + 0.5, .h = hh + 0.5 }, col);
                self.fillRect(.{ .x = x + hw, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            0x259B => {
                self.fillRect(.{ .x = x, .y = y, .w = cw, .h = hh + 0.5 }, col);
                self.fillRect(.{ .x = x, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            0x259C => {
                self.fillRect(.{ .x = x, .y = y, .w = cw, .h = hh + 0.5 }, col);
                self.fillRect(.{ .x = x + hw, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            0x259D => self.fillRect(.{ .x = x + hw, .y = y, .w = hw + 0.5, .h = hh + 0.5 }, col),
            0x259E => {
                self.fillRect(.{ .x = x + hw, .y = y, .w = hw + 0.5, .h = hh + 0.5 }, col);
                self.fillRect(.{ .x = x, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            0x259F => {
                self.fillRect(.{ .x = x + hw, .y = y, .w = hw + 0.5, .h = ch }, col);
                self.fillRect(.{ .x = x, .y = y + hh, .w = hw + 0.5, .h = hh + 0.5 }, col);
            },
            else => return false,
        }
        return true;
    }

    // ---- Low-level GPU Primitives ----

    fn pushHit(self: *Renderer, rect: Rect, kind: HitKind, id: u64, extra: u32) void {
        self.hits.append(self.gpa, .{ .rect = rect, .kind = kind, .id = id, .extra = extra }) catch {};
    }

    /// Registers a hit region strictly clipped to `clip` so scrolled-out sidebar rows never hijack clicks!
    fn pushClippedHit(self: *Renderer, rect: Rect, clip: Rect, kind: HitKind, id: u64, extra: u32) void {
        const x0 = @max(rect.x, clip.x);
        const y0 = @max(rect.y, clip.y);
        const x1 = @min(rect.x + rect.w, clip.x + clip.w);
        const y1 = @min(rect.y + rect.h, clip.y + clip.h);
        if (x1 <= x0 or y1 <= y0) return;
        self.hits.append(self.gpa, .{
            .rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 },
            .kind = kind,
            .id = id,
            .extra = extra,
        }) catch {};
    }

    fn setDrawColor(self: *Renderer, col: config.RGBA) void {
        _ = sdl.SDL_SetRenderDrawColor(self.sdl_renderer, col.r, col.g, col.b, col.a);
    }

    fn fillRect(self: *Renderer, r: Rect, col: config.RGBA) void {
        _ = sdl.SDL_SetRenderDrawBlendMode(self.sdl_renderer, sdl.SDL_BLENDMODE_BLEND);
        self.setDrawColor(col);
        const f = r.toSDL();
        _ = sdl.SDL_RenderFillRect(self.sdl_renderer, &f);
    }

    fn drawBorder1px(self: *Renderer, r: Rect, col: config.RGBA) void {
        self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, col);
        self.fillRect(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, col);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, col);
        self.fillRect(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, col);
    }

    fn drawRoundedRect(self: *Renderer, r: Rect, radius: f32, col: config.RGBA) void {
        _ = sdl.SDL_SetTextureColorMod(self.rounded_tex, col.r, col.g, col.b);
        _ = sdl.SDL_SetTextureAlphaMod(self.rounded_tex, col.a);
        const clamped = @min(radius, @min(r.w, r.h) * 0.5);
        const scale = clamped / 16.0;
        const f = r.toSDL();
        _ = sdl.SDL_RenderTexture9Grid(self.sdl_renderer, self.rounded_tex, null, 16.0, 16.0, 16.0, 16.0, scale, &f);
    }

    /// Takes ownership of `tex`.
    pub fn setImagePreview(self: *Renderer, tex: *sdl.SDL_Texture, w: f32, h: f32) void {
        self.clearImagePreview();
        self.img_preview_tex = tex;
        self.img_preview_w = w;
        self.img_preview_h = h;
    }

    pub fn clearImagePreview(self: *Renderer) void {
        if (self.img_preview_tex) |tex| sdl.SDL_DestroyTexture(tex);
        self.img_preview_tex = null;
    }

    /// The picture in a card above the pointer and to its right; under it or to its left where
    /// the window has no room. Never over the pointer, never enlarged.
    fn renderImagePreview(self: *Renderer, m: LayoutMetrics, mouse_x: f32, mouse_y: f32) void {
        const tex = self.img_preview_tex orelse return;
        const s = m.dpi_scale;
        const pad = 6.0 * s;
        const gap = 18.0 * s;
        const size = image_preview.fitSize(self.img_preview_w, self.img_preview_h, 800.0 * s, m.fb_w * 0.7 - pad * 2, m.fb_h * 0.7 - pad * 2);
        if (size.w < 1 or size.h < 1) return;
        const outer_w = size.w + pad * 2;
        const outer_h = size.h + pad * 2;
        var x = mouse_x + gap;
        var y = mouse_y - gap - outer_h;
        if (y < 0) y = mouse_y + gap;
        if (x + outer_w > m.fb_w) x = mouse_x - gap - outer_w;
        x = std.math.clamp(x, 0, @max(0, m.fb_w - outer_w));
        y = std.math.clamp(y, 0, @max(0, m.fb_h - outer_h));

        const card = Rect{ .x = @round(x), .y = @round(y), .w = outer_w, .h = outer_h };
        self.drawRoundedRect(.{ .x = card.x + 2 * s, .y = card.y + 4 * s, .w = card.w, .h = card.h }, 8 * s, .{ .r = 0, .g = 0, .b = 0, .a = 120 });
        self.drawRoundedRect(.{ .x = card.x - 1, .y = card.y - 1, .w = card.w + 2, .h = card.h + 2 }, 8 * s, config.theme.popover_border);
        self.drawRoundedRect(card, 8 * s, config.theme.popover_bg.withAlpha(255));
        const dst = sdl.SDL_FRect{ .x = card.x + pad, .y = card.y + pad, .w = size.w, .h = size.h };
        _ = sdl.SDL_RenderTexture(self.sdl_renderer, tex, null, &dst);
    }

    fn statusColor(status: session_mod.TaskStatus) config.RGBA {
        return switch (status) {
            .done => config.theme.status_done_fg,
            .running => config.theme.status_run_fg,
            .waiting_input => config.theme.status_wait_fg,
            .exited, .idle => config.theme.text_muted,
        };
    }

    /// A round dot of diameter `d` centered on (`cx`, `cy`).
    fn drawDot(self: *Renderer, cx: f32, cy: f32, d: f32, col: config.RGBA) void {
        self.drawCircle(.{ .x = cx - d * 0.5, .y = cy - d * 0.5, .w = d, .h = d }, col);
    }

    /// A line with round ends, drawn as dots close together.
    fn drawStroke(self: *Renderer, x0: f32, y0: f32, x1: f32, y1: f32, thickness: f32, col: config.RGBA) void {
        const len = @sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
        const steps: usize = @intFromFloat(@max(1.0, @ceil(len / @max(0.25, thickness * 0.3))));
        for (0..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            self.drawDot(x0 + (x1 - x0) * t, y0 + (y1 - y0) * t, thickness, col);
        }
    }

    /// The state of a tab, on the lower right corner of its icon. Each state has its own shape,
    /// so it reads without the color: a turning ring while it works, a check mark when it is
    /// done, an exclamation mark that pulses when it waits for the user.
    fn drawStatusBadge(self: *Renderer, icon: Rect, status: session_mod.TaskStatus, row_bg: config.RGBA, s: f32, now_ms: i64) void {
        if (status == .idle or status == .exited) return;
        const d = 12.0 * s;
        const cx = icon.x + icon.w - 1.5 * s;
        const cy = icon.y + icon.h - 1.5 * s;
        // A ring in the color of the row parts the badge from the icon under it.
        self.drawDot(cx, cy, d + 3.0 * s, row_bg.withAlpha(255));

        switch (status) {
            .running => {
                self.drawDot(cx, cy, d, config.theme.status_run_bg);
                const dots = 8;
                const head: usize = @intCast(@mod(@divTrunc(now_ms, status_anim_ms), dots));
                for (0..dots) |i| {
                    const angle = @as(f32, @floatFromInt(i)) * (2.0 * std.math.pi / @as(f32, dots)) - std.math.pi * 0.5;
                    // The dot at the head is the brightest; the ones behind it fade.
                    const behind = (head + dots - i) % dots;
                    const alpha: u8 = @intCast(255 - behind * 30);
                    self.drawDot(cx + @cos(angle) * d * 0.31, cy + @sin(angle) * d * 0.31, 2.3 * s, config.theme.status_run_fg.withAlpha(alpha));
                }
            },
            .done => {
                self.drawDot(cx, cy, d, config.theme.status_done_fg);
                const ink = config.theme.status_done_bg;
                self.drawStroke(cx - 2.9 * s, cy + 0.2 * s, cx - 0.9 * s, cy + 2.2 * s, 1.7 * s, ink);
                self.drawStroke(cx - 0.9 * s, cy + 2.2 * s, cx + 2.9 * s, cy - 2.1 * s, 1.7 * s, ink);
            },
            .waiting_input => {
                // A halo that grows and fades draws the eye: this state needs the user.
                const phase = @as(f32, @floatFromInt(@mod(now_ms, 1400))) / 1400.0;
                const halo_alpha: u8 = @intFromFloat(150.0 * (1.0 - phase));
                self.drawDot(cx, cy, d + 6.0 * s * phase, config.theme.status_wait_fg.withAlpha(halo_alpha));
                self.drawDot(cx, cy, d, config.theme.status_wait_fg);
                const ink = config.theme.status_wait_bg;
                self.drawStroke(cx, cy - 3.0 * s, cx, cy + 0.4 * s, 1.9 * s, ink);
                self.drawDot(cx, cy + 3.1 * s, 2.0 * s, ink);
            },
            .idle, .exited => {},
        }
    }

    fn drawCircle(self: *Renderer, r: Rect, col: config.RGBA) void {
        _ = sdl.SDL_SetTextureColorMod(self.circle_tex, col.r, col.g, col.b);
        _ = sdl.SDL_SetTextureAlphaMod(self.circle_tex, col.a);
        const f = r.toSDL();
        _ = sdl.SDL_RenderTexture(self.sdl_renderer, self.circle_tex, null, &f);
    }

    fn pushGlyphQuad(
        self: *Renderer,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        tu0: f32,
        tv0: f32,
        tu1: f32,
        tv1: f32,
        col: config.RGBA,
    ) void {
        const base: c_int = @intCast(self.glyph_verts.items.len);
        const fc = sdl.SDL_FColor{
            .r = @as(f32, @floatFromInt(col.r)) / 255.0,
            .g = @as(f32, @floatFromInt(col.g)) / 255.0,
            .b = @as(f32, @floatFromInt(col.b)) / 255.0,
            .a = @as(f32, @floatFromInt(col.a)) / 255.0,
        };
        self.glyph_verts.appendSlice(self.gpa, &.{
            .{ .position = .{ .x = x, .y = y }, .color = fc, .tex_coord = .{ .x = tu0, .y = tv0 } },
            .{ .position = .{ .x = x + w, .y = y }, .color = fc, .tex_coord = .{ .x = tu1, .y = tv0 } },
            .{ .position = .{ .x = x + w, .y = y + h }, .color = fc, .tex_coord = .{ .x = tu1, .y = tv1 } },
            .{ .position = .{ .x = x, .y = y + h }, .color = fc, .tex_coord = .{ .x = tu0, .y = tv1 } },
        }) catch return;
        self.glyph_indices.appendSlice(self.gpa, &.{
            base, base + 1, base + 2,
            base, base + 2, base + 3,
        }) catch {};
    }

    /// Adds a glyph with its pen at `x`. A color picture keeps its colors and only takes the alpha.
    fn pushGlyph(self: *Renderer, g: font_mod.Glyph, x: f32, baseline: f32, col: config.RGBA) void {
        if (!g.has_pixels) return;
        const tint = if (g.color) config.RGBA{ .r = 255, .g = 255, .b = 255, .a = col.a } else col;
        self.pushGlyphQuad(@round(x + g.bearing_x), @round(baseline - g.bearing_y), g.w, g.h, g.tu0, g.tv0, g.tu1, g.tv1, tint);
    }

    fn pushShape(self: *Renderer, shape: font_mod.Shape, x: f32, baseline: f32, px_size: u16, bold: bool, col: config.RGBA) void {
        if (shape.base) |g| self.pushGlyph(g, x, baseline, col);
        for (shape.marks) |cp| {
            if (text_mod.isInvisible(cp)) continue;
            const g = self.atlas.getGlyph(cp, px_size, bold) orelse continue;
            if (text_mod.isRegionalIndicator(cp)) {
                self.pushGlyph(g, x + shape.advance * 0.5, baseline, col);
            } else if (!g.missing) {
                // A font draws an accent left of the pen, which stands after the letter. A mark from
                // a system font comes centered in a cell of its own.
                self.pushGlyph(g, if (g.advance < 1.0) x + shape.advance else x, baseline, col);
            }
        }
    }

    /// Adds a filled rectangle to the glyph batch: it samples the white corner of the atlas.
    fn pushSolid(self: *Renderer, r: Rect, col: config.RGBA) void {
        const uv = 1.0 / @as(f32, @floatFromInt(self.atlas.size));
        self.pushGlyphQuad(r.x, r.y, r.w, r.h, uv, uv, uv, uv, col);
    }

    fn pushUnderline(
        self: *Renderer,
        kind: @FieldType(@FieldType(ghostty_vt.Style, "flags"), "underline"),
        x: f32,
        baseline: f32,
        cell_bottom: f32,
        cells: u8,
        m: LayoutMetrics,
        col: config.RGBA,
    ) void {
        const line = @max(1.0, @round(m.dpi_scale));
        const y = @round(@min(baseline + 2.0 * m.dpi_scale, cell_bottom - line));
        const w = m.cell_w * @as(f32, @floatFromInt(cells));
        const sprite: font_mod.SpriteKind = switch (kind) {
            .none => return,
            .single => return self.pushSolid(.{ .x = x, .y = y, .w = w, .h = line }, col),
            .double => {
                const top = @min(y, @round(cell_bottom - line * 3.0));
                self.pushSolid(.{ .x = x, .y = top, .w = w, .h = line }, col);
                self.pushSolid(.{ .x = x, .y = top + line * 2.0, .w = w, .h = line }, col);
                return;
            },
            .curly => .curly,
            .dotted => .dotted,
            .dashed => .dashed,
        };
        // The wave takes what is left of the cell, as long as it still looks like a line.
        const h = if (sprite == .curly) @round(std.math.clamp(cell_bottom - baseline - line, line * 3.0, line * 4.0)) else line;
        const top = if (sprite == .curly) @round(@min(baseline + line, cell_bottom - h)) else y;
        for (0..cells) |i| {
            const g = self.atlas.getSprite(sprite, @intFromFloat(@round(m.cell_w)), @intFromFloat(h), @intFromFloat(line)) orelse return;
            self.pushGlyphQuad(@round(x + m.cell_w * @as(f32, @floatFromInt(i))), top, g.w, g.h, g.tu0, g.tv0, g.tu1, g.tv1, col);
        }
    }

    fn flushGlyphBatch(self: *Renderer) void {
        if (self.glyph_indices.items.len == 0) return;
        _ = sdl.SDL_RenderGeometry(
            self.sdl_renderer,
            self.atlas.texture,
            self.glyph_verts.items.ptr,
            @intCast(self.glyph_verts.items.len),
            self.glyph_indices.items.ptr,
            @intCast(self.glyph_indices.items.len),
        );
        self.glyph_verts.clearRetainingCapacity();
        self.glyph_indices.clearRetainingCapacity();
    }

    /// Draws the inline rename/tag text field with selection and caret. Scrolls the text
    /// horizontally so the caret stays visible when the name is wider than the field.
    fn drawEditField(
        self: *Renderer,
        ws: *workspace_mod.Workspace,
        prefix: []const u8,
        x: f32,
        y: f32,
        max_w: f32,
        px_size: u16,
        bold: bool,
        col: config.RGBA,
        s: f32,
    ) void {
        const buf = ws.edit_buf[0..ws.edit_len];
        ws.edit_line.clamp(buf.len);
        const st = ws.edit_line;
        const prefix_w = if (prefix.len > 0) self.atlas.measureTextWidth(prefix, px_size, bold) else 0;
        const origin = x + prefix_w;
        const avail = @max(8.0, max_w - prefix_w - 2 * s);

        var start = @min(self.edit_view_start, st.cursor);
        while (start < st.cursor and self.atlas.measureTextWidth(buf[start..st.cursor], px_size, bold) > avail) {
            start = line_edit.nextChar(buf, start);
        }
        while (start > 0 and self.atlas.measureTextWidth(buf[line_edit.prevChar(buf, start)..], px_size, bold) <= avail) {
            start = line_edit.prevChar(buf, start);
        }
        self.edit_view_start = start;
        self.edit_text_origin_x = origin;
        self.edit_px = px_size;
        self.edit_bold = bold;

        const m = self.atlas.measureMetrics(px_size);
        const line_h = m.ascender + m.descender + 2 * s;
        if (st.hasSelection() and st.selEnd() > start) {
            const a = @max(st.selStart(), start);
            const sx = origin + self.atlas.measureTextWidth(buf[start..a], px_size, bold);
            const ex = @min(origin + avail, origin + self.atlas.measureTextWidth(buf[start..st.selEnd()], px_size, bold));
            if (ex > sx) self.fillRect(.{ .x = sx, .y = y - 1 * s, .w = ex - sx, .h = line_h }, config.theme.selection_bg);
        }
        if (prefix.len > 0) self.drawTextTruncated(prefix, x, y, prefix_w + 1, px_size, bold, col);
        self.drawTextTruncated(buf[start..], origin, y, avail, px_size, bold, col);
        const cx = origin + self.atlas.measureTextWidth(buf[start..st.cursor], px_size, bold);
        self.fillRect(.{ .x = @round(cx), .y = y - 1 * s, .w = @max(1.0, @round(1.5 * s)), .h = line_h }, config.theme.cursor_bg);
    }

    /// Byte offset in the edit buffer nearest to screen x (used for click-to-place caret).
    pub fn editCaretFromX(self: *Renderer, ws: *workspace_mod.Workspace, x: f32) usize {
        const buf = ws.edit_buf[0..ws.edit_len];
        var i = @min(self.edit_view_start, buf.len);
        var pen = self.edit_text_origin_x;
        if (x <= pen) return i;
        while (i < buf.len) {
            const next = line_edit.nextChar(buf, i);
            const w = self.atlas.measureTextWidth(buf[i..next], self.edit_px, self.edit_bold);
            if (x < pen + w * 0.5) return i;
            pen += w;
            i = next;
        }
        return buf.len;
    }

    fn drawTextTruncated(
        self: *Renderer,
        text: []const u8,
        x: f32,
        y: f32,
        max_w: f32,
        px_size: u16,
        bold: bool,
        col: config.RGBA,
    ) void {
        if (text.len == 0 or max_w <= 4) return;
        const m = self.atlas.measureMetrics(px_size);
        const baseline = y + m.ascender;
        const total_w = self.atlas.measureTextWidth(text, px_size, bold);
        const needs_ellipsis = total_w > max_w + 0.5;
        const ellipsis_w = if (needs_ellipsis) self.atlas.measureTextWidth("...", px_size, bold) else 0.0;

        self.glyph_verts.clearRetainingCapacity();
        self.glyph_indices.clearRetainingCapacity();

        var pen_x = x;
        const limit = x + max_w + 0.5;
        var i: usize = 0;
        while (i < text.len) {
            const cluster = text_mod.nextCluster(text, i);
            const shape = self.atlas.shape(cluster.codepoints(), px_size, bold, cluster.cells);

            if (needs_ellipsis and cluster.end < text.len and pen_x + shape.advance + ellipsis_w > limit) {
                for ("...") |dot| {
                    if (self.atlas.getGlyph(dot, px_size, bold)) |dg| {
                        self.pushGlyph(dg, pen_x, baseline, col);
                        pen_x += dg.advance;
                    }
                }
                break;
            }
            if (pen_x + shape.advance > limit) break;

            self.pushShape(shape, pen_x, baseline, px_size, bold, col);
            pen_x += shape.advance;
            i = cluster.end;
        }
        self.flushGlyphBatch();
    }

    fn drawPathTruncated(
        self: *Renderer,
        path: []const u8,
        x: f32,
        y: f32,
        max_w: f32,
        px_size: u16,
        col: config.RGBA,
    ) void {
        // What is left of the path from `start` on
        var rest_w = self.atlas.measureTextWidth(path, px_size, false);
        if (rest_w <= max_w) {
            self.drawTextTruncated(path, x, y, max_w, px_size, false, col);
            return;
        }
        const prefix = "...";
        const prefix_w = self.atlas.measureTextWidth(prefix, px_size, false);
        const budget = max_w - prefix_w;
        if (budget <= 12) {
            self.drawTextTruncated(path, x, y, max_w, px_size, false, col);
            return;
        }
        var start: usize = 0;
        while (start < path.len and rest_w > budget) {
            const cluster = text_mod.nextCluster(path, start);
            rest_w -= self.atlas.shape(cluster.codepoints(), px_size, false, cluster.cells).advance;
            start = cluster.end;
        }
        var buf: [520]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "...{s}", .{path[start..]}) catch path;
        self.drawTextTruncated(formatted, x, y, max_w + 8, px_size, false, col);
    }

    fn drawTextCentered(
        self: *Renderer,
        text: []const u8,
        r: Rect,
        px_size: u16,
        bold: bool,
        col: config.RGBA,
    ) void {
        const tw = self.atlas.measureTextWidth(text, px_size, bold);
        const m = self.atlas.measureMetrics(px_size);
        const tx = r.x + (r.w - tw) * 0.5;
        const ty = r.y + (r.h - (m.ascender + m.descender)) * 0.5 - 1.0;
        self.drawTextTruncated(text, tx, ty, r.w, px_size, bold, col);
    }
};

/// `v` between `lo` and `hi`. In a window too small for both, `lo` wins; std.math.clamp would stop
/// the program.
fn clampInside(v: f32, lo: f32, hi: f32) f32 {
    return @max(lo, @min(v, hi));
}

fn sameColor(a: config.RGBA, b: config.RGBA) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

fn rgbToRgba(rgb: ghostty_vt.color.RGB) config.RGBA {
    return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 };
}

fn resolveFg(style: ghostty_vt.Style, palette: *const ghostty_vt.color.Palette, def_fg: config.RGBA) config.RGBA {
    return switch (style.fg_color.value()) {
        .none => def_fg,
        .palette => |idx| blk: {
            const eff_idx: usize = if (style.flags.bold and idx < 8) idx + 8 else idx;
            break :blk rgbToRgba(palette[eff_idx]);
        },
        .rgb => |rgb| rgbToRgba(rgb),
    };
}

fn buildRoundedBoxTexture(sdl_renderer: *sdl.SDL_Renderer, comptime sz: usize, radius: f32, border_only: bool) !*sdl.SDL_Texture {
    var pixels: [sz * sz * 4]u8 = undefined;
    const half: f32 = @as(f32, @floatFromInt(sz)) * 0.5;
    const inner_half = half - radius - 1.0;

    var y: usize = 0;
    while (y < sz) : (y += 1) {
        var x: usize = 0;
        while (x < sz) : (x += 1) {
            const px = (@as(f32, @floatFromInt(x)) + 0.5) - half;
            const py = (@as(f32, @floatFromInt(y)) + 0.5) - half;
            const qx = @abs(px) - inner_half;
            const qy = @abs(py) - inner_half;
            const dist = @sqrt(@max(qx, 0.0) * @max(qx, 0.0) + @max(qy, 0.0) * @max(qy, 0.0)) + @min(@max(qx, qy), 0.0) - radius;

            const alpha_f: f32 = if (border_only)
                std.math.clamp(0.5 - (@abs(dist + 0.75) - 0.75), 0.0, 1.0)
            else
                std.math.clamp(0.5 - dist, 0.0, 1.0);

            const idx = (y * sz + x) * 4;
            pixels[idx + 0] = 255;
            pixels[idx + 1] = 255;
            pixels[idx + 2] = 255;
            pixels[idx + 3] = @intFromFloat(@round(alpha_f * 255.0));
        }
    }

    const tex = sdl.SDL_CreateTexture(sdl_renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STATIC, sz, sz) orelse return error.CreateTextureFailed;
    _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
    _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
    _ = sdl.SDL_UpdateTexture(tex, null, &pixels, sz * 4);
    return tex;
}

fn buildCircleTexture(sdl_renderer: *sdl.SDL_Renderer, comptime sz: usize) !*sdl.SDL_Texture {
    var pixels: [sz * sz * 4]u8 = undefined;
    const half: f32 = @as(f32, @floatFromInt(sz)) * 0.5;
    const rad: f32 = half - 1.5;

    var y: usize = 0;
    while (y < sz) : (y += 1) {
        var x: usize = 0;
        while (x < sz) : (x += 1) {
            const dx = (@as(f32, @floatFromInt(x)) + 0.5) - half;
            const dy = (@as(f32, @floatFromInt(y)) + 0.5) - half;
            const dist = @sqrt(dx * dx + dy * dy) - rad;
            const alpha_f = std.math.clamp(0.5 - dist, 0.0, 1.0);
            const idx = (y * sz + x) * 4;
            pixels[idx + 0] = 255;
            pixels[idx + 1] = 255;
            pixels[idx + 2] = 255;
            pixels[idx + 3] = @intFromFloat(@round(alpha_f * 255.0));
        }
    }

    const tex = sdl.SDL_CreateTexture(sdl_renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STATIC, sz, sz) orelse return error.CreateTextureFailed;
    _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
    _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
    _ = sdl.SDL_UpdateTexture(tex, null, &pixels, sz * 4);
    return tex;
}

fn loadEmbeddedPngTexture(sdl_renderer: *sdl.SDL_Renderer, png_bytes: []const u8) ?*sdl.SDL_Texture {
    const io_stream = sdl.SDL_IOFromConstMem(png_bytes.ptr, png_bytes.len) orelse return null;
    const surf = sdl.SDL_LoadPNG_IO(io_stream, true) orelse return null;
    defer sdl.SDL_DestroySurface(surf);
    const tex = sdl.SDL_CreateTextureFromSurface(sdl_renderer, surf) orelse return null;
    _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
    _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
    return tex;
}
