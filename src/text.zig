//! Reads UTF-8 text for the screen: codepoints, grapheme clusters, which clusters are emoji, and
//! accents that come as a separate codepoint. No SDL and no fonts here, so the tests can use it.

const std = @import("std");
const ghostty_vt = @import("ghostty-vt");

pub const replacement: u21 = 0xFFFD;

pub const Decoded = struct {
    cp: u21,
    /// Where the next codepoint starts.
    end: usize,
};

/// The codepoint at byte `i` of `text` (`i` must be in range). A cut or invalid sequence gives
/// U+FFFD and never a panic: titles and paths come from programs and from fixed-size buffers.
pub fn decode(text: []const u8, i: usize) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = replacement, .end = i + 1 };
    if (len == 1) return .{ .cp = text[i], .end = i + 1 };
    var end = i + 1;
    while (end < text.len and end < i + len and text[end] & 0xC0 == 0x80) end += 1;
    // std's decoder asserts that the slice has the whole sequence.
    if (end - i < len) return .{ .cp = replacement, .end = end };
    const cp = std.unicode.utf8Decode(text[i..end]) catch return .{ .cp = replacement, .end = end };
    return .{ .cp = cp, .end = end };
}

/// Longest cluster that is read whole. The longest emoji sequences have 10 codepoints.
pub const max_cluster = 16;

pub const Cluster = struct {
    buf: [max_cluster]u21,
    len: usize,
    /// Where the next cluster starts.
    end: usize,
    /// Terminal cells it takes: 1 or 2.
    cells: u8,

    pub fn codepoints(self: *const Cluster) []const u21 {
        return self.buf[0..self.len];
    }
};

/// The grapheme cluster at byte `i` of `text` (`i` must be in range): a letter with its accents,
/// or an emoji with its skin tone, flag half, joined emoji and so on.
pub fn nextCluster(text: []const u8, i: usize) Cluster {
    const first = decode(text, i);
    var out: Cluster = .{ .buf = undefined, .len = 1, .end = first.end, .cells = 1 };
    out.buf[0] = first.cp;
    // Nothing below U+0300 joins the character before it. This is nearly all text.
    if (first.end >= text.len or text[first.end] < 0xCC) {
        out.cells = cellsOf(first.cp);
        return out;
    }

    var ends: [max_cluster]usize = undefined;
    ends[0] = first.end;
    var n: usize = 1;
    while (n < max_cluster and ends[n - 1] < text.len and text[ends[n - 1]] >= 0x80) : (n += 1) {
        const d = decode(text, ends[n - 1]);
        out.buf[n] = d.cp;
        ends[n] = d.end;
    }
    const g = ghostty_vt.unicode.graphemeWidth(u21, out.buf[0..n]);
    out.len = @max(1, g.len);
    out.end = ends[out.len - 1];
    out.cells = if (g.width == 2) 2 else 1;
    return out;
}

fn cellsOf(cp: u21) u8 {
    if (cp < 0x1100) return 1;
    return if (ghostty_vt.unicode.codepointWidth(cp) == 2) 2 else 1;
}

// ---- Emoji ----

const text_selector: u21 = 0xFE0E;
const emoji_selector: u21 = 0xFE0F;
const keycap: u21 = 0x20E3;

/// The Emoji_Presentation property of Unicode 18: emoji that show in color when nothing else is
/// asked for. Symbols such as the check mark U+2714 are not here: they are text by default.
const emoji_presentation = [_][2]u21{
    .{ 0x231A, 0x231B },   .{ 0x23E9, 0x23EC },   .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },
    .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },
    .{ 0x2693, 0x2693 },   .{ 0x26A1, 0x26A1 },   .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },
    .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },   .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },   .{ 0x26FA, 0x26FA },   .{ 0x26FD, 0x26FD },
    .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },   .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },
    .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },   .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },
    .{ 0x2B55, 0x2B55 },   .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A }, .{ 0x1F1E6, 0x1F1FF }, .{ 0x1F201, 0x1F201 }, .{ 0x1F21A, 0x1F21A },
    .{ 0x1F22F, 0x1F22F }, .{ 0x1F232, 0x1F236 }, .{ 0x1F238, 0x1F23A }, .{ 0x1F250, 0x1F251 },
    .{ 0x1F300, 0x1F320 }, .{ 0x1F32D, 0x1F335 }, .{ 0x1F337, 0x1F37C }, .{ 0x1F37E, 0x1F393 },
    .{ 0x1F3A0, 0x1F3CA }, .{ 0x1F3CF, 0x1F3D3 }, .{ 0x1F3E0, 0x1F3F0 }, .{ 0x1F3F4, 0x1F3F4 },
    .{ 0x1F3F8, 0x1F43E }, .{ 0x1F440, 0x1F440 }, .{ 0x1F442, 0x1F4FC }, .{ 0x1F4FF, 0x1F53D },
    .{ 0x1F54B, 0x1F54E }, .{ 0x1F550, 0x1F567 }, .{ 0x1F57A, 0x1F57A }, .{ 0x1F595, 0x1F596 },
    .{ 0x1F5A4, 0x1F5A4 }, .{ 0x1F5FB, 0x1F64F }, .{ 0x1F680, 0x1F6C5 }, .{ 0x1F6CC, 0x1F6CC },
    .{ 0x1F6D0, 0x1F6D2 }, .{ 0x1F6D5, 0x1F6D9 }, .{ 0x1F6DC, 0x1F6DF }, .{ 0x1F6EB, 0x1F6EC },
    .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7E0, 0x1F7EB }, .{ 0x1F7F0, 0x1F7F0 }, .{ 0x1F90C, 0x1F93A },
    .{ 0x1F93C, 0x1F945 }, .{ 0x1F947, 0x1F9FF }, .{ 0x1FA70, 0x1FA7C }, .{ 0x1FA80, 0x1FAC6 },
    .{ 0x1FAC8, 0x1FAC8 }, .{ 0x1FACC, 0x1FADD }, .{ 0x1FADF, 0x1FAEB }, .{ 0x1FAEF, 0x1FAFA },
};

pub fn isEmojiPresentation(cp: u21) bool {
    if (cp < emoji_presentation[0][0]) return false;
    var lo: usize = 0;
    var hi: usize = emoji_presentation.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (cp < emoji_presentation[mid][0]) {
            hi = mid;
        } else if (cp > emoji_presentation[mid][1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

/// Half of a flag.
pub fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// The cluster asks for its plain text shape (U+FE0E).
pub fn wantsText(cps: []const u21) bool {
    return cps.len > 1 and cps[1] == text_selector;
}

/// The cluster shows as one color picture: an emoji by default, or a symbol that a selector, a
/// skin tone, a keycap or a joined emoji turns into one.
pub fn wantsColor(cps: []const u21) bool {
    if (cps.len == 0 or wantsText(cps)) return false;
    if (isEmojiPresentation(cps[0])) return true;
    for (cps[1..]) |cp| {
        if (cp == keycap or isEmojiPresentation(cp)) return true;
        // A digit with the emoji selector and no keycap is still a digit.
        if (cp == emoji_selector and cps[0] >= 0x80) return true;
    }
    return false;
}

/// Whether `next` belongs to the emoji that starts with `cps`, though the terminal put it in a cell
/// of its own. It does so for programs that did not ask for clusters (mode 2027): the two halves of
/// a flag, a skin tone, and the parts of a joined emoji.
pub fn continuesEmoji(cps: []const u21, next: u21) bool {
    if (cps[0] < 0x203C or next < 0x203C) return false;
    if (isRegionalIndicator(next)) return cps.len == 1 and isRegionalIndicator(cps[0]);
    if (next >= 0x1F3FB and next <= 0x1F3FF) return isEmojiPresentation(cps[cps.len - 1]) or cps[0] < 0x1F000;
    const zero_width_joiner = 0x200D;
    return cps[cps.len - 1] == zero_width_joiner;
}

/// Emoji that are only strokes of black ink: check mark, multiplication sign, plus, minus, division,
/// loops, wavy dash, copyright, registered and trade mark.
pub fn isInkEmoji(cp: u21) bool {
    return switch (cp) {
        0x00A9, 0x00AE, 0x2122, 0x2714, 0x2716, 0x2795...0x2797, 0x27B0, 0x27BF, 0x3030 => true,
        else => false,
    };
}

/// Codepoints that change how others show and have no shape of their own.
pub fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0x00AD, 0x034F, 0x061C, 0x180B...0x180F, 0x200B...0x200F, 0x2028...0x202E, 0x2060...0x206F => true,
        0xFE00...0xFE0F, 0xFEFF, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

// ---- Accents ----

/// Letters that Unicode also has with the accent `mark` built in: a letter, then the same letter
/// with the accent, and so on. macOS writes file names with the accent apart; the font's own
/// accented letter looks right where an accent drawn over the letter would only come close.
/// Both the marks and the letters of each mark are in order, for the search in `compose`.
const accents = [_]struct { mark: u21, pairs: []const u8 }{
    .{ .mark = 0x0300, .pairs = "AÀEÈIÌNǸOÒUÙWẀYỲaàeèiìnǹoòuùwẁyỳÂẦÊỀÔỒÜǛâầêềôồüǜĂẰăằĒḔēḕŌṐōṑƠỜơờƯỪưừЕЀИЍеѐиѝ" },
    .{ .mark = 0x0301, .pairs = "AÁCĆEÉGǴIÍKḰLĹMḾNŃOÓPṔRŔSŚUÚWẂYÝZŹaácćeégǵiíkḱlĺmḿnńoópṕrŕsśuúwẃyýzź¨΅ÂẤÅǺÆǼÇḈÊẾÏḮÔỐÕṌØǾÜǗâấåǻæǽçḉêếïḯôốõṍøǿüǘĂẮăắĒḖēḗŌṒōṓŨṸũṹƠỚơớƯỨưứΑΆΕΈΗΉΙΊΟΌΥΎΩΏαάεέηήιίοόυύωώϊΐϋΰϒϓГЃКЌгѓкќ" },
    .{ .mark = 0x0302, .pairs = "AÂCĈEÊGĜHĤIÎJĴOÔSŜUÛWŴYŶZẐaâcĉeêgĝhĥiîjĵoôsŝuûwŵyŷzẑẠẬạậẸỆẹệỌỘọộ" },
    .{ .mark = 0x0303, .pairs = "AÃEẼIĨNÑOÕUŨVṼYỸaãeẽiĩnñoõuũvṽyỹÂẪÊỄÔỖâẫêễôỗĂẴăẵƠỠơỡƯỮưữ" },
    .{ .mark = 0x0304, .pairs = "AĀEĒGḠIĪOŌUŪYȲaāeēgḡiīoōuūyȳÄǞÆǢÕȬÖȪÜǕäǟæǣõȭöȫüǖǪǬǫǭȦǠȧǡȮȰȯȱИӢУӮиӣуӯḶḸḷḹṚṜṛṝ" },
    .{ .mark = 0x0306, .pairs = "AĂEĔGĞIĬOŎUŬaăeĕgğiĭoŏuŭȨḜȩḝАӐЕӖЖӁИЙУЎаӑеӗжӂийуўẠẶạặ" },
    .{ .mark = 0x0307, .pairs = "AȦBḂCĊDḊEĖFḞGĠHḢIİMṀNṄOȮPṖRṘSṠTṪWẆXẊYẎZŻaȧbḃcċdḋeėfḟgġhḣmṁnṅoȯpṗrṙsṡtṫwẇxẋyẏzżŚṤśṥŠṦšṧſẛṢṨṣṩ" },
    .{ .mark = 0x0308, .pairs = "AÄEËHḦIÏOÖUÜWẄXẌYŸaäeëhḧiïoötẗuüwẅxẍyÿÕṎõṏŪṺūṻΙΪΥΫιϊυϋϒϔІЇАӒЕЁЖӜЗӞИӤОӦУӰЧӴЫӸЭӬаӓеёжӝзӟиӥоӧуӱчӵыӹэӭіїӘӚәӛӨӪөӫ" },
    .{ .mark = 0x0309, .pairs = "AẢEẺIỈOỎUỦYỶaảeẻiỉoỏuủyỷÂẨÊỂÔỔâẩêểôổĂẲăẳƠỞơởƯỬưử" },
    .{ .mark = 0x030A, .pairs = "AÅUŮaåuůwẘyẙ" },
    .{ .mark = 0x030B, .pairs = "OŐUŰoőuűУӲуӳ" },
    .{ .mark = 0x030C, .pairs = "AǍCČDĎEĚGǦHȞIǏKǨLĽNŇOǑRŘSŠTŤUǓZŽaǎcčdďeěgǧhȟiǐjǰkǩlľnňoǒrřsštťuǔzžÜǙüǚƷǮʒǯ" },
    .{ .mark = 0x030F, .pairs = "AȀEȄIȈOȌRȐUȔaȁeȅiȉoȍrȑuȕѴѶѵѷ" },
    .{ .mark = 0x0311, .pairs = "AȂEȆIȊOȎRȒUȖaȃeȇiȋoȏrȓuȗ" },
    .{ .mark = 0x031B, .pairs = "OƠUƯoơuư" },
    .{ .mark = 0x0323, .pairs = "AẠBḄDḌEẸHḤIỊKḲLḶMṂNṆOỌRṚSṢTṬUỤVṾWẈYỴZẒaạbḅdḍeẹhḥiịkḳlḷmṃnṇoọrṛsṣtṭuụvṿwẉyỵzẓƠỢơợƯỰưự" },
    .{ .mark = 0x0324, .pairs = "UṲuṳ" },
    .{ .mark = 0x0325, .pairs = "AḀaḁ" },
    .{ .mark = 0x0326, .pairs = "SȘTȚsștț" },
    .{ .mark = 0x0327, .pairs = "CÇDḐEȨGĢHḨKĶLĻNŅRŖSŞTŢcçdḑeȩgģhḩkķlļnņrŗsştţ" },
    .{ .mark = 0x0328, .pairs = "AĄEĘIĮOǪUŲaąeęiįoǫuų" },
    .{ .mark = 0x032D, .pairs = "DḒEḘLḼNṊTṰUṶdḓeḙlḽnṋtṱuṷ" },
    .{ .mark = 0x032E, .pairs = "HḪhḫ" },
    .{ .mark = 0x0330, .pairs = "EḚIḬUṴeḛiḭuṵ" },
    .{ .mark = 0x0331, .pairs = "BḆDḎKḴLḺNṈRṞTṮZẔbḇdḏhẖkḵlḻnṉrṟtṯzẕ" },
    .{ .mark = 0x3099, .pairs = "うゔかがきぎくぐけげこごさざしじすずせぜそぞただちぢつづてでとどはばひびふぶへべほぼゝゞウヴカガキギクグケゲコゴサザシジスズセゼソゾタダチヂツヅテデトドハバヒビフブヘベホボワヷヰヸヱヹヲヺヽヾ" },
    .{ .mark = 0x309A, .pairs = "はぱひぴふぷへぺほぽハパヒピフプヘペホポ" },
};

const Pair = struct { mark: u16, base: u16, whole: u16 };

const pair_table = blk: {
    @setEvalBranchQuota(400_000);
    var n: usize = 0;
    for (accents) |a| n += (std.unicode.utf8CountCodepoints(a.pairs) catch unreachable) / 2;
    var out: [n]Pair = undefined;
    var at: usize = 0;
    for (accents) |a| {
        var it = (std.unicode.Utf8View.init(a.pairs) catch unreachable).iterator();
        while (it.nextCodepoint()) |base| : (at += 1) {
            out[at] = .{ .mark = a.mark, .base = base, .whole = it.nextCodepoint().? };
        }
    }
    const final = out;
    break :blk final;
};

/// The single codepoint for `base` with `mark` on it, if Unicode has one.
pub fn compose(base: u21, mark: u21) ?u21 {
    // Korean: the parts of a syllable, which macOS also writes apart in file names.
    if (base >= 0x1100 and base < 0x1113 and mark >= 0x1161 and mark < 0x1176) {
        return 0xAC00 + ((base - 0x1100) * 21 + (mark - 0x1161)) * 28;
    }
    if (base >= 0xAC00 and base < 0xD7A4 and (base - 0xAC00) % 28 == 0 and mark > 0x11A7 and mark < 0x11C3) {
        return base + (mark - 0x11A7);
    }
    if (mark < 0x0300 or mark > 0x309A or base > 0xFFFF) return null;
    const wanted = pairKey(@intCast(mark), @intCast(base));
    var lo: usize = 0;
    var hi: usize = pair_table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const p = pair_table[mid];
        const key = pairKey(p.mark, p.base);
        if (key == wanted) return p.whole;
        if (key < wanted) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn pairKey(mark: u16, base: u16) u32 {
    return @as(u32, mark) << 16 | base;
}

pub const Composed = struct {
    cp: u21,
    /// Marks that are left to draw over it.
    marks: []const u21,
};

/// The start of a cluster as one codepoint, as far as Unicode allows it.
pub fn composeCluster(cps: []const u21) Composed {
    var cp = cps[0];
    var i: usize = 1;
    while (i < cps.len) : (i += 1) cp = compose(cp, cps[i]) orelse break;
    return .{ .cp = cp, .marks = cps[i..] };
}

// ---- Shell prompt ----

pub const Typed = struct {
    /// The command as typed, up to the cursor.
    text: []const u8,
    /// Nothing is typed after the cursor.
    at_end: bool,
};

/// Reads the command at the prompt from the cells of the screen, from its first row to the cursor
/// (a long command wraps). `out` receives it. Null when there is no prompt to read, or when the
/// command does not fit: the start of a command alone would give wrong suggestions.
pub fn typedCommand(state: *const ghostty_vt.RenderState, cur_x: usize, cur_y: usize, out: []u8) ?Typed {
    const rows = state.row_data.slice();
    if (cur_y >= rows.len) return null;
    const row_raws = rows.items(.raw);
    const row_cells = rows.items(.cells);

    var first = cur_y;
    while (first > 0 and row_raws[first].wrap_continuation) first -= 1;

    var line_buf: [2048]u8 = undefined;
    var len: usize = 0;
    var input_at: ?usize = null; // where the cells that the shell marked as typed start
    var input_opens_row = false;
    var tail_input = false;
    var tail_any = false;

    var y = first;
    while (y < rows.len) : (y += 1) {
        if (y > cur_y and !row_raws[y].wrap_continuation) break;
        const cells = row_cells[y].slice();
        const raws = cells.items(.raw);
        for (raws, 0..) |raw, x| {
            if (raw.wide == .spacer_tail or raw.wide == .spacer_head) continue;
            const has_text = raw.content_tag == .codepoint or raw.content_tag == .codepoint_grapheme;
            const cp: u21 = if (has_text and raw.content.codepoint.data != 0) raw.content.codepoint.data else ' ';
            const is_input = raw.semantic_content == .input;
            if (y > cur_y or (y == cur_y and x >= cur_x)) {
                if (cp != ' ') {
                    tail_any = true;
                    if (is_input) tail_input = true;
                }
                continue;
            }
            if (is_input and input_at == null) {
                input_at = len;
                input_opens_row = y == first and x == 0;
            }
            len += append(line_buf[len..], cp) orelse return null;
            if (raw.content_tag == .codepoint_grapheme) {
                for (cells.items(.grapheme)[x]) |mark| len += append(line_buf[len..], mark) orelse return null;
            }
        }
    }

    const line = line_buf[0..len];
    var start = input_at orelse promptEnd(line) orelse return null;
    if (input_opens_row) {
        // A second line of the same command: its first line is above, so this is only a part.
        if (first > 0 and rowHasInput(row_cells[first - 1])) return null;
        // The shell drew its prompt again after a resize and did not mark it: it counts as typed.
        if (promptEnd(line)) |end| start = end;
    }
    const typed = line[start..];
    if (typed.len > out.len) return null;
    @memcpy(out[0..typed.len], typed);
    return .{ .text = out[0..typed.len], .at_end = !(if (input_at != null) tail_input else tail_any) };
}

fn append(out: []u8, cp: u21) ?usize {
    if (out.len < 4) return null;
    return std.unicode.utf8Encode(cp, out[0..4]) catch 0;
}

fn rowHasInput(cells: anytype) bool {
    for (cells.slice().items(.raw)) |raw| if (raw.semantic_content == .input) return true;
    return false;
}

/// Where the typed command starts in `line`, for a shell that does not mark its prompt: after the
/// first prompt sign. The first one, because the command itself may have `> file` or `$ ` in it.
pub fn promptEnd(line: []const u8) ?usize {
    // PowerShell and cmd: the path before the `>` may hold any other sign.
    if (std.mem.startsWith(u8, line, "PS ") or (line.len > 2 and line[1] == ':' and line[2] == '\\')) {
        if (std.mem.indexOfScalar(u8, line, '>')) |at| {
            var end = at + 1;
            while (end < line.len and line[end] == '>') end += 1; // a nested prompt: `>>`
            if (end < line.len and line[end] == ' ') end += 1;
            return end;
        }
    }
    var best: ?usize = null;
    for ([_][]const u8{ "> ", "$ ", "% ", "# ", "\u{276F} " }) |sign| {
        if (std.mem.indexOf(u8, line, sign)) |at| {
            if (best == null or at + sign.len < best.?) best = at + sign.len;
        }
    }
    return best;
}
