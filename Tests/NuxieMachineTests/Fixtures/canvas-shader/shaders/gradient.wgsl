struct Uniforms {
    params: vec4<f32>,
};
@group(0) @binding(0) var<uniform> u: Uniforms;

@vertex
fn vs_main(@builtin(vertex_index) idx: u32) -> @builtin(position) vec4<f32> {
    var pts = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0)
    );
    return vec4<f32>(pts[idx], 0.0, 1.0);
}

@fragment
fn fs_main(@builtin(position) frag: vec4<f32>) -> @location(0) vec4<f32> {
    let t = u.params.x * u.params.y;
    let uv = frag.xy / (256.0 * u.params.w);
    let wave = 0.5 + 0.5 * cos(vec3<f32>(0.0, 2.0, 4.0) + t + uv.xyx * 3.0);
    let color = mix(vec3<f32>(0.08, 0.09, 0.16), wave, u.params.z);
    return vec4<f32>(color, 1.0);
}
