const std = @import("std");

const Fonts = @import("Fonts.zig");
const Glyphs = @import("Glyphs.zig");
const Layout = @import("Layout.zig");
const LineBreaker = @import("LineBreaker.zig");
const Request = @import("Request.zig");
const Shaper = @import("Shaper.zig");
const endPen = Shaper.endPen;
const text = @import("../text.zig");
const Error = text.Error;
const Font = text.Font;
const FontOptions = text.FontOptions;
const TextStyle = text.TextStyle;

allocator: std.mem.Allocator,
fonts: Fonts,
shaper: Shaper,
breaker: LineBreaker,
glyphs: Glyphs,

cache: std.AutoHashMapUnmanaged(u64, *Layout) = .empty,
frame: u32 = 0,

placed: std.ArrayList(Layout.Glyph) = .empty,
lines: std.ArrayList(Layout.Line) = .empty,
stops: std.ArrayList(Layout.Stop) = .empty,

const Typesetter = @This();

const cache_lifetime = 256;

pub fn init(allocator: std.mem.Allocator) Error!Typesetter {
    var fonts: Fonts = try .init(allocator);
    errdefer fonts.deinit();

    var shaper: Shaper = try .init(allocator);
    errdefer shaper.deinit();

    return .{
        .allocator = allocator,
        .fonts = fonts,
        .shaper = shaper,
        .breaker = .{ .allocator = allocator },
        .glyphs = try .init(allocator),
    };
}

pub fn deinit(self: *Typesetter) void {
    const allocator = self.allocator;
    var cached_layouts = self.cache.valueIterator();
    while (cached_layouts.next()) |layout| self.free(layout.*);
    self.cache.deinit(allocator);

    self.placed.deinit(allocator);
    self.lines.deinit(allocator);
    self.stops.deinit(allocator);
    self.glyphs.deinit();
    self.breaker.deinit();
    self.shaper.deinit();
    self.fonts.deinit();
}

pub fn loadFont(
    self: *Typesetter,
    path: [:0]const u8,
    options: FontOptions,
) Error!Font {
    return self.fonts.load(path, options);
}

pub fn endFrame(self: *Typesetter) void {
    self.frame +%= 1;
    self.glyphs.endFrame();

    if (self.frame % cache_lifetime != 0) return;

    var entries = self.cache.iterator();
    while (entries.next()) |entry| {
        const layout = entry.value_ptr.*;
        const idle = self.frame -% layout.last_used;
        if (layout.holders > 0 or idle < cache_lifetime) continue;

        self.free(layout);
        self.cache.removeByPtr(entry.key_ptr);
    }
}

/// The layout lives only while it is asked for every now and then, so do not
/// hold on to it across frames.
pub fn cached(
    self: *Typesetter,
    string: []const u8,
    style: TextStyle,
    scale: f32,
) ?*Layout {
    return self.find(string, style, scale) catch null;
}

fn find(
    self: *Typesetter,
    string: []const u8,
    style: TextStyle,
    scale: f32,
) Error!*Layout {
    if (style.fonts.len == 0) return error.NoFont;

    const request: Request = .from(style, scale);
    const key = cacheKey(string, style, request);
    if (self.cache.get(key)) |found| {
        found.last_used = self.frame;

        return found;
    }

    const layout = try self.build(string, style, request);
    errdefer self.free(layout);
    layout.last_used = self.frame;
    try self.cache.put(self.allocator, key, layout);

    return layout;
}

/// Every caller with the same string and style shares one layout, so do not
/// change it.
pub fn create(
    self: *Typesetter,
    string: []const u8,
    style: TextStyle,
    scale: f32,
) Error!*Layout {
    const layout = try self.find(string, style, scale);
    layout.holders += 1;

    return layout;
}

pub fn destroy(self: *Typesetter, layout: *Layout) void {
    layout.holders -= 1;
    layout.last_used = self.frame;
}

fn free(self: *Typesetter, layout: *Layout) void {
    self.allocator.free(layout.glyphs);
    self.allocator.free(layout.lines);
    self.allocator.free(layout.stops);
    self.allocator.destroy(layout);
}

pub fn prepare(self: *Typesetter, layout: *Layout) void {
    if (layout.generation == self.glyphs.generation) return;

    layout.generation = self.glyphs.generation;

    for (layout.glyphs) |*glyph| {
        glyph.image = self.glyphs.raster(&self.fonts, .{
            .font = glyph.font,
            .variant = glyph.variant,
            .glyph = glyph.id,
            .size = layout.size,
        });
    }
}

fn build(
    self: *Typesetter,
    string: []const u8,
    style: TextStyle,
    unresolved: Request,
) Error!*Layout {
    const allocator = self.allocator;
    var request = unresolved;
    for (request.fonts, 0..) |font, index|
        request.variants[index] = self.fonts.variantFor(font, style);

    const shaped = try self.shaper.shape(&self.fonts, string, request);
    const drafts = try self.breaker.split(string, shaped, request);

    const primary = self.fonts.sized(
        request.fonts[0],
        request.variants[0],
        request.size,
    );
    const metrics = primary.face.*.size.*.metrics;
    const natural = @round(primary.pixels(metrics.height));
    const ascent = @round(primary.pixels(metrics.ascender));
    const line_height = request.line_height orelse natural;
    const lead = @round((line_height - natural) / 2);

    var longest: f32 = 0;
    for (drafts) |draft|
        longest = @max(longest, draft.ink - draft.origin);

    const box = request.width orelse longest;

    self.placed.clearRetainingCapacity();
    self.lines.clearRetainingCapacity();
    self.stops.clearRetainingCapacity();

    const end_pen = endPen(shaped);

    for (drafts, 0..) |draft, row| {
        const spare = box - (draft.ink - draft.origin);
        const indent = @round(switch (request.alignment) {
            .start => 0,
            .center => spare / 2,
            .end => spare,
        });
        const top = @as(f32, @floatFromInt(row)) * line_height;
        const baseline = top + lead + ascent;
        const first_stop: u32 = @intCast(self.stops.items.len);

        var previous: ?u32 = null;

        glyphs: for (shaped[draft.first..draft.end]) |glyph| {
            if (previous != glyph.cluster) {
                try self.stops.append(allocator, .{
                    .byte = glyph.cluster,
                    .x = indent + glyph.pen - draft.origin,
                });
                previous = glyph.cluster;
            }

            // Fonts draw a placeholder for control characters.
            if (string[glyph.cluster] < ' ') continue :glyphs;

            const pen = @round(glyph.pen - draft.origin + glyph.x_offset);

            try self.placed.append(allocator, .{
                .x = indent + pen,
                .y = baseline - @round(glyph.y_offset),
                .font = glyph.font,
                .variant = glyph.variant,
                .id = glyph.id,
                .image = self.glyphs.raster(&self.fonts, .{
                    .font = glyph.font,
                    .variant = glyph.variant,
                    .glyph = glyph.id,
                    .size = request.size,
                }),
            });
        }

        // The end of the line is also where the caret goes on a line
        // without any characters.
        const ends_inside = draft.end < shaped.len;
        const line_end = if (ends_inside)
            shaped[draft.end].pen
        else
            end_pen;
        const end_byte: u32 = if (ends_inside)
            shaped[draft.end].cluster
        else
            @intCast(string.len);

        try self.stops.append(allocator, .{
            .byte = end_byte,
            .x = indent + line_end - draft.origin,
        });
        try self.lines.append(allocator, .{
            .top = top,
            .first_stop = first_stop,
            .end_stop = @intCast(self.stops.items.len),
        });
    }

    const layout = try allocator.create(Layout);
    errdefer allocator.destroy(layout);

    const glyphs = try allocator.dupe(Layout.Glyph, self.placed.items);
    errdefer allocator.free(glyphs);

    const lines = try allocator.dupe(Layout.Line, self.lines.items);
    errdefer allocator.free(lines);

    const stops = try allocator.dupe(Layout.Stop, self.stops.items);

    const line_count: f32 = @floatFromInt(lines.len);

    layout.* = .{
        .width = @ceil(longest) / request.scale,
        .height = line_count * line_height / request.scale,
        .scale = request.scale,
        .glyphs = glyphs,
        .lines = lines,
        .stops = stops,
        .line_height = line_height,
        .size = request.size,
        .generation = self.glyphs.generation,
    };

    return layout;
}

fn cacheKey(string: []const u8, style: TextStyle, request: Request) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(string);
    hasher.update(std.mem.sliceAsBytes(request.fonts));
    hasher.update(std.mem.asBytes(&request.size));
    hasher.update(std.mem.asBytes(&request.scale));
    hasher.update(std.mem.asBytes(&style.weight));

    for (style.variations) |variation| {
        hasher.update(variation.tag);
        hasher.update(std.mem.asBytes(&variation.value));
    }

    hasher.update(std.mem.asBytes(&request.tracking));

    // No real line height or width is negative.
    const line_height: f32 = request.line_height orelse -1;
    const width: f32 = request.width orelse -1;

    hasher.update(std.mem.asBytes(&line_height));
    hasher.update(std.mem.asBytes(&width));
    hasher.update(std.mem.asBytes(&request.alignment));

    return hasher.final();
}
