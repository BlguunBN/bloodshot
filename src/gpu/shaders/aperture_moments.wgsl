// Deterministic 16x16 workgroup reduction of specular first/second moments
// (mirrors `aperture_moments` in hdr_exposure.metal.inc).
struct MomentParams {
    first: vec4u,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba32float, write>;
@group(0) @binding(2) var<uniform> params: MomentParams;

var<workgroup> tile: array<vec4f, 256>;

fn he_fin4(v: vec4f) -> vec4f {
    let bad = (bitcast<vec4u>(v) & vec4u(0x7fffffffu)) >= vec4u(0x7f800000u);
    return select(v, vec4f(0.0), bad);
}

@compute @workgroup_size(16, 16, 1)
fn aperture_moments(
    @builtin(global_invocation_id) id: vec3u,
    @builtin(local_invocation_index) lane: u32,
    @builtin(workgroup_id) group: vec3u,
) {
    var v = vec4f(0.0);
    let size = textureDimensions(src);
    let first = params.first.x;
    if (id.x < size.x && id.y < size.y) {
        v = he_fin4(textureLoad(src, id.xy, 0));
        if (first != 0u) {
            let c = clamp(v.rgb, vec3f(0.0), vec3f(1.0e6));
            let e0 = select(max(0.0, dot(c, vec3f(0.38, 0.52, 0.1)) - 4.0), max(0.0, v.w), first == 2u);
            let energy = min(e0, 65504.0);
            let q = vec2f(id.xy) + 0.5 - 0.5 * vec2f(size);
            v = energy * vec4f(q, dot(q, q), 1.0);
        }
    }
    tile[lane] = v;
    var n: u32 = 128u;
    loop {
        if (n == 0u) { break; }
        workgroupBarrier();
        if (lane < n) {
            tile[lane] = tile[lane] + tile[lane + n];
        }
        n = n >> 1u;
    }
    if (lane == 0u) {
        textureStore(dst, group.xy, tile[0]);
    }
}
