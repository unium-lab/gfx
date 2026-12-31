const std = @import("std");
const vk = @import("vulkan");

const Gpu = @import("Gpu.zig");
const Instance = @import("../Instance.zig");
const ShaderSource = @import("../effects.zig").ShaderSource;

pub const Error = vk.DeviceProxy.CreateSamplerError ||
    vk.DeviceProxy.CreateDescriptorSetLayoutError ||
    vk.DeviceProxy.CreatePipelineLayoutError ||
    vk.DeviceProxy.CreateShaderModuleError ||
    vk.DeviceProxy.CreateGraphicsPipelinesError;

const rect_spirv align(@alignOf(u32)) = @embedFile("rect.spv").*;
const adjust_spirv align(@alignOf(u32)) = @embedFile("adjust.spv").*;
const blur_spirv align(@alignOf(u32)) = @embedFile("blur.spv").*;
const composite_spirv align(@alignOf(u32)) = @embedFile("composite.spv").*;
const quad_spirv align(@alignOf(u32)) = @embedFile("quad.spv").*;

pub const rect_binding = struct {
    pub const mask_atlas = 0;
    pub const color_atlas = 1;
    pub const picture = 2;
    pub const sampler = 3;
    pub const frame = 4;
};

/// The bindings of the set that every other shader reads, the ones given to
/// the canvas among them.
pub const pass_binding = struct {
    pub const source = 0;
    pub const sampler = 1;
    pub const params = 2;
};

pub const Blend = enum {
    // Mixed with what was there by the alpha of the blend constants.
    constant,
    none,
    over,
};

pub const Custom = enum {
    effect,
    material,
};

const Stage = struct {
    code: []const u32,
    entry: [*:0]const u8 = "fragment",
};

format: vk.Format,
sampler: vk.Sampler = .null,
rect_set: vk.DescriptorSetLayout = .null,
pass_set: vk.DescriptorSetLayout = .null,
rect_layout: vk.PipelineLayout = .null,
pass_layout: vk.PipelineLayout = .null,
rect: vk.Pipeline = .null,
adjust: vk.Pipeline = .null,
blur: vk.Pipeline = .null,
composite: vk.Pipeline = .null,

const Pipelines = @This();

pub fn init(gpu: *Gpu, format: vk.Format) Error!Pipelines {
    var self: Pipelines = .{ .format = format };
    errdefer self.deinit(gpu);

    // One sampler serves everything: images without smaller copies
    // have only the one level to take.
    self.sampler = try gpu.device.createSampler(&.{
        .mag_filter = .linear,
        .min_filter = .linear,
        .mipmap_mode = .linear,
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0,
        .anisotropy_enable = .false,
        .max_anisotropy = 1,
        .compare_enable = .false,
        .compare_op = .never,
        .min_lod = 0,
        .max_lod = vk.LOD_CLAMP_NONE,
        .border_color = .float_transparent_black,
        .unnormalized_coordinates = .false,
    }, null);

    const both: vk.ShaderStageFlags = .{
        .vertex = true,
        .fragment = true,
    };
    const fragment: vk.ShaderStageFlags = .{ .fragment = true };

    self.rect_set = try createSet(gpu, &.{
        binding(rect_binding.mask_atlas, .sampled_image, both),
        binding(rect_binding.color_atlas, .sampled_image, both),
        binding(rect_binding.picture, .sampled_image, fragment),
        binding(rect_binding.sampler, .sampler, fragment),
        binding(rect_binding.frame, .uniform_buffer, .{ .vertex = true }),
    });
    self.pass_set = try createSet(gpu, &.{
        binding(pass_binding.source, .sampled_image, fragment),
        binding(pass_binding.sampler, .sampler, fragment),
        binding(pass_binding.params, .uniform_buffer, both),
    });
    self.rect_layout = try createLayout(gpu, self.rect_set);
    self.pass_layout = try createLayout(gpu, self.pass_set);

    self.rect = try self.build(gpu, .{
        .fragment = .{ .code = words(&rect_spirv) },
        .layout = self.rect_layout,
        .blend = .over,
        .instanced = true,
    });

    return self;
}

pub fn deinit(self: *Pipelines, gpu: *Gpu) void {
    gpu.device.destroyPipeline(self.composite, null);
    gpu.device.destroyPipeline(self.blur, null);
    gpu.device.destroyPipeline(self.adjust, null);
    gpu.device.destroyPipeline(self.rect, null);
    gpu.device.destroyPipelineLayout(self.pass_layout, null);
    gpu.device.destroyPipelineLayout(self.rect_layout, null);
    gpu.device.destroyDescriptorSetLayout(self.pass_set, null);
    gpu.device.destroyDescriptorSetLayout(self.rect_set, null);
    gpu.device.destroySampler(self.sampler, null);
}

pub fn getAdjust(self: *Pipelines, gpu: *Gpu) Error!vk.Pipeline {
    if (self.adjust != .null) return self.adjust;

    self.adjust = try self.createCustom(gpu, .effect, .{
        .spirv = words(&adjust_spirv),
        .entry = "fragment",
    });

    return self.adjust;
}

pub fn getBlur(self: *Pipelines, gpu: *Gpu) Error!vk.Pipeline {
    if (self.blur != .null) return self.blur;

    self.blur = try self.build(gpu, .{
        .fragment = .{ .code = words(&blur_spirv) },
        .layout = self.pass_layout,
        .blend = .constant,
    });

    return self.blur;
}

pub fn getComposite(self: *Pipelines, gpu: *Gpu) Error!vk.Pipeline {
    if (self.composite != .null) return self.composite;

    self.composite = try self.build(gpu, .{
        .fragment = .{ .code = words(&composite_spirv) },
        .layout = self.pass_layout,
        .blend = .over,
    });

    return self.composite;
}

pub fn createCustom(
    self: *Pipelines,
    gpu: *Gpu,
    kind: Custom,
    source: ShaderSource,
) Error!vk.Pipeline {
    return self.build(gpu, .{
        .vertex = .{
            .code = words(&quad_spirv),
            .entry = @tagName(kind),
        },
        .fragment = .{
            .code = source.spirv,
            .entry = source.entry,
        },
        .layout = self.pass_layout,
        .blend = switch (kind) {
            .effect => .none,
            .material => .over,
        },
    });
}

fn createSet(
    gpu: *Gpu,
    bindings: []const vk.DescriptorSetLayoutBinding,
) Error!vk.DescriptorSetLayout {
    return gpu.device.createDescriptorSetLayout(&.{
        .flags = .{ .push_descriptor = true },
        .binding_count = @intCast(bindings.len),
        .p_bindings = bindings.ptr,
    }, null);
}

const Recipe = struct {
    // Without one, it is the entry `vertex` in the code of the fragment stage.
    vertex: ?Stage = null,
    fragment: Stage,
    layout: vk.PipelineLayout,
    blend: Blend,
    instanced: bool = false,
};

fn build(
    self: *const Pipelines,
    gpu: *Gpu,
    recipe: Recipe,
) Error!vk.Pipeline {
    const device = gpu.device;
    const fragment = try createModule(gpu, recipe.fragment.code);
    defer device.destroyShaderModule(fragment, null);

    const vertex_stage: Stage = recipe.vertex orelse .{
        .code = recipe.fragment.code,
        .entry = "vertex",
    };
    const vertex = try createModule(gpu, vertex_stage.code);
    defer device.destroyShaderModule(vertex, null);

    var vertex_input: vk.PipelineVertexInputStateCreateInfo = .{};

    if (recipe.instanced) {
        vertex_input = .{
            .vertex_binding_description_count = 1,
            .p_vertex_binding_descriptions = &.{.{
                .binding = 0,
                .stride = @sizeOf(Instance),
                .input_rate = .instance,
            }},
            .vertex_attribute_description_count = instance_attributes.len,
            .p_vertex_attribute_descriptions = &instance_attributes,
        };
    }

    const added: vk.BlendFactor, const kept: vk.BlendFactor = switch (recipe.blend) {
        .constant => .{ .constant_alpha, .one_minus_constant_alpha },
        .none, .over => .{ .one, .one_minus_src_alpha },
    };
    const attachment: vk.PipelineColorBlendAttachmentState = .{
        .blend_enable = .fromBool(recipe.blend != .none),
        .src_color_blend_factor = added,
        .dst_color_blend_factor = kept,
        .color_blend_op = .add,
        .src_alpha_blend_factor = added,
        .dst_alpha_blend_factor = kept,
        .alpha_blend_op = .add,
        .color_write_mask = .{
            .r = true,
            .g = true,
            .b = true,
            .a = true,
        },
    };
    const dynamic = [_]vk.DynamicState{
        .viewport,
        .scissor,
        .blend_constants,
    };
    const dynamic_count: u32 = if (recipe.blend == .constant) 3 else 2;

    var pipeline: vk.Pipeline = .null;

    _ = try device.createGraphicsPipelines(.null, &.{.{
        .p_next = &vk.PipelineRenderingCreateInfo{
            .view_mask = 0,
            .color_attachment_count = 1,
            .p_color_attachment_formats = &.{self.format},
            .depth_attachment_format = .undefined,
            .stencil_attachment_format = .undefined,
        },
        .stage_count = 2,
        .p_stages = &.{
            .{
                .stage = .{ .vertex = true },
                .module = vertex,
                .p_name = vertex_stage.entry,
            },
            .{
                .stage = .{ .fragment = true },
                .module = fragment,
                .p_name = recipe.fragment.entry,
            },
        },
        .p_vertex_input_state = &vertex_input,
        .p_input_assembly_state = &.{
            .topology = .triangle_strip,
            .primitive_restart_enable = .false,
        },
        .p_viewport_state = &.{
            .viewport_count = 1,
            .scissor_count = 1,
        },
        .p_rasterization_state = &.{
            .depth_clamp_enable = .false,
            .rasterizer_discard_enable = .false,
            .polygon_mode = .fill,
            .cull_mode = .{},
            .front_face = .counter_clockwise,
            .depth_bias_enable = .false,
            .depth_bias_constant_factor = 0,
            .depth_bias_clamp = 0,
            .depth_bias_slope_factor = 0,
            .line_width = 1,
        },
        .p_multisample_state = &.{
            .rasterization_samples = .{ .@"1" = true },
            .sample_shading_enable = .false,
            .min_sample_shading = 0,
            .alpha_to_coverage_enable = .false,
            .alpha_to_one_enable = .false,
        },
        .p_color_blend_state = &.{
            .logic_op_enable = .false,
            .logic_op = .copy,
            .attachment_count = 1,
            .p_attachments = &.{attachment},
            .blend_constants = .{ 0, 0, 0, 0 },
        },
        .p_dynamic_state = &.{
            .dynamic_state_count = dynamic_count,
            .p_dynamic_states = &dynamic,
        },
        .layout = recipe.layout,
        .subpass = 0,
        .base_pipeline_index = 0,
    }}, null, @ptrCast(&pipeline));

    return pipeline;
}

const instance_attributes = attributes: {
    const fields = @typeInfo(Instance).@"struct";
    const count = fields.field_names.len;
    var described: [count]vk.VertexInputAttributeDescription = undefined;

    for (fields.field_names, fields.field_types, 0..) |name, Field, location| {
        described[location] = .{
            .location = location,
            .binding = 0,
            .format = switch (Field) {
                f32 => .r32_sfloat,
                Instance.Kind => .r32_uint,
                [4]f32 => .r32g32b32a32_sfloat,
                [4]u8 => .r8g8b8a8_unorm,
                else => @compileError("no vertex format for " ++ name),
            },
            .offset = @offsetOf(Instance, name),
        };
    }

    break :attributes described;
};

fn binding(
    number: u32,
    kind: vk.DescriptorType,
    stages: vk.ShaderStageFlags,
) vk.DescriptorSetLayoutBinding {
    return .{
        .binding = number,
        .descriptor_type = kind,
        .descriptor_count = 1,
        .stage_flags = stages,
    };
}

fn createLayout(
    gpu: *Gpu,
    set: vk.DescriptorSetLayout,
) Error!vk.PipelineLayout {
    return gpu.device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set},
    }, null);
}

fn createModule(gpu: *Gpu, code: []const u32) Error!vk.ShaderModule {
    return gpu.device.createShaderModule(&.{
        .code_size = code.len * @sizeOf(u32),
        .p_code = code.ptr,
    }, null);
}

fn words(bytes: []align(@alignOf(u32)) const u8) []const u32 {
    return std.mem.bytesAsSlice(u32, bytes);
}
