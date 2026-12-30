// Dual-Kawase upsample with optional horizontal anamorphic wings
// (mirrors `bloom_expand` in src/mac/shaders/bloom.metal.inc).
struct ExpandParams {
    k: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var detail: texture_2d<f32>;
@group(0) @binding(3) var<uniform> params: ExpandParams;
@group(0) @binding(4) var bilinear: sampler;

@compute @workgroup_size(16, 16, 1)
fn bloom_expand(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let size = textureDimensions(dst);
    if (p.x >= size.x || p.y >= size.y) {
        return;
    }
    let k = params.k;
    let uv = (vec2f(p) + 0.5) / vec2f(size);
    let d = 0.5 / vec2f(textureDimensions(src));
    let e = vec2f(d.x, -d.y);
    let x = vec2f(2.0 * d.x, 0.0);
    let y = vec2f(0.0, 2.0 * d.y);
    var v = textureSampleLevel(src, bilinear, uv + d, 0.0) + textureSampleLevel(src, bilinear, uv - d, 0.0)
          + textureSampleLevel(src, bilinear, uv + e, 0.0) + textureSampleLevel(src, bilinear, uv - e, 0.0);
    v = (2.0 * v + textureSampleLevel(src, bilinear, uv + x, 0.0) + textureSampleLevel(src, bilinear, uv - x, 0.0)
                 + textureSampleLevel(src, bilinear, uv + y, 0.0) + textureSampleLevel(src, bilinear, uv - y, 0.0)) / 12.0;
    if (k.y > 0.0) {
        var wings = vec3f(0.0);
        for (var j: i32 = 1; j <= 4; j = j + 1) {
            let off = x * (f32(j) * (0.65 + 0.25 * k.y));
            wings += (5.0 - f32(j)) * (textureSampleLevel(src, bilinear, uv + off, 0.0).rgb
                                     + textureSampleLevel(src, bilinear, uv - off, 0.0).rgb);
        }
        let rgb = mix(v.rgb, wings * 0.05, k.y / (k.y + 2.0));
        v = vec4f(rgb, v.a);
    }
    let w = vec4f(k.x * 0.71, k.x * 0.71, k.x * 0.71, k.z * k.w);
    textureStore(dst, p, mix(textureLoad(detail, p, 0), v, w));
}
