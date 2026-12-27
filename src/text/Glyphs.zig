const ft = @import("ft");
const std = @import("std");

const Atlas = @import("../Atlas.zig");
const Font = @import("../text.zig").Font;
const Fonts = @import("Fonts.zig");
const Variant = Fonts.Variant;
const Instance = @import("../Instance.zig");

pub const Raster = struct {
    left: f32,
    top: f32,
    width: u32,
    height: u32,
    x: u32,
    y: u32,
    kind: f32,
};

pub const Key = struct {
    font: Font,
    variant: Variant,
    glyph: u32,
    size: i32,
};

// BGRA, with rows `pitch` bytes apart.
const Bitmap = struct {
    pixels: [*]const u8,
    width: u32,
    height: u32,
    pitch: usize,
};

allocator: std.mem.Allocator,
masks: Atlas,
colors: Atlas,
rasters: std.AutoHashMapUnmanaged(Key, ?Raster) = .empty,
generation: u32 = 0,
atlas_full: bool = false,
scaled: std.ArrayList(u8) = .empty,

const Glyphs = @This();

pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Glyphs {
    var masks: Atlas = try .init(allocator, .{
        .kind = .mask,
        .width = 1024,
        .height = 256,
        .max_height = 4096,
    });
    errdefer masks.deinit();

    const colors: Atlas = try .init(allocator, .{
        .kind = .color,
        .width = 1024,
        .height = 128,
        .max_height = 4096,
    });

    return .{
        .allocator = allocator,
        .masks = masks,
        .colors = colors,
    };
}

pub fn deinit(self: *Glyphs) void {
    self.rasters.deinit(self.allocator);
    self.scaled.deinit(self.allocator);
    self.masks.deinit();
    self.colors.deinit();
}

pub fn endFrame(self: *Glyphs) void {
    if (!self.atlas_full) return;

    // Emptying an atlas in the middle of a frame would pull the images
    // out from under the glyphs already drawn, so it waits until here.
    self.atlas_full = false;
    self.masks.clear();
    self.colors.clear();
    self.rasters.clearRetainingCapacity();
    self.generation +%= 1;
}

pub fn raster(self: *Glyphs, fonts: *Fonts, key: Key) ?Raster {
    if (self.rasters.get(key)) |found| return found;

    const drawn: ?Raster = self.draw(fonts, key) catch |failure| switch (failure) {
        // Not remembered, so that it is tried again once there is room.
        error.AtlasFull => {
            self.atlas_full = true;

            return null;
        },
        error.GlyphTooLarge => null,
        error.OutOfMemory => return null,
    };
    self.rasters.put(self.allocator, key, drawn) catch {
        // Drawn again the next time it is asked for.
    };

    return drawn;
}

fn draw(
    self: *Glyphs,
    fonts: *Fonts,
    key: Key,
) (std.mem.Allocator.Error || error{ AtlasFull, GlyphTooLarge })!?Raster {
    const face = fonts.sized(key.font, key.variant, key.size);
    var flags = Fonts.load_flags | ft.FT_LOAD_RENDER;
    if (face.color) flags |= ft.FT_LOAD_COLOR;

    if (ft.FT_Load_Glyph(face.face, key.glyph, @intCast(flags)) != 0)
        return null;

    const slot = face.face.*.glyph;
    const bitmap = slot.*.bitmap;
    if (bitmap.width == 0 or bitmap.rows == 0) return null;

    const left: f32 = @floatFromInt(slot.*.bitmap_left);
    const top: f32 = @floatFromInt(slot.*.bitmap_top);

    if (bitmap.pixel_mode == ft.FT_PIXEL_MODE_GRAY) {
        const spot = try self.masks.add(
            bitmap.buffer,
            bitmap.width,
            bitmap.rows,
            @intCast(bitmap.pitch),
        );

        return .{
            .left = left,
            .top = top,
            .width = bitmap.width,
            .height = bitmap.rows,
            .x = spot.x,
            .y = spot.y,
            .kind = Instance.kind_glyph,
        };
    }
    if (bitmap.pixel_mode != ft.FT_PIXEL_MODE_BGRA) return null;

    const width = scaledSide(bitmap.width, face.unit);
    const height = scaledSide(bitmap.rows, face.unit);

    try self.scaled.resize(self.allocator, width * height * 4);

    const source: Bitmap = .{
        .pixels = bitmap.buffer,
        .width = bitmap.width,
        .height = bitmap.rows,
        .pitch = @intCast(bitmap.pitch),
    };

    resample(source, self.scaled.items, width, height);

    const spot = try self.colors.add(
        self.scaled.items.ptr,
        width,
        height,
        width * 4,
    );

    return .{
        .left = @round(left * face.unit),
        .top = @round(top * face.unit),
        .width = width,
        .height = height,
        .x = spot.x,
        .y = spot.y,
        .kind = Instance.kind_color_glyph,
    };
}

fn scaledSide(side: u32, unit: f32) u32 {
    const scaled = @round(@as(f32, @floatFromInt(side)) * unit);

    return @max(1, @as(u32, @intFromFloat(scaled)));
}

fn resample(
    source: Bitmap,
    destination: []u8,
    width: u32,
    height: u32,
) void {
    const source_width = source.width;
    const source_height = source.height;
    for (0..height) |y| {
        const top = y * source_height / height;
        const bottom = @max(top + 1, (y + 1) * source_height / height);

        for (0..width) |x| {
            const left = x * source_width / width;
            const right = @max(left + 1, (x + 1) * source_width / width);

            var sum: [4]u32 = .{ 0, 0, 0, 0 };

            for (top..bottom) |row| {
                for (left..right) |column| {
                    const at = row * source.pitch + column * 4;
                    const pixel = source.pixels[at..][0..4];

                    sum[0] += pixel[2];
                    sum[1] += pixel[1];
                    sum[2] += pixel[0];
                    sum[3] += pixel[3];
                }
            }

            const count: u32 = @intCast((bottom - top) * (right - left));
            const out = destination[(y * width + x) * 4 ..][0..4];
            for (out, sum) |*channel, total|
                channel.* = @intCast((total + count / 2) / count);
        }
    }
}
