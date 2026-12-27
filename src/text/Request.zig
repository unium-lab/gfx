const text = @import("../text.zig");
const Font = text.Font;
const TextAlign = text.TextAlign;
const TextStyle = text.TextStyle;
const Variant = @import("Fonts.zig").Variant;

fonts: []const Font,
variants: [max_fonts]Variant = @splat(0),
size: i32,
line_height: ?f32,
tracking: f32,
width: ?f32,
alignment: TextAlign,
scale: f32,

const Request = @This();

const max_fonts = 8;

pub fn from(style: TextStyle, scale: f32) Request {
    const line_height = if (style.line_height) |height|
        @round(height * scale)
    else
        null;

    return .{
        .fonts = style.fonts[0..@min(style.fonts.len, max_fonts)],
        .size = @intFromFloat(@round(style.size * scale * 64)),
        .line_height = line_height,
        .tracking = style.tracking * scale,
        .width = if (style.width) |width| width * scale else null,
        .alignment = style.alignment,
        .scale = scale,
    };
}
