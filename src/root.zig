const std = @import("std");

pub const Color = @import("Color.zig");
const geometry = @import("geometry.zig");
pub const Bounds = geometry.Bounds;
pub const Corners = geometry.Corners;
pub const Extent = geometry.Extent;
pub const Point = geometry.Point;

test {
    std.testing.refAllDecls(@This());
}
