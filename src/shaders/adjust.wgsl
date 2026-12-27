struct Params {
    // The rows of the matrix that a premultiplied color is multiplied by.
    rows: array<vec4f, 4>,
}

@group(0) @binding(0) var source: texture_2d<f32>;
@group(0) @binding(1) var bilinear: sampler;
@group(0) @binding(2) var<uniform> params: Params;

@fragment
fn fragment(@location(0) at: vec2f) -> @location(0) vec4f {
    let color = textureSampleLevel(source, bilinear, at, 0.0);
    let adjusted = vec3f(
        dot(params.rows[0], color),
        dot(params.rows[1], color),
        dot(params.rows[2], color),
    );

    return vec4f(clamp(adjusted, vec3f(0.0), vec3f(color.a)), color.a);
}
