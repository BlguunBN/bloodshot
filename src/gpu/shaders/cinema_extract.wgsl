// Quarter-resolution 4x4 Karis-weighted bright-pass (mirrors `cinema_extract` in cinema.metal.inc).
struct BsCinemaGpu {
    bloom: vec4f,
    optics: vec4f,
    amb: vec4f,
    pos: vec4f,
    stock: vec4f,
    look: vec4f,
    d: vec4u,
    q: vec4u,
    film0: vec4f,
    film1: vec4f,
    film2: vec4f,
    camera: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> p: BsCinemaGpu;
@group(0) @binding(3) var lin_clamp: sampler;

fn cn_nonfin(v: f32) -> bool {
    return (bitcast<u32>(v) & 0x7fffffffu) >= 0x7f800000u;
}

fn cn_fin3(v: vec3f) -> vec3f {
    let bad = (bitcast<vec3u>(v) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
    return select(v, vec3f(0.0), bad);
}

fn cn_bright(c: vec3f, th: f32, knee: f32, inv_knee4: f32) -> vec3f {
    let m = max(c.r, max(c.g, c.b));
    let soft0 = clamp(m - th + knee, 0.0, 2.0 * knee);
    let soft = soft0 * soft0 * inv_knee4;
    return c * (max(soft, m - th) / max(m, 1.0e-5));
}

@compute @workgroup_size(16, 16, 1)
fn cinema_extract(@builtin(global_invocation_id) id: vec3u) {
    let gid = id.xy;
    if (gid.x >= p.q.x || gid.y >= p.q.y) {
        return;
    }
    if (cn_nonfin(p.bloom.x) || cn_nonfin(p.bloom.y)) {
        textureStore(dst, gid, vec4f(0.0, 0.0, 0.0, 1.0));
        return;
    }
    let inv_size = 1.0 / vec2f(f32(p.d.x), f32(p.d.y));
    let uv0 = (vec2f(gid) * 4.0 + 0.5) * inv_size;
    let th = max(p.bloom.x, 0.0);
    let knee = min(max(p.bloom.y, 0.0), 1.0e18);
    let inv_knee4 = 1.0 / (4.0 * knee + 1.0e-5);
    let sep_hal = p.look.z > 0.0 && !cn_nonfin(p.look.z);
    let hth = select(0.0, max(p.look.z, 0.0), sep_hal);
    let hknee_raw = bitcast<f32>(p.q.w);
    let hknee = select(0.0, min(max(hknee_raw, 0.0), 1.0e18), sep_hal && !cn_nonfin(hknee_raw));
    let inv_hknee4 = 1.0 / (4.0 * hknee + 1.0e-5);
    var acc = vec3f(0.0);
    var wsum = 0.0;
    var hacc = vec3f(0.0);
    var hwsum = 0.0;
    for (var y: i32 = 0; y < 4; y = y + 1) {
        let vy = uv0.y + f32(y) * inv_size.y;
        for (var x: i32 = 0; x < 4; x = x + 1) {
            let raw = textureSampleLevel(src, lin_clamp, vec2f(uv0.x + f32(x) * inv_size.x, vy), 0.0).rgb;
            let s = min(max(cn_fin3(raw), vec3f(0.0)), vec3f(65504.0));
            let b = cn_bright(s, th, knee, inv_knee4);
            let w = 1.0 / (1.0 + max(b.r, max(b.g, b.b)));
            acc += b * w;
            wsum += w;
            if (sep_hal) {
                let hb = cn_bright(s, hth, hknee, inv_hknee4);
                let hw = 1.0 / (1.0 + max(hb.r, max(hb.g, hb.b)));
                hacc += hb * hw;
                hwsum += hw;
            }
        }
    }
    let hval = select(1.0, min(dot(min(hacc / max(hwsum, 1.0e-5), vec3f(65504.0)), vec3f(0.55, 0.35, 0.10)), 65504.0), sep_hal);
    textureStore(dst, gid, vec4f(min(acc / max(wsum, 1.0e-5), vec3f(65504.0)), hval));
}
