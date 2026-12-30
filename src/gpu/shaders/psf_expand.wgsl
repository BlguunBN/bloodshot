// Radiometric B8/B9 separable PSF expansion in float32 (flux-preserving transpose of psf_reduce).
// Mirrors `psf_expand` in src/mac/shaders/bloom_optics.metal.inc.
struct PsfParams {
    k: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba32float, write>;
@group(0) @binding(2) var detail: texture_2d<f32>;
@group(0) @binding(3) var<uniform> params: PsfParams;

const PSF_BINOMIAL: array<f32, 9> = array<f32, 9>(1.0, 8.0, 28.0, 56.0, 70.0, 56.0, 28.0, 8.0, 1.0);
const PSF_B9_UP: array<f32, 5> = array<f32, 5>(9.0, 84.0, 126.0, 36.0, 1.0);

fn psf_reflect(i: i32, n: i32) -> u32 {
    var a = select(i, -1 - i, i < 0);
    if (a >= 2 * n) {
        a = a % (2 * n);
    }
    return u32(select(2 * n - 1 - a, a, a < n));
}

fn psf_read_src(p_in: vec2u, axis: u32, i: i32, n: i32) -> vec3f {
    var p = p_in;
    let r = psf_reflect(i, n);
    if (axis == 0u) { p.x = r; } else { p.y = r; }
    let c = textureLoad(src, p, 0).rgb;
    let bad = (bitcast<vec3u>(c) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
    return select(c, vec3f(0.0), bad);
}

fn psf_read_detail(p_in: vec2u, axis: u32, i: i32, n: i32) -> vec3f {
    var p = p_in;
    let r = psf_reflect(i, n);
    if (axis == 0u) { p.x = r; } else { p.y = r; }
    let c = textureLoad(detail, p, 0).rgb;
    let bad = (bitcast<vec3u>(c) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
    return select(c, vec3f(0.0), bad);
}

@compute @workgroup_size(16, 16, 1)
fn psf_expand(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let dst_size = textureDimensions(dst);
    if (p.x >= dst_size.x || p.y >= dst_size.y) {
        return;
    }
    let k = params.k;
    let axis = u32(k.x);
    let n = i32(select(dst_size.x, dst_size.y, axis != 0u));
    let m = (n + 1) / 2;
    let j = i32(select(p.x, p.y, axis != 0u));
    var v = vec3f(0.0);
    if ((n & 1) == 0) {
        for (var i: i32 = -2; i <= 2; i = i + 1) {
            let off = select(i, -i, (j & 1) != 0);
            v += PSF_B9_UP[2 + i] * psf_read_src(p, axis, j / 2 + off, m);
        }
    } else {
        for (var i: i32 = 0; i < 9; i = i + 1) {
            let q = psf_reflect(j - 4 + i, n);
            var sp = p;
            let qh = q / 2u;
            if (axis == 0u) { sp.x = qh; } else { sp.y = qh; }
            var t = textureLoad(src, sp, 0).rgb;
            if ((q & 1u) != 0u) {
                let qn = qh + 1u;
                if (axis == 0u) { sp.x = qn; } else { sp.y = qn; }
                t = mix(t, textureLoad(src, sp, 0).rgb, f32(qn) / f32(m));
            }
            v += PSF_BINOMIAL[i] * t;
        }
    }
    v *= 1.0 / 256.0;
    if (k.y < 1.0) {
        v = mix(textureLoad(detail, p, 0).rgb, v, k.y);
    }
    if (k.z > 0.0) {
        v = mix(psf_read_detail(p, axis, j, n), v, k.z);
    }
    textureStore(dst, p, vec4f(v, 1.0));
}
