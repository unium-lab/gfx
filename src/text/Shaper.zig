const ft = @import("ft");
const std = @import("std");

const Fonts = @import("Fonts.zig");
const Variant = Fonts.Variant;
const Request = @import("Request.zig");
const text = @import("../text.zig");
const Error = text.Error;
const Font = text.Font;

pub const Shaped = struct {
    font: Font,
    variant: Variant,
    id: u32,
    cluster: u32,
    advance: f32,
    x_offset: f32,
    y_offset: f32,
    pen: f32 = 0,
};

const Run = struct {
    start: usize,
    end: usize,
    font: Font,
    variant: Variant,
    script: ft.hb_script_t,
    size: i32,
};

allocator: std.mem.Allocator,
buffer: *ft.hb_buffer_t,
shaped: std.ArrayList(Shaped) = .empty,

const Shaper = @This();

pub fn init(allocator: std.mem.Allocator) Error!Shaper {
    return .{
        .allocator = allocator,
        .buffer = ft.hb_buffer_create() orelse return error.HarfBuzz,
    };
}

pub fn deinit(self: *Shaper) void {
    self.shaped.deinit(self.allocator);
    ft.hb_buffer_destroy(self.buffer);
}

/// The result stays valid until the next call.
pub fn shape(
    self: *Shaper,
    fonts: *Fonts,
    string: []const u8,
    request: Request,
) Error![]const Shaped {
    self.shaped.clearRetainingCapacity();

    const unicode = ft.hb_unicode_funcs_get_default();

    // HarfBuzz shapes one font and one script at a time, so the string
    // is cut wherever either changes.
    var start: usize = 0;
    while (start < string.len) {
        const first = decode(string[start..]);
        var end = start + first.length;
        const chosen = chooseFont(fonts, request.fonts, first, string[end..]);
        var script = ft.hb_unicode_script(unicode, first.codepoint);

        while (end < string.len) {
            const next = decode(string[end..]);
            const after = end + next.length;
            // A joiner or a modifier belongs to the character before it
            // whichever font holds it.
            if (!continues(next.codepoint)) {
                const font = chooseFont(fonts, request.fonts, next, string[after..]);
                if (font != chosen) break;

                const next_script = ft.hb_unicode_script(unicode, next.codepoint);
                script = join(script, next_script) orelse break;
            }
            end = after;
        }
        try self.shapeRun(fonts, string, .{
            .start = start,
            .end = end,
            .font = request.fonts[chosen],
            .variant = request.variants[chosen],
            .script = script,
            .size = request.size,
        });
        start = end;
    }

    var pen: f32 = 0;
    const shaped = self.shaped.items;
    for (shaped, 1..) |*glyph, next| {
        if (isLineFeed(string[glyph.cluster])) glyph.advance = 0;
        glyph.pen = pen;
        pen += glyph.advance;

        // Glyphs of one cluster are one character to the reader, and
        // the tracking goes after all of them.
        if (next < shaped.len and shaped[next].cluster == glyph.cluster) continue;

        glyph.advance += request.tracking;
        pen += request.tracking;
    }

    return shaped;
}

fn shapeRun(
    self: *Shaper,
    fonts: *Fonts,
    string: []const u8,
    run: Run,
) Error!void {
    const face = fonts.sized(run.font, run.variant, run.size);
    const buffer = self.buffer;

    ft.hb_buffer_reset(buffer);
    // The whole string is passed so that the shaper sees what surrounds
    // the run.
    ft.hb_buffer_add_utf8(
        buffer,
        string.ptr,
        @intCast(string.len),
        @intCast(run.start),
        @intCast(run.end - run.start),
    );
    ft.hb_buffer_set_direction(buffer, ft.HB_DIRECTION_LTR);
    if (specific(run.script)) ft.hb_buffer_set_script(buffer, run.script);
    ft.hb_buffer_guess_segment_properties(buffer);
    ft.hb_shape(face.shaper, buffer, null, 0);

    var count: c_uint = 0;
    const infos = ft.hb_buffer_get_glyph_infos(buffer, &count);
    const positions = ft.hb_buffer_get_glyph_positions(buffer, &count);

    try self.shaped.ensureUnusedCapacity(self.allocator, count);

    for (0..count) |index| {
        const position = positions[index];

        self.shaped.appendAssumeCapacity(.{
            .font = run.font,
            .variant = run.variant,
            .id = infos[index].codepoint,
            .cluster = infos[index].cluster,
            .advance = face.pixels(position.x_advance),
            .x_offset = face.pixels(position.x_offset),
            .y_offset = face.pixels(position.y_offset),
        });
    }
}

fn chooseFont(
    fonts: *const Fonts,
    candidates: []const Font,
    character: Decoded,
    rest: []const u8,
) usize {
    // A character followed by the emoji selector is meant in color,
    // even when a font before the emoji one has it in outline.
    const in_color = std.mem.startsWith(u8, rest, "\u{FE0F}");

    return fonts.choose(candidates, character.codepoint, in_color);
}

pub fn endPen(shaped: []const Shaped) f32 {
    if (shaped.len == 0) return 0;

    const last = shaped[shaped.len - 1];

    return last.pen + last.advance;
}

const Decoded = struct {
    codepoint: u21,
    length: usize,
};

fn decode(bytes: []const u8) Decoded {
    const replacement: Decoded = .{
        .codepoint = 0xFFFD,
        .length = 1,
    };
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return replacement;
    if (length > bytes.len) return replacement;

    const decoded = switch (length) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch null,
        else => unreachable,
    };
    const codepoint: u21 = decoded orelse return replacement;

    return .{
        .codepoint = codepoint,
        .length = length,
    };
}

// Combining marks, joiners, variation selectors and skin tones, which only
// make sense attached to the character before them.
fn continues(codepoint: u21) bool {
    return switch (codepoint) {
        0x0300...0x036F,
        0x200C,
        0x200D,
        0x20E3,
        0x3099,
        0x309A,
        0xFE00...0xFE0F,
        0x1F3FB...0x1F3FF,
        0xE0020...0xE007F,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

// The script of a run that goes on with a character in `next`, or null when
// the character has to start another run.
fn join(script: ft.hb_script_t, next: ft.hb_script_t) ?ft.hb_script_t {
    if (next == script or !specific(next)) return script;
    if (!specific(script)) return next;

    // Words mix kanji with kana, and fonts treat the two alike.
    if (script == ft.HB_SCRIPT_HAN and isKana(next)) return next;
    if (isKana(script) and next == ft.HB_SCRIPT_HAN) return script;

    return null;
}

fn isKana(script: ft.hb_script_t) bool {
    return script == ft.HB_SCRIPT_HIRAGANA or script == ft.HB_SCRIPT_KATAKANA;
}

fn specific(script: ft.hb_script_t) bool {
    return script != ft.HB_SCRIPT_COMMON and
        script != ft.HB_SCRIPT_INHERITED and
        script != ft.HB_SCRIPT_UNKNOWN;
}

fn isLineFeed(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}
