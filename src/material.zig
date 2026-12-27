const max_shader_params = @import("effects.zig").max_shader_params;

pub const Material = enum(u32) { _ };

/// The fragment stage of a Vulkan 1.3 SPIR-V shader, starting at `entry`.
pub const MaterialSource = struct {
    spirv: []const u32,
    entry: [:0]const u8 = "main",
    blur: f32 = 0,
    reach: f32 = 0,
};

pub const MaterialFill = struct {
    material: Material,
    params: []const [4]f32 = &.{},
};

pub const MaterialPass = struct {
    material: Material,
    params: [max_shader_params][4]f32,
    rect: [4]f32,
    radii: [4]f32,
    clip: [4]f32,
    clip_radii: [4]f32,
    region: [4]f32,
    scale: f32,
};
