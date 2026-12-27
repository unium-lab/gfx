const std = @import("std");

pub const Error = std.mem.Allocator.Error || error{
    FontLoad,
    FreeType,
    HarfBuzz,
    NoFont,
};

pub const Font = enum(u16) { _ };

pub const FontOptions = struct {
    index: u32 = 0,
};

pub const Variation = struct {
    tag: *const [4]u8,
    value: f32,
};

pub const TextAlign = enum {
    center,
    end,
    start,
};

pub const TextStyle = struct {
    fonts: []const Font,
    size: f32 = 16,
    weight: f32 = 400,
    variations: []const Variation = &.{},
    line_height: ?f32 = null,
    tracking: f32 = 0,
    width: ?f32 = null,
    alignment: TextAlign = .start,
};
