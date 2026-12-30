// Separable paired-bilinear-tap layer blur (mirrors `layer_blur` in src/mac/layer_msl_mac.m).
// `taps` packs 32 vec4f = 64 (offset, weight) pairs (544 bytes total).
struct LayerBlurGpu {
    dir: vec4f,
    d: vec4u,
    taps: array<vec4f, 32>,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> u: LayerBlurGpu;
@group(0) @binding(3) var lin_clamp: sampler;

@compute @workgroup_size(16, 16, 1)
fn layer_blur(@builtin(global_invocation_id) id: vec3u) {
    let q = id.xy + u.d.zw;
    if (q.x >= u.d.x || q.y >= u.d.y) { return; }
    let size = vec2f(f32(u.d.x), f32(u.d.y));
    let uv = (vec2f(q) + 0.5) / size;
    let dir = u.dir.xy / size;
    var acc = textureSampleLevel(src, lin_clamp, uv, 0.0) * u.dir.z;
    let n = min(max(i32(u.dir.w), 0), 64);
    for (var i: i32 = 0; i < n; i = i + 1) {
        let pair4 = u.taps[u32(i) >> 1u];
        let off_w = select(pair4.xy, pair4.zw, (i & 1) != 0);
        let o = dir * off_w.x;
        acc += (textureSampleLevel(src, lin_clamp, uv + o, 0.0)
              + textureSampleLevel(src, lin_clamp, uv - o, 0.0)) * off_w.y;
    }
    textureStore(dst, q, acc);
}
