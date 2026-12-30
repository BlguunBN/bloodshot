// Separable paired-bilinear-tap Gaussian blur (mirrors `cinema_blur` in cinema.metal.inc).
// `taps` packs 24 vec4f = 48 (offset, weight) pairs in std140 (416 bytes total, matching BsCinemaBlurGpu).
struct BsCinemaBlurGpu {
    dir: vec4f,
    d: vec4u,
    taps: array<vec4f, 24>,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> u: BsCinemaBlurGpu;
@group(0) @binding(3) var lin_clamp: sampler;

@compute @workgroup_size(16, 16, 1)
fn cinema_blur(@builtin(global_invocation_id) id: vec3u) {
    let gid = id.xy;
    if (gid.x >= u.d.x || gid.y >= u.d.y) {
        return;
    }
    let inv_size = 1.0 / vec2f(f32(u.d.x), f32(u.d.y));
    let uv = (vec2f(gid) + 0.5) * inv_size;
    let dir = u.dir.xy * inv_size;
    var acc = textureSampleLevel(src, lin_clamp, uv, 0.0) * u.dir.z;
    let n = min(max(i32(u.dir.w), 0), 48);
    for (var i: i32 = 0; i < n; i = i + 1) {
        let pair4 = u.taps[u32(i) >> 1u];
        let off_w = select(pair4.xy, pair4.zw, (i & 1) != 0);
        let o = dir * off_w.x;
        acc += (textureSampleLevel(src, lin_clamp, uv + o, 0.0)
              + textureSampleLevel(src, lin_clamp, uv - o, 0.0)) * off_w.y;
    }
    textureStore(dst, gid, acc);
}
