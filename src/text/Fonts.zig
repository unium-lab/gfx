const ft = @import("ft");
const std = @import("std");

const text = @import("../text.zig");
const Error = text.Error;
const Font = text.Font;
const FontOptions = text.FontOptions;
const TextStyle = text.TextStyle;

// Zero is the defaults of any font.
pub const Variant = u16;

pub const Face = struct {
    path: []const u8,
    index: u32,
    face: ft.FT_Face,
    shaper: *ft.hb_font_t,
    fixed: bool,
    color: bool,
    axes: [max_axes]Axis = undefined,
    axis_count: usize = 0,
    size: i32 = 0,
    variant: Variant = 0,
    unit: f32 = 1,

    // From 26.6 fixed point.
    pub fn pixels(self: Face, value: i64) f32 {
        return @as(f32, @floatFromInt(value)) / 64.0 * self.unit;
    }
};

const Axis = struct {
    tag: u32,
    minimum: f32,
    default: f32,
    maximum: f32,
};

const Coordinates = struct {
    font: Font,
    values: [max_axes]ft.FT_Fixed,
};

allocator: std.mem.Allocator,
library: ft.FT_Library,
faces: std.ArrayList(Face) = .empty,
coordinates: std.ArrayList(Coordinates) = .empty,
variants: std.AutoHashMapUnmanaged(Coordinates, Variant) = .empty,

const Fonts = @This();

// Hinting only snaps glyphs to the pixel grid vertically. Stems stay where
// the font put them, which keeps the spacing of a line independent of size.
pub const load_flags: c_int = ft.FT_LOAD_DEFAULT | (ft.FT_RENDER_MODE_LIGHT << 16);

const max_axes = 8;

pub fn init(allocator: std.mem.Allocator) Error!Fonts {
    var library: ft.FT_Library = null;
    if (ft.FT_Init_FreeType(&library) != 0) return error.FreeType;

    return .{
        .allocator = allocator,
        .library = library,
    };
}

pub fn deinit(self: *Fonts) void {
    const allocator = self.allocator;
    self.coordinates.deinit(allocator);
    self.variants.deinit(allocator);

    for (self.faces.items) |face| {
        ft.hb_font_destroy(face.shaper);
        _ = ft.FT_Done_Face(face.face);
        allocator.free(face.path);
    }

    self.faces.deinit(allocator);
    _ = ft.FT_Done_FreeType(self.library);
}

pub fn load(
    self: *Fonts,
    path: [:0]const u8,
    options: FontOptions,
) Error!Font {
    for (self.faces.items, 0..) |existing, slot| {
        const same = existing.index == options.index and std.mem.eql(
            u8,
            existing.path,
            path,
        );
        if (same) return @fromBackingInt(@intCast(slot));
    }

    var face: ft.FT_Face = null;
    const index: c_long = @intCast(options.index);
    if (ft.FT_New_Face(self.library, path.ptr, index, &face) != 0)
        return error.FontLoad;
    errdefer _ = ft.FT_Done_Face(face);

    const flags = face.*.face_flags;
    const shaper = ft.hb_ft_font_create_referenced(face) orelse return error.HarfBuzz;
    errdefer ft.hb_font_destroy(shaper);

    const owned_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(owned_path);

    const color = flags & ft.FT_FACE_FLAG_COLOR != 0;
    const color_flags: c_int = @intCast(load_flags | ft.FT_LOAD_COLOR);

    ft.hb_ft_font_set_load_flags(
        shaper,
        if (color) color_flags else load_flags,
    );

    var loaded: Face = .{
        .path = owned_path,
        .index = options.index,
        .face = face,
        .shaper = shaper,
        .fixed = flags & ft.FT_FACE_FLAG_SCALABLE == 0 and flags & ft.FT_FACE_FLAG_FIXED_SIZES != 0,
        .color = color,
    };
    if (flags & ft.FT_FACE_FLAG_MULTIPLE_MASTERS != 0)
        self.readAxes(&loaded);

    if (self.coordinates.items.len == 0) {
        try self.coordinates.append(self.allocator, .{
            .font = @fromBackingInt(@intCast(0)),
            .values = @splat(0),
        });
    }

    try self.faces.append(self.allocator, loaded);

    return @fromBackingInt(@intCast(self.faces.items.len - 1));
}

fn readAxes(self: *Fonts, face: *Face) void {
    var master: [*c]ft.FT_MM_Var = null;
    if (ft.FT_Get_MM_Var(face.face, &master) != 0) return;
    defer _ = ft.FT_Done_MM_Var(self.library, master);

    face.axis_count = @min(master.*.num_axis, max_axes);

    for (face.axes[0..face.axis_count], 0..) |*axis, index| {
        const source = master.*.axis[index];

        axis.* = .{
            .tag = @intCast(source.tag),
            .minimum = fixed16(source.minimum),
            .default = fixed16(source.def),
            .maximum = fixed16(source.maximum),
        };
    }
}

pub fn variantFor(self: *Fonts, font: Font, style: TextStyle) Variant {
    const face = &self.faces.items[@backingInt(font)];
    if (face.axis_count == 0) return 0;

    var record: Coordinates = .{
        .font = font,
        .values = @splat(0),
    };
    var changed = false;

    for (face.axes[0..face.axis_count], 0..) |axis, index| {
        var value = axis.default;
        if (axis.tag == tag("wght")) value = style.weight;
        if (axis.tag == tag("opsz")) value = style.size;

        for (style.variations) |variation| {
            if (axis.tag == tag(variation.tag)) value = variation.value;
        }

        value = std.math.clamp(value, axis.minimum, axis.maximum);

        // Every distinct value means drawing every glyph again, so a
        // value that is being animated moves in steps.
        const range = axis.maximum - axis.minimum;
        const step: f32 = if (range >= 50)
            5
        else if (range >= 10)
            1
        else
            range / 16;
        if (step > 0) {
            const steps = @round((value - axis.minimum) / step);
            value = axis.minimum + steps * step;
        }

        if (value != axis.default) changed = true;
        record.values[index] = @intFromFloat(@round(value * 65536));
    }
    if (!changed) return 0;

    if (self.variants.get(record)) |found| return found;

    const variant: Variant = @intCast(self.coordinates.items.len);

    self.coordinates.append(self.allocator, record) catch return 0;
    self.variants.put(self.allocator, record, variant) catch {
        // Only the lookup is lost; the next request adds another copy.
    };

    return variant;
}

// The place in `candidates` of the first font that has the character. With
// `in_color`, a color font that has it goes before the others.
pub fn choose(
    self: *const Fonts,
    candidates: []const Font,
    codepoint: u21,
    in_color: bool,
) usize {
    if (candidates.len == 1) return 0;

    if (in_color) {
        for (candidates, 0..) |font, index| {
            const face = self.faces.items[@backingInt(font)];
            const found = ft.FT_Get_Char_Index(face.face, codepoint);
            if (face.color and found != 0) return index;
        }
    }

    for (candidates, 0..) |font, index| {
        const face = self.faces.items[@backingInt(font)].face;
        if (ft.FT_Get_Char_Index(face, codepoint) != 0) return index;
    }

    return 0;
}

// A face holds one variant and one size at a time.
pub fn sized(self: *Fonts, font: Font, variant: Variant, size: i32) *Face {
    const face = &self.faces.items[@backingInt(font)];
    if (face.size == size and face.variant == variant) return face;

    if (face.variant != variant) {
        face.variant = variant;

        var values = self.coordinates.items[variant].values;

        if (variant == 0) {
            for (face.axes[0..face.axis_count], 0..) |axis, index|
                values[index] = @intFromFloat(@round(axis.default * 65536));
        }

        _ = ft.FT_Set_Var_Design_Coordinates(
            face.face,
            @intCast(face.axis_count),
            &values,
        );
    }

    face.size = size;

    if (face.fixed) {
        const index = closestBitmap(face.face, size);
        const wanted: f32 = @floatFromInt(size);
        const actual: f32 = @floatFromInt(face.face.*.available_sizes[index].y_ppem);

        _ = ft.FT_Select_Size(face.face, @intCast(index));
        face.unit = wanted / actual;
    } else {
        _ = ft.FT_Set_Char_Size(face.face, 0, size, 72, 72);
        face.unit = 1;
    }

    ft.hb_ft_font_changed(face.shaper);

    return face;
}

// The smallest bitmap that is at least as large as asked for scales down
// the best; failing that, the largest there is.
fn closestBitmap(face: ft.FT_Face, size: i32) usize {
    const sizes = face.*.available_sizes;
    const count: usize = @intCast(face.*.num_fixed_sizes);
    var best: usize = 0;

    for (0..count) |index| {
        const candidate = sizes[index].y_ppem;
        const current = sizes[best].y_ppem;
        const better = if (current < size)
            candidate > current
        else
            candidate >= size and candidate < current;
        if (better) best = index;
    }

    return best;
}

fn fixed16(value: i64) f32 {
    return @as(f32, @floatFromInt(value)) / 65536.0;
}

fn tag(letters: *const [4]u8) u32 {
    return std.mem.readInt(u32, letters, .big);
}
