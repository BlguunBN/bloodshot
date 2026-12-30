// Dual-Kawase HDR bloom bright-pass (single-source WGSL for Metal and Vulkan 1.3).
// Mirrors `bloom_extract` in src/mac/shaders/bloom.metal.inc.
// Bindings (group 0, identical slot numbers on Vulkan and Metal):
//   0: src sampled 2D texture (sRGB-decoded or linear RGBA16F/RGBA32F)
//   1: dst storage 2D texture (rgba16float, write)
//   2: key uniform buffer (32 bytes: b = {th, knee, linear, sep_hal}, h = {hth, hknee, 0, 0})

struct BloomKey {
    b: vec4f,
    h: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba16float, write>;
@group(0) @binding(2) var<uniform> key: BloomKey;

fn bl_nonfin(v: f32) -> bool {
    return (bitcast<u32>(v) & 0x7fffffffu) >= 0x7f800000u;
}

fn bl_finite_pos(v: vec3f) -> vec3f {
    let bad = (bitcast<vec3u>(v) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
    return max(select(v, vec3f(0.0), bad), vec3f(0.0));
}

@compute @workgroup_size(16, 16, 1)
fn bloom_extract(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let dst_size = textureDimensions(dst);
    if (p.x >= dst_size.x || p.y >= dst_size.y) {
        return;
    }
    let k = key.b;
    if (bl_nonfin(k.x) || bl_nonfin(k.y)) {
        textureStore(dst, p, vec4f(0.0));
        return;
    }
    let th = max(k.x, 0.0);
    let knee = min(max(k.y, 0.0), 1.0e18);
    let denom = 4.0 * knee;
    let sep_hal = k.w > 0.0 && !bl_nonfin(key.h.x) && !bl_nonfin(key.h.y);
    let hth = select(0.0, max(key.h.x, 0.0), sep_hal);
    let hknee = select(0.0, min(max(key.h.y, 0.0), 1.0e18), sep_hal);
    let hdenom = 4.0 * hknee;
    let src_size = textureDimensions(src);
    let last = src_size - vec2u(1u);
    var sum = vec3f(0.0);
    var hsum = vec3f(0.0);
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let q = min(2u * p + vec2u(i & 1u, i >> 1u), last);
        let c = min(bl_finite_pos(textureLoad(src, q, 0).rgb), vec3f(262016.0));
        let peak = max(c.r, max(c.g, c.b));
        let lift = select(1.0 + 2.0 * peak * peak, 1.0, k.z > 0.0);
        let inv_peak = 1.0 / max(peak, 1.0e-5);
        let soft = clamp(peak - th + knee, 0.0, 2.0 * knee);
        let excess = max(peak - th, select(0.0, (soft * soft) / denom, denom > 0.0));
        sum += c * (excess * inv_peak) * lift;
        if (sep_hal) {
            let hsoft = clamp(peak - hth + hknee, 0.0, 2.0 * hknee);
            let hexcess = max(peak - hth, select(0.0, (hsoft * hsoft) / hdenom, hdenom > 0.0));
            hsum += c * (hexcess * inv_peak) * lift;
        }
    }
    let light = min(sum * 0.25, vec3f(65504.0));
    let hlight = select(light, min(hsum * 0.25, vec3f(65504.0)), sep_hal);
    textureStore(dst, p, vec4f(light, min(dot(hlight, vec3f(0.65, 0.27, 0.08)), 65504.0)));
}
