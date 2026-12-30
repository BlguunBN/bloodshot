// Dilated 5-tap 4-axis aperture blade diffraction (mirrors `blades` in hdr_exposure.metal.inc).
// Uses explicit clamp-to-zero bilinear pixel sampling for exact Metal/Vulkan parity.
struct BladeParams {
    k: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> params: BladeParams;

fn load_zero(x: i32, y: i32, size: vec2i) -> vec4f {
    if (x < 0 || y < 0 || x >= size.x || y >= size.y) { return vec4f(0.0); }
    return textureLoad(src, vec2u(u32(x), u32(y)), 0);
}

fn sample_pixel_zero(pos: vec2f, size: vec2i) -> vec4f {
    let f = pos - vec2f(0.5);
    let i0 = vec2i(floor(f));
    let t = f - vec2f(i0);
    let a = mix(load_zero(i0.x, i0.y, size), load_zero(i0.x + 1, i0.y, size), t.x);
    let b = mix(load_zero(i0.x, i0.y + 1, size), load_zero(i0.x + 1, i0.y + 1, size), t.x);
    return mix(a, b, t.y);
}

@compute @workgroup_size(16, 16, 1)
fn aperture_blades(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let dst_size = textureDimensions(dst);
    if (p.x >= dst_size.x || p.y >= dst_size.y) { return; }
    let size = vec2i(textureDimensions(src));
    let pos = vec2f(p) + 0.5;
    let k = params.k;
    let axes = array<vec2f, 4>(
        vec2f(0.956305, 0.292372),
        vec2f(0.224951, 0.974370),
        vec2f(-0.731354, 0.681998),
        vec2f(1.0, 0.0),
    );
    var v = textureLoad(src, p, 0);
    for (var i: i32 = 0; i < 4; i = i + 1) {
        let d = axes[i] * k.x;
        let f = select(k.y, k.z, i == 3);
        let a = sample_pixel_zero(pos - d, size)[i] + sample_pixel_zero(pos + d, size)[i];
        let b = sample_pixel_zero(pos - 2.0 * d, size)[i] + sample_pixel_zero(pos + 2.0 * d, size)[i];
        v[i] = (v[i] + f * (a + f * b)) / (1.0 + 2.0 * f * (1.0 + f));
    }
    textureStore(dst, p, v);
}
