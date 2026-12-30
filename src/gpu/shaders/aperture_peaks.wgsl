// Half-resolution specular highlight binning (mirrors `peaks` in hdr_exposure.metal.inc).
struct PeaksParams {
    stellar: vec4u,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> params: PeaksParams;

fn he_fin4(v: vec4f) -> vec4f {
    let bad = (bitcast<vec4u>(v) & vec4u(0x7fffffffu)) >= vec4u(0x7f800000u);
    return select(v, vec4f(0.0), bad);
}

@compute @workgroup_size(16, 16, 1)
fn aperture_peaks(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let dst_size = textureDimensions(dst);
    if (p.x >= dst_size.x || p.y >= dst_size.y) { return; }
    let size = textureDimensions(src);
    let stellar = params.stellar.x != 0u;
    var a = 0.0;
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let q = 2u * p + vec2u(i & 1u, i >> 1u);
        if (q.x >= size.x || q.y >= size.y) { continue; }
        let s = he_fin4(textureLoad(src, q, 0));
        if (stellar) {
            a += clamp(s.w, 0.0, 262016.0);
        } else {
            let c = clamp(s.rgb, vec3f(0.0), vec3f(262020.0));
            let l = max(c.r, max(c.g, c.b));
            a += max(l - 4.0, 0.0) * smoothstep(4.0, 10.0, l);
        }
    }
    textureStore(dst, p, vec4f(min(a * 0.25, 65504.0)));
}
