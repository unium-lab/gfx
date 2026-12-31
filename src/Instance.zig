//! The vertex layout of the rectangle shader, which takes the fields in this
//! order.

// The large fields come first, so that none of them crosses a cache line. The
// memory they are written to is slow to take one that does.
rect: [4]f32,
radii: [4]f32 = .{ 0, 0, 0, 0 },
clip: [4]f32,
clip_radii: [4]f32,
uv: [4]f32 = .{ 0, 0, 0, 0 },
border_width: f32 = 0,
kind: Kind = .shape,
fill: [4]u8,
border_color: [4]u8 = .{ 0, 0, 0, 0 },

pub const Kind = enum(u32) {
    color_glyph,
    glyph,
    // `uv` runs from 0 to 1 over the bound image, and the fill gives only
    // the opacity.
    image,
    shape,
};
