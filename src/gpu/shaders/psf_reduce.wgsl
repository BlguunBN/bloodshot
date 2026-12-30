// Radiometric B8/B9 separable PSF reduction in float32
// (mirrors `psf_reduce` in src/mac/shaders/bloom_optics.metal.inc).
struct PsfParams {
    k: vec4f,
}

@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var dst: texture_storage_2d<rgba32float, write>;
@group(0) @binding(2) var<uniform> params: PsfParams;

const PSF_BINOMIAL: array<f32, 9> = array<f32, 9>(1.0, 8.0, 28.0, 56.0, 70.0, 56.0, 28.0, 8.0, 1.0);
const PSF_B9: array<f32, 5> = array<f32, 5>(1.0, 9.0, 36.0, 84.0, 126.0);

fn psf_reflect(i: i32, n: i32) -> u32 {
    var a = select(i, -1 - i, i < 0);
    if (a >= 2 * n) {
        a = a % (2 * n);
    }
    return u32(select(2 * n - 1 - a, a, a < n));
}

fn psf_read(p_in: vec2u, axis: u32, i: i32, n: i32) -> vec3f {
    var p = p_in;
    let r = psf_reflect(i, n);
    if (axis == 0u) { p.x = r; } else { p.y = r; }
    let c = textureLoad(src, p, 0).rgb;
    let bad = (bitcast<vec3u>(c) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
    return select(c, vec3f(0.0), bad);
}

@compute @workgroup_size(16, 16, 1)
fn psf_reduce(@builtin(global_invocation_id) gid: vec3u) {
    let p = gid.xy;
    let dst_size = textureDimensions(dst);
    if (p.x >= dst_size.x || p.y >= dst_size.y) {
        return;
    }
    let axis = u32(params.k.x);
    let src_size = textureDimensions(src);
    let n = i32(select(src_size.x, src_size.y, axis != 0u));
    let m = (n + 1) / 2;
    let j = i32(select(p.x, p.y, axis != 0u));
    var v = vec3f(0.0);
    if ((n & 1) == 0) {
        for (var i: i32 = 0; i < 5; i = i + 1) {
            v += PSF_B9[i] * (psf_read(p, axis, 2 * j - 4 + i, n) + psf_read(p, axis, 2 * j + 5 - i, n));
        }
        v *= 1.0 / 512.0;
    } else {
        var left = psf_read(p, axis, 2 * j - 5, n);
        var mid = psf_read(p, axis, 2 * j - 4, n);
        for (var i: i32 = 0; i < 9; i = i + 1) {
            let right = psf_read(p, axis, 2 * j - 3 + i, n);
            v += PSF_BINOMIAL[i] * (f32(j) * left + f32(m) * mid + f32(m - 1 - j) * right);
            left = mid;
            mid = right;
        }
        v *= 1.0 / f32(256 * n);
    }
    textureStore(dst, p, vec4f(v, 1.0));
}
