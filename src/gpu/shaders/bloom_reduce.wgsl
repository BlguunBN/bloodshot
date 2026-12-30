// Dual-Kawase downsample (mirrors `bloom_reduce` in src/mac/shaders/bloom.metal.inc).
@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var bilinear: sampler;

@compute @workgroup_size(16, 16, 1)
fn bloom_reduce(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let size = textureDimensions(dst);
    if (p.x >= size.x || p.y >= size.y) {
        return;
    }
    let uv = (vec2f(p) + 0.5) / vec2f(size);
    let d = 1.0 / vec2f(textureDimensions(src));
    let e = vec2f(d.x, -d.y);
    var v = 4.0 * textureSampleLevel(src, bilinear, uv, 0.0);
    v += textureSampleLevel(src, bilinear, uv + d, 0.0) + textureSampleLevel(src, bilinear, uv - d, 0.0);
    v += textureSampleLevel(src, bilinear, uv + e, 0.0) + textureSampleLevel(src, bilinear, uv - e, 0.0);
    textureStore(dst, p, v * 0.125);
}
