// Pre-comp layer compositor with Catmull-Rom 9-tap bicubic resampling and all 9 blend modes
// (mirrors `layer_comp` / `ly_blend` in src/mac/layer_msl_mac.m).
// `frame` is tight packed BGRA8 (`u32` little-endian: B | G<<8 | R<<16 | A<<24).
struct BsLayerGpu {
    m: vec4f,
    at: vec4f,
    op: vec4f,
    valid: vec4f,
    d: vec4u,
    s: vec4u,
    roi: vec4u,
}

@group(0) @binding(0) var lay: texture_2d<f32>;
@group(0) @binding(1) var<storage, read_write> frame: array<u32>;
@group(0) @binding(2) var<uniform> p: BsLayerGpu;
@group(0) @binding(3) var lin_clamp: sampler;

fn sf_to_lin(c: vec3f) -> vec3f {
    return select(pow((c + 0.055) / 1.055, vec3f(2.4)), c / 12.92, c <= vec3f(0.04045));
}
fn sf_to_srgb(c_in: vec3f) -> vec3f {
    let c = clamp(c_in, vec3f(0.0), vec3f(1.0));
    return select(1.055 * pow(max(c, vec3f(0.0)), vec3f(1.0 / 2.4)) - 0.055,
                  c * 12.92, c <= vec3f(0.0031308));
}
fn bs_ign(px: vec2f) -> f32 {
    return fract(52.9829189 * fract(0.06711056 * px.x + 0.00583715 * px.y));
}
fn bs_pcg(v: u32) -> u32 {
    let s = v * 747796405u + 2891336453u;
    let w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
fn bs_tpdf(g: vec2u) -> f32 {
    let white = f32(bs_pcg(bs_pcg(g.x) + g.y) >> 8u) * (1.0 / 16777216.0);
    return bs_ign(vec2f(f32(g.x), f32(g.y))) - white;
}

fn ly_sample_cr(sp: vec2f, size: vec2f) -> vec4f {
    let t1 = floor(sp - 0.5) + 0.5;
    let f = sp - t1;
    let w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    let w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    let w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    let w3 = f * f * (-0.5 + 0.5 * f);
    let w12 = w1 + w2;
    let t12 = (t1 + w2 / w12) / size;
    let t0 = (t1 - 1.0) / size;
    let t3 = (t1 + 2.0) / size;
    var r = vec4f(0.0);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t0.x, t0.y), 0.0) * (w0.x * w0.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t12.x, t0.y), 0.0) * (w12.x * w0.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t3.x, t0.y), 0.0) * (w3.x * w0.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t0.x, t12.y), 0.0) * (w0.x * w12.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t12.x, t12.y), 0.0) * (w12.x * w12.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t3.x, t12.y), 0.0) * (w3.x * w12.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t0.x, t3.y), 0.0) * (w0.x * w3.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t12.x, t3.y), 0.0) * (w12.x * w3.y);
    r += textureSampleLevel(lay, lin_clamp, vec2f(t3.x, t3.y), 0.0) * (w3.x * w3.y);
    return r;
}

fn ly_blend(mode: u32, s: vec4f, d: vec3f, da: f32) -> vec3f {
    if (da == 0.0) { return s.rgb; }
    if (mode == 4u) { return s.rgb + d; }
    let outside = s.rgb * (1.0 - da) + d * (1.0 - s.a);
    let x = s.rgb * da;
    let y = d * s.a;
    if (mode == 1u) { return outside + s.rgb * d; }
    if (mode == 5u) { return outside + abs(y - x); }
    if (mode == 7u) { return outside + min(y, x); }
    if (mode == 8u) { return outside + max(y, x); }
    let b = clamp(d / da, vec3f(0.0), vec3f(1.0));
    let ink = clamp(s.rgb / s.a, vec3f(0.0), vec3f(1.0));
    var blend: vec3f;
    if (mode == 2u) {
        blend = b + ink - b * ink;
    } else if (mode == 3u) {
        blend = select(1.0 - 2.0 * (1.0 - b) * (1.0 - ink), 2.0 * b * ink, b <= vec3f(0.5));
    } else {
        let curve = select(sqrt(b), ((16.0 * b - 12.0) * b + 4.0) * b, b <= vec3f(0.25));
        blend = b + (2.0 * ink - 1.0) * select(curve - b, b * (1.0 - b), ink <= vec3f(0.5));
    }
    return outside + (s.a * da) * blend;
}

fn ly_at(q: vec2u) -> vec4f {
    let o = vec2f(q) + 0.5 - p.at.zw;
    let sp = p.at.xy + vec2f(p.m.x * o.x + p.m.y * o.y, p.m.z * o.x + p.m.w * o.y);
    if (!(sp.x >= p.valid.x && sp.y >= p.valid.y && sp.x < p.valid.z && sp.y < p.valid.w)) {
        return vec4f(0.0);
    }
    let size = vec2f(f32(p.d.x), f32(p.d.y));
    if (p.op.z > 0.5) {
        return textureLoad(lay, vec2u(sp), 0);
    }
    var L: vec4f;
    if (p.op.y > 0.5) {
        L = textureSampleLevel(lay, lin_clamp, sp / size, 0.0);
    } else {
        L = ly_sample_cr(sp, size);
    }
    let inside = min(min(sp.x, size.x - sp.x), min(sp.y, size.y - sp.y));
    L *= clamp(inside * p.op.w + 0.5, 0.0, 1.0);
    return L;
}

@compute @workgroup_size(16, 16, 1)
fn layer_comp(@builtin(global_invocation_id) id: vec3u) {
    let q = id.xy + p.d.zw;
    if (q.x >= p.d.x || q.y >= p.d.y) { return; }
    let blended = p.s.y != 0u;
    var L = ly_at(q);
    if (!blended) {
        L = clamp(L, vec4f(0.0), vec4f(1.0)) * p.op.x;
        if (L.a <= 0.0 && L.r <= 0.0 && L.g <= 0.0 && L.b <= 0.0) { return; }
    } else {
        L = vec4f(max(L.rgb, vec3f(0.0)), clamp(L.a, 0.0, 1.0)) * p.op.x;
        if (L.a <= 0.0 && (p.s.y != 4u || (L.r <= 0.0 && L.g <= 0.0 && L.b <= 0.0))) { return; }
    }
    let idx = q.y * p.s.x + q.x;
    var col = L.rgb;
    var a = L.a;
    if (blended || L.a < 1.0) {
        let raw = frame[idx];
        let d8_b = f32(raw & 0xffu) * (1.0 / 255.0);
        let d8_g = f32((raw >> 8u) & 0xffu) * (1.0 / 255.0);
        let d8_r = f32((raw >> 16u) & 0xffu) * (1.0 / 255.0);
        let d8_a = f32((raw >> 24u) & 0xffu) * (1.0 / 255.0);
        let d_lin = sf_to_lin(vec3f(d8_r, d8_g, d8_b));
        if (blended) {
            col = ly_blend(p.s.y, L, d_lin, d8_a);
        } else {
            col = L.rgb + d_lin * (1.0 - L.a);
        }
        a = L.a + d8_a * (1.0 - L.a);
    }
    let delta = select(0.0, bs_tpdf(q), p.op.y > 0.5);
    let e = clamp(floor(sf_to_srgb(col) * 255.0 + delta + 0.5), vec3f(0.0), vec3f(255.0));
    let a8 = u32(clamp(floor(clamp(a, 0.0, 1.0) * 255.0 + 0.5), 0.0, 255.0));
    frame[idx] = u32(e.z) | (u32(e.y) << 8u) | (u32(e.x) << 16u) | (a8 << 24u);
}
