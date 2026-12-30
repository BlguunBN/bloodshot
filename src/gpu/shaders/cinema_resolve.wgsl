// CinemaGrade final resolve (mirrors `cinema_resolve` in src/mac/shaders/cinema.metal.inc
// and `src/mac/shaders/hdr_film.metal.inc`).
// Writes tight packed BGRA8 (`u32` little-endian: B | G<<8 | R<<16 | A<<24) into `dst_bgra`
// so both Metal and Vulkan 1.3 work without optional BGRA8 storage-image extensions.
// Bindings (group 0):
//   0: src sampled 2D texture (Bgra8UnormSrgb for display, Rgba16Float/Rgba32Float for linear)
//   1: bloom sampled 2D texture (Rgba16Float pyramid/quarter or Rgba32Float optical PSF)
//   2: hal sampled 2D texture (Rgba16Float tail or Rgba32Float aperture moments)
//   3: dst_bgra storage buffer (read_write array<u32>, width * height words)
//   4: ink sampled 2D texture (Bgra8UnormSrgb/Rgba16Float title overlay; 0 when none)
//   5: spikes sampled 2D texture (Rgba16Float aperture diffraction)
//   6: tooth sampled 2D texture (Rgba16Float baked print tooth)
//   7: p uniform buffer (BsCinemaGpu, 192 bytes)
//   8: lin_clamp sampler (linear, clamp-to-edge)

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
@group(0) @binding(1) var bloom: texture_2d<f32>;
@group(0) @binding(2) var hal: texture_2d<f32>;
@group(0) @binding(3) var<storage, read_write> dst_bgra: array<u32>;
@group(0) @binding(4) var ink: texture_2d<f32>;
@group(0) @binding(5) var spikes: texture_2d<f32>;
@group(0) @binding(6) var tooth: texture_2d<f32>;
@group(0) @binding(7) var<uniform> p: BsCinemaGpu;
@group(0) @binding(8) var lin_clamp: sampler;

fn cn_nonfin(v: f32) -> bool {
    return (bitcast<u32>(v) & 0x7fffffffu) >= 0x7f800000u;
}
fn cn_nonfin3(v: vec3f) -> vec3<bool> {
    return (bitcast<vec3u>(v) & vec3u(0x7fffffffu)) >= vec3u(0x7f800000u);
}
fn cn_fin3(v: vec3f) -> vec3f {
    return select(v, vec3f(0.0), cn_nonfin3(v));
}
fn cn_fin4(v: vec4f) -> vec4f {
    let bad = (bitcast<vec4u>(v) & vec4u(0x7fffffffu)) >= vec4u(0x7f800000u);
    return select(v, vec4f(0.0), bad);
}

fn sf_to_srgb(c_in: vec3f) -> vec3f {
    let c = clamp(c_in, vec3f(0.0), vec3f(1.0));
    return select(1.055 * pow(max(c, vec3f(0.0)), vec3f(1.0 / 2.4)) - 0.055,
                  c * 12.92, c <= vec3f(0.0031308));
}
fn cn_to_srgb(c: vec3f) -> vec3f {
    return sf_to_srgb(cn_fin3(c));
}

fn cn_hash(x_in: u32) -> u32 {
    var x = x_in;
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}
fn cn_rand(pt: vec2u, seed: u32) -> f32 {
    return f32(cn_hash(pt.x + cn_hash(pt.y + seed)) >> 8u) * (1.0 / 16777216.0);
}
fn cn_grain(gid: vec2u, seed: u32) -> f32 {
    let s0 = cn_hash(seed);
    let fine = cn_rand(gid, s0) + cn_rand(gid, s0 ^ 0x9E3779B9u) - 1.0;
    let s1 = s0 ^ 0x85EBCA6Bu;
    let clump = cn_rand(gid, s1) + cn_rand(gid + vec2u(1u, 0u), s1)
              + cn_rand(gid + vec2u(0u, 1u), s1) + cn_rand(gid + vec2u(1u, 1u), s1);
    return fine * 0.75 + (clump * 0.5 - 1.0) * 1.05;
}
fn cn_qnoise(pt: vec2f, seed: u32) -> f32 {
    let fl = floor(pt);
    var f = pt - fl;
    f = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    let c = vec2u(vec2i(fl) + vec2i(1048576));
    let hy0 = cn_hash(c.y + seed);
    let hy1 = cn_hash(c.y + 1u + seed);
    let a = mix(f32(cn_hash(c.x + hy0) >> 8u), f32(cn_hash(c.x + 1u + hy0) >> 8u), f.x);
    let b = mix(f32(cn_hash(c.x + hy1) >> 8u), f32(cn_hash(c.x + 1u + hy1) >> 8u), f.x);
    let vr = 1.0 - 2.0 * f * (1.0 - f);
    return (mix(a, b, f.y) * (1.0 / 16777216.0) - 0.5) * inverseSqrt(vr.x * vr.y);
}
fn cn_cloud(pt: vec2f, seed: u32) -> f32 {
    let shift = vec2f(cn_rand(vec2u(17u, 53u), seed), cn_rand(vec2u(97u, 131u), seed)) * 256.0;
    let q1 = vec2f(0.9238795 * pt.x + 0.3826834 * pt.y,
                   -0.3826834 * pt.x + 0.9238795 * pt.y) + shift;
    let q2 = vec2f(0.7986355 * pt.x - 0.6018150 * pt.y,
                   0.6018150 * pt.x + 0.7986355 * pt.y) * 0.52 + shift.yx + vec2f(31.7, 19.3);
    return (cn_qnoise(q1, seed) + 0.55 * cn_qnoise(q2, seed ^ 0x9E3779B9u)) * 1.3077;
}
fn cn_grain_rgb(gid: vec2u, width: f32, size_ref: f32, chroma: f32, seed: u32) -> vec3f {
    let gsize = max(max(size_ref, 1.0) * (width * (1.0 / 1920.0)), 0.75);
    let s = cn_hash(seed ^ 0x243F6A88u);
    let pt = (vec2f(gid) + 0.5) / gsize;
    let luma = cn_cloud(pt, s);
    if (chroma <= 0.0) { return vec3f(luma); }
    let rgb = vec3f(
        cn_cloud(pt + vec2f(17.3, 5.1), s ^ 0x85EBCA6Bu),
        cn_cloud(pt + vec2f(3.7, 29.9), s ^ 0xC2B2AE35u),
        cn_cloud(pt + vec2f(41.1, 13.7), s ^ 0x27D4EB2Fu),
    );
    let norm = inverseSqrt(max(1.0 - 2.0 * chroma * (1.0 - chroma), 0.25));
    let dye_wt = mix(vec3f(1.0), vec3f(1.06, 0.92, 1.12), chroma);
    return mix(vec3f(luma), rgb, chroma) * (norm * dye_wt);
}
fn cn_seed_tri(seed: u32, salt_a: u32, salt_b: u32) -> f32 {
    let a = f32(cn_hash(seed ^ salt_a) >> 8u) * (1.0 / 16777216.0);
    let b = f32(cn_hash(seed ^ salt_b) >> 8u) * (1.0 / 16777216.0);
    return a + b - 1.0;
}

fn agx(x_in: vec3f, slope: f32) -> vec3f {
    let inset = mat3x3f(
        vec3f(0.84247906, 0.04232824, 0.04237565),
        vec3f(0.07843360, 0.87846864, 0.07843360),
        vec3f(0.07922375, 0.07916613, 0.87914297),
    );
    let outset = mat3x3f(
        vec3f(1.196879, -0.05289685, -0.05297164),
        vec3f(-0.09802088, 1.151903, -0.09804345),
        vec3f(-0.09902974, -0.09896118, 1.151074),
    );
    var x = clamp((log2(max(inset * x_in, vec3f(1.0e-7))) + 12.47393) / 16.5, vec3f(0.0), vec3f(1.0));
    if (slope != 1.0) {
        x = clamp((x - 10.0 / 16.5) * slope + 10.0 / 16.5, vec3f(0.0), vec3f(1.0));
    }
    let x2 = x * x;
    let x4 = x2 * x2;
    x = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
    return pow(clamp(outset * x, vec3f(0.0), vec3f(1.0)), vec3f(2.2));
}

fn sensor_exposure(x_in: vec3f, ev: f32, shoulder: f32) -> vec3f {
    var x = x_in * exp2(ev);
    if (shoulder > 0.0) {
        let wells = max(x, vec3f(0.0)) * 0.25;
        x = mix(x, x * inverseSqrt(vec3f(1.0) + wells * wells), shoulder);
    }
    return x;
}

fn agx_ocio_hue(c: vec3f) -> f32 {
    let mx = max(c.r, max(c.g, c.b));
    let mn = min(c.r, min(c.g, c.b));
    let d = mx - mn;
    if (d <= 0.0) { return 0.0; }
    var h: f32;
    if (mx == c.r) { h = (c.g - c.b) / d; }
    else if (mx == c.g) { h = (c.b - c.r) / d + 2.0; }
    else { h = (c.r - c.g) / d + 4.0; }
    h *= 1.0 / 6.0;
    return select(h, h + 1.0, h < 0.0);
}

fn agx_ocio_curve(x: f32) -> f32 {
    let xp = 0.606060606;
    let yp = 0.489437090;
    let s = select(0.715198286, -0.565675607, x < xp);
    let t = max(2.4 * (x - xp) / s, 0.0);
    return s * (t / pow(1.0 + t * sqrt(t), 2.0 / 3.0)) + yp;
}

fn agx_ocio(x: vec3f, slope: f32) -> vec3f {
    let inset = mat3x3f(
        vec3f(0.544812996, 0.140415538, 0.088811903),
        vec3f(0.373796137, 0.754143246, 0.178885106),
        vec3f(0.081390866, 0.105441215, 0.732302991),
    );
    let outset = mat3x3f(
        vec3f( 1.964894029, -0.299309079, -0.164356444),
        vec3f(-0.856007909,  1.326391892, -0.238207402),
        vec3f(-0.108886120, -0.027082813,  1.402563846),
    );
    let c = inset * max(x, vec3f(0.0));
    let pre_h = agx_ocio_hue(c);
    var l = (log2(max(c, vec3f(1.0e-10))) + 12.47393119) * (1.0 / 16.5);
    if (slope != 1.0) { l = (l - (10.0 / 16.5)) * slope + (10.0 / 16.5); }
    l = clamp(l, vec3f(-10.0), vec3f(10.0));
    let sg = max(vec3f(agx_ocio_curve(l.r), agx_ocio_curve(l.g), agx_ocio_curve(l.b)), vec3f(0.0));
    var y = pow(sg, vec3f(2.4));
    let mx = max(y.r, max(y.g, y.b));
    let mn = min(y.r, min(y.g, y.b));
    let d = mx - mn;
    if (d > 1.0e-12 && mx > 0.0) {
        var post_h = agx_ocio_hue(y);
        let dh = post_h - pre_h;
        if (dh > 0.5) { post_h -= 1.0; }
        else if (dh < -0.5) { post_h += 1.0; }
        let h = fract(pre_h + 0.4 * (post_h - pre_h)) * 6.0;
        let hv = h + vec3f(0.0, 4.0, 2.0);
        let hm = hv - 6.0 * floor(hv / 6.0);
        let rgb = clamp(abs(hm - 3.0) - 1.0, vec3f(0.0), vec3f(1.0));
        y = vec3f(mn) + rgb * d;
    }
    y = outset * y;
    let y_mn = min(y.r, min(y.g, y.b));
    if (y_mn < 0.0) {
        let lum_w = vec3f(0.21035114, 0.64979777, 0.13985109);
        var Y = dot(y, lum_w);
        Y = mix(2.0 * Y - y_mn, Y, select(0.0, clamp(pow(max(Y, 0.0), 0.08), 0.0, 1.0), Y > 0.0));
        let yo = y - y_mn;
        var Yn = dot(yo, lum_w);
        Yn = mix(2.0 * Yn, Yn, select(0.0, clamp(pow(max(Yn, 0.0), 0.08), 0.0, 1.0), Yn > 0.0));
        y = yo * select(1.0, Y / max(Yn, 1.0e-12), Yn > Y);
    }
    return clamp(y, vec3f(0.0), vec3f(1.0));
}

fn negative_spread(uv: vec2f, size: vec2f, centre: vec3f, amount: f32) -> vec3f {
    let a = min(0.76, 0.51 * size.y / 1080.0) / size;
    let b = vec2f(a.x, -a.y);
    let halo = textureSampleLevel(src, lin_clamp, uv + a, 0.0).rgb
             + textureSampleLevel(src, lin_clamp, uv - a, 0.0).rgb
             + textureSampleLevel(src, lin_clamp, uv + b, 0.0).rgb
             + textureSampleLevel(src, lin_clamp, uv - b, 0.0).rgb;
    return mix(centre, halo * 0.25, amount);
}

fn cn_sample_lin(uv: vec2f) -> vec3f {
    let v = textureSampleLevel(src, lin_clamp, uv, 0.0).rgb;
    return clamp(cn_fin3(v), vec3f(-65504.0), vec3f(65504.0));
}

fn cn_mtf_soften(uv: vec2f, size: vec2f, centre: vec3f, sigma: f32) -> vec3f {
    let step_px = max(1.0, sigma * 0.85);
    let w1 = exp(-0.5 * (step_px * step_px) / (sigma * sigma));
    if (w1 < 1.0e-5) { return centre; }
    let w2 = w1 * w1;
    let dx = vec2f(step_px / size.x, 0.0);
    let dy = vec2f(0.0, step_px / size.y);
    var acc = centre + (cn_sample_lin(uv + dx) + cn_sample_lin(uv - dx)
                      + cn_sample_lin(uv + dy) + cn_sample_lin(uv - dy)) * w1;
    var wsum = 1.0 + 4.0 * w1;
    if (w2 >= 1.0e-5) {
        acc += (cn_sample_lin(uv + dx + dy) + cn_sample_lin(uv + dx - dy)
              + cn_sample_lin(uv - dx + dy) + cn_sample_lin(uv - dx - dy)) * w2;
        wsum += 4.0 * w2;
    }
    if (sigma > 1.8) {
        let w3 = (w2 * w2) * smoothstep(1.8, 2.6, sigma);
        acc += (cn_sample_lin(uv + 2.0 * dx) + cn_sample_lin(uv - 2.0 * dx)
              + cn_sample_lin(uv + 2.0 * dy) + cn_sample_lin(uv - 2.0 * dy)) * w3;
        wsum += 4.0 * w3;
    }
    return acc / wsum;
}

fn cn_subtractive_dye(exposed: vec3f, amount: f32) -> vec3f {
    let ep = max(exposed, vec3f(0.0));
    let mx = max(ep.r, max(ep.g, ep.b));
    let mn = min(ep.r, min(ep.g, ep.b));
    let chroma = select(0.0, (mx - mn) / mx, mx > 1.0e-5);
    let hi_keep = 1.0 / (1.0 + max(mx - 1.5, 0.0) * 0.25);
    let density = max(1.0 - amount * chroma * chroma * hi_keep * 0.72, 0.35);
    return exposed * density;
}

fn cn_print_chemistry(neg: vec3f, print_warmth: f32, toe_lift: f32, toe_warmth: f32) -> vec3f {
    var c = neg;
    if (print_warmth != 0.0) {
        let y = dot(c, vec3f(0.2126, 0.7152, 0.0722));
        let hw = smoothstep(0.02, 0.38, y) * (1.0 - 0.25 * smoothstep(0.82, 1.0, y));
        let gain = select(
            vec3f(1.0 + 0.14 * print_warmth, 1.0 - 0.025 * print_warmth, 1.0 - 0.13 * print_warmth),
            vec3f(1.0 + 0.14 * print_warmth, 1.0 + 0.03 * print_warmth, 1.0 - 0.17 * print_warmth),
            print_warmth > 0.0,
        );
        c = clamp(c * mix(vec3f(1.0), gain, hw), vec3f(0.0), vec3f(1.0));
    }
    if (toe_lift > 0.0) {
        let y = dot(c, vec3f(0.2126, 0.7152, 0.0722));
        let lift_lin = select(pow((toe_lift + 0.055) / 1.055, 2.4), toe_lift * (1.0 / 12.92), toe_lift <= 0.04045);
        let toe = exp(-y * 16.0);
        let tint = select(
            vec3f(max(1.0 + 0.36 * toe_warmth, 0.25), 1.0 - 0.10 * toe_warmth, 1.0 - 0.34 * toe_warmth),
            vec3f(1.0 + 0.28 * toe_warmth, 1.0 + 0.14 * toe_warmth, max(1.0 - 0.42 * toe_warmth, 0.25)),
            toe_warmth >= 0.0,
        );
        c = clamp(c * mix(vec3f(1.0), tint, toe * 0.45) + tint * (lift_lin * toe), vec3f(0.0), vec3f(1.0));
    }
    return c;
}

fn pupil_reflection(pt: vec2f, axis: vec2f, radius: f32, softness: f32) -> f32 {
    let q = pt / radius;
    let h = length(q + axis * (0.09 * dot(q, axis)));
    let rim = (h - 0.92) / softness;
    let cover = 1.0 - smoothstep(0.64, 1.0 + softness, h);
    let cut = 1.0 - smoothstep(0.73, 1.1 + softness, length(q - 0.21 * axis));
    return cut * (cover * (0.44 + 0.18 * h) + 0.36 * exp(-rim * rim));
}

fn coated_lens(m: vec4f, uv: vec2f, size: vec2f, veil: f32, coating: f32) -> vec3f {
    if (m.w <= 0.0) { return vec3f(0.0); }
    let pitch = 1080.0 / size.y;
    let pt = (uv - 0.5) * size * pitch;
    let c = m.xy * (pitch / m.w);
    let rms = sqrt(max(0.0, m.z * (pitch * pitch / m.w) - dot(c, c)));
    let flux = m.w * pitch * pitch;
    let energy = flux / (flux + 1.3);
    let compact = 1.0 / (1.0 + 0.014 * rms);
    let axis = c / max(1.0, length(c));
    let r = length(pt - c);
    let wash = 0.88 * exp(-r / (158.0 + 0.51 * rms)) + 0.20 * exp(-r / 586.0);
    var light = veil * wash * (0.53 + 0.47 * smoothstep(50.0, 15000.0, flux)) * vec3f(1.0, 0.49, 0.19);
    let a = 0.16 * rms;
    let blur = 0.09 + 0.23 * (1.0 - compact);
    var ghosts = vec3f(0.043, 0.51, 0.69) * pupil_reflection(pt + 0.78 * c, axis, 34.0 + a, blur);
    ghosts += vec3f(0.081, 0.14, 0.53) * pupil_reflection(pt + 0.86 * c, axis, 51.0 + a, blur + 0.12);
    ghosts += vec3f(0.45, 0.15, 0.036) * pupil_reflection(pt + 1.51 * c, axis, 92.0 + a, blur + 0.39);
    ghosts += vec3f(0.61, 0.071, 0.025) * pupil_reflection(pt + 0.27 * c, axis, 16.0 + 0.52 * a, blur + 0.17);
    ghosts += vec3f(0.94, 0.52, 0.16) * pupil_reflection(pt - 0.39 * c, axis, 7.0 + 0.26 * a, blur + 0.16);
    ghosts += vec3f(0.09, 0.35, 0.21) * pupil_reflection(pt + 2.01 * c, axis, 28.0 + a, blur + 0.16);
    light += coating * (0.52 + 0.92 * compact) * ghosts;
    return energy * light;
}

fn release_print(view_c: vec3f) -> vec3f {
    let y = dot(view_c, vec3f(0.2126, 0.7152, 0.0722));
    var x = y + (view_c - y) * (1.04 + 0.10 * (1.0 - y));
    x *= 0.86 + 0.18 * smoothstep(0.024, 0.405, y);
    let red = clamp(2.7 * (x.r - max(x.b, x.g)), 0.0, 1.0);
    x *= mix(vec3f(1.0), vec3f(1.05, 0.78, 0.86), red);
    let toe = exp(-y * 13.0);
    x *= mix(vec3f(1.0), vec3f(0.83, 0.965, 1.12), toe);
    x += vec3f(0.00118, 0.00171, 0.00370) * toe;
    let paper = vec3f(1.0, 0.976, 0.903);
    let sx = clamp(x, vec3f(0.0), vec3f(1.0));
    return mix(sx, paper * sx, smoothstep(0.47, 0.995, y));
}

fn aperture_psf(uv: vec2f, stretch_in: f32, size: vec2f, stock: f32, stellar: bool) -> vec3f {
    let d = textureSampleLevel(spikes, lin_clamp, uv, 0.0);
    var radiance = dot(d.rgb, vec3f(0.11)) * vec3f(1.0, 0.64, 0.33);
    radiance += d.a * (0.083 * stretch_in) * vec3f(1.0, 0.44, 0.19);
    let m = textureLoad(hal, vec2u(0u, 0u), 0);
    if (m.w <= 0.0) { return radiance; }
    let scale = 1080.0 / size.y;
    let centroid = m.xy / m.w;
    let variance = max(0.0, m.z / m.w - dot(centroid, centroid));
    let pitch2 = select(1.0, scale * scale, stellar);
    let flux = m.w * pitch2;
    let concentration = exp(-variance * pitch2 / 83.0) * flux / (flux + mix(27.0, 2.6, stock));
    let bundle = stock * (1.0 - concentration) * exp(-m.w * scale * scale / 31000.0);
    radiance += bundle * (dot(d.rgb, vec3f(1.09)) * vec3f(1.0, 0.77, 0.53) + d.a * vec3f(0.37, 0.64, 0.96));
    if (concentration < 0.0001) { return radiance; }
    let pt = (uv - 0.5) * size;
    let delta = (pt - centroid) * scale;
    let r = length(delta);
    let core = 132.0 / (1.0 + 0.044 * r * r) * exp(-r * 0.017);
    let skirt = 0.48 * exp(-r * 0.013);
    var point = vec3f(1.0, 0.67, 0.34) * core + vec3f(1.0, 0.41, 0.16) * skirt;
    let normals = array<vec2f, 3>(
        vec2f(0.956305, 0.292372),
        vec2f(0.224951, 0.974370),
        vec2f(-0.731354, 0.681998),
    );
    let w = 1.26 + 0.003 * r;
    let blade = select(1.0, w / length(vec2f(w, 0.016 * r)), stellar);
    var line = vec3f(0.0);
    for (var i: i32 = 0; i < 3; i = i + 1) {
        let nm = normals[i];
        let across = dot(delta, vec2f(-nm.y, nm.x));
        let ray = across * blade / w;
        let spectrum = ray * vec3f(0.90, 1.0, 1.1225);
        line += 1.0 / (vec3f(1.0) + spectrum * spectrum);
        let offset = (abs(across) - r * vec3f(0.0159, 0.0137, 0.0118)) * blade / (0.83 + 0.0014 * r);
        line += stock * 0.27 * exp(-offset * offset);
    }
    point += vec3f(1.0, 0.71, 0.48) * line * blade * 4.4 * exp(-r * (0.015 - stock * 0.003));
    let width = 1.0 + 0.0019 * r;
    let cylinder = select(1.0, width / length(vec2f(width, 0.055 * delta.x)), stellar);
    let stretch = stretch_in * cylinder;
    if (stock > 0.0) {
        let u = (delta.y + vec3f(-0.0026, 0.0, 0.0026) * delta.x) * cylinder / width;
        point += stock * vec3f(0.43, 0.67, 0.95) * stretch * exp(-abs(delta.x) * 0.0038) / (vec3f(1.0) + u * u);
        point += stock * vec3f(1.0, 0.40, 0.09) * exp(-r * 0.0087) * 0.21;
    }
    let f = delta.y * cylinder / (1.3 + 0.002 * r);
    point += vec3f(1.0, 0.51, 0.25) * stretch * 0.56 * exp(-abs(delta.x) * 0.0056) / (1.0 + f * f);
    let a = length(pt + 0.72 * centroid) * scale / 30.0;
    let b = length(pt + 1.36 * centroid) * scale / 58.0;
    let c = length(pt - 0.38 * centroid) * scale / 8.0;
    point += (1.0 - stock) * (vec3f(0.028, 0.058, 0.052) * exp(-a * a)
                            + vec3f(0.014, 0.004, 0.002) * exp(-b * b)
                            + vec3f(0.028, 0.008, 0.004) * exp(-c * c));
    return radiance + point * concentration;
}

@compute @workgroup_size(16, 16, 1)
fn cinema_resolve(@builtin(global_invocation_id) id: vec3u) {
    let gid = id.xy;
    let W = p.d.x;
    let H = p.d.y;
    if (gid.x >= W || gid.y >= H) {
        return;
    }
    let is_linear = p.d.w != 0u;
    let use_tooth = p.optics.w > 0.0;
    let size = vec2f(f32(W), f32(H));
    let uv = (vec2f(gid) + 0.5) / size;
    let asp = p.pos.z;
    let dc = (uv - 0.5) * vec2f(asp, 1.0);
    let r2 = dot(dc, dc) / (0.25 * (asp * asp + 1.0));
    var sample_uv = uv;
    var warped = false;
    if (is_linear) {
        let k1 = p.film1.x;
        if (k1 != 0.0) {
            let overscan = select(1.0, 1.0 / (1.0 - k1), k1 < 0.0);
            sample_uv = 0.5 + (uv - 0.5) * ((1.0 - k1 * r2) * overscan);
            warped = true;
        }
        if (p.film2.z > 0.0 && p.d.z != 0u) {
            let amp = p.film2.z * (size.x * (1.0 / 1920.0));
            let wpx = vec2f(cn_seed_tri(p.d.z, 0xA511E9B3u, 0x63D83595u),
                            cn_seed_tri(p.d.z, 0xD1B54A35u, 0x94D049BBu)) * amp;
            sample_uv += wpx / size;
            warped = true;
        }
    }
    var c0 = select(cn_fin4(textureLoad(src, gid, 0)),
                    cn_fin4(textureSampleLevel(src, lin_clamp, sample_uv, 0.0)),
                    warped);
    let optical = is_linear && p.camera.x > 0.5;
    if (is_linear && !optical) {
        c0 = vec4f(clamp(c0.rgb, vec3f(-65504.0), vec3f(65504.0)), c0.a);
    }
    let stock = select(vec4f(0.0), p.stock, is_linear);
    var col = c0.rgb;
    if (stock.w > 0.0) {
        let sp = negative_spread(sample_uv, size, col, stock.w);
        col = select(clamp(sp, vec3f(-65504.0), vec3f(65504.0)), col, cn_nonfin3(sp));
    }
    if (is_linear && (p.film0.z > 0.0 || p.film0.w > 0.0)) {
        let sigma = (p.film0.z + p.film0.w * r2) * (size.x * (1.0 / 1920.0));
        if (sigma > 0.01) {
            col = cn_mtf_soften(sample_uv, size, col, sigma);
        }
    }
    if (p.optics.x > 0.0) {
        let radial = dc / max(length(dc), 1.0e-6);
        let tangent = vec2f(-radial.y, radial.x) * smoothstep(0.88, 1.0, sqrt(r2));
        let off = mix(radial * r2, tangent, stock.x) * p.optics.x / size;
        if (off.x != 0.0 || off.y != 0.0) {
            let sr = textureSampleLevel(src, lin_clamp, sample_uv - off, 0.0).r;
            let sb = textureSampleLevel(src, lin_clamp, sample_uv + off, 0.0).b;
            if (!cn_nonfin(sr)) { col.r += clamp(sr, -65504.0, 65504.0) - c0.r; }
            if (!cn_nonfin(sb)) { col.b += clamp(sb, -65504.0, 65504.0) - c0.b; }
            col = max(col, vec3f(0.0));
        }
    }
    if (p.amb.r > 0.0 || p.amb.g > 0.0 || p.amb.b > 0.0) {
        let ad = (uv - p.pos.xy) * vec2f(asp, 1.0);
        let a = p.amb.rgb * exp(-dot(ad, ad) * p.amb.w);
        col += a * (vec3f(1.0) - clamp(col, vec3f(0.0), vec3f(1.0)));
    }
    let q_denom = 4.0 * vec2f(f32(p.q.x), f32(p.q.y));
    let quv = select((vec2f(gid) + 0.5) / q_denom, sample_uv * size / q_denom, warped);
    if (optical) {
        let sharp = 1.0 - clamp(p.camera.y, 0.0, 1.0);
        let base_b = select(cn_fin3(textureLoad(bloom, gid, 0).rgb),
                            cn_fin3(textureSampleLevel(bloom, lin_clamp, sample_uv, 0.0).rgb),
                            warped);
        col = base_b + sharp * (col - c0.rgb);
    } else if (p.pos.w >= 1.0) {
        let b_dim = 2.0 * vec2f(textureDimensions(bloom));
        let half_uv = select((vec2f(gid) + 0.5) / b_dim, sample_uv * size / b_dim, warped);
        let light = cn_fin4(textureSampleLevel(bloom, lin_clamp, half_uv, 0.0));
        var red = mix(vec3f(1.0, 0.095, 0.035), vec3f(1.0, 0.025, 0.009), stock.x);
        if (is_linear && p.film2.y > 0.0) {
            red = mix(red, vec3f(1.0, 0.14, 0.028), p.film2.y * 0.55);
        }
        let stain = select(mix(light.a, 0.3 * light.a + 0.7 * light.r, stock.x), light.a, p.look.z > 0.0);
        col += light.rgb * p.bloom.z + red * (stain * p.bloom.w);
    } else if (p.bloom.z > 0.0 || p.bloom.w > 0.0) {
        let tail4 = cn_fin4(textureSampleLevel(hal, lin_clamp, quv, 0.0));
        let tail = tail4.rgb;
        col += mix(cn_fin3(textureSampleLevel(bloom, lin_clamp, quv, 0.0).rgb), tail, 0.45) * p.bloom.z;
        let hstain = select(dot(tail, vec3f(0.55, 0.35, 0.10)), tail4.a, p.look.z > 0.0);
        col += vec3f(1.0, 0.26, 0.08) * (hstain * p.bloom.w);
    }
    if (is_linear && !optical && p.pos.w >= 1.0) {
        if (p.look.w > 0.0) {
            col += cn_fin3(aperture_psf(sample_uv, p.pos.w - 1.0, size, stock.x, p.q.z != 0u)) * p.look.w;
        }
        if (stock.y + stock.z > 0.0) {
            col += cn_fin3(coated_lens(textureLoad(hal, vec2u(0u, 0u), 0), sample_uv, size, stock.y, stock.z));
        }
    }
    if (p.optics.y > 0.0) {
        let v = 1.0 / (1.0 + p.optics.y * r2);
        col *= v * v;
    }
    var title_mask = 0.0;
    let rgb_grain = p.film0.x > 0.0 || p.film0.y > 0.0;
    if (is_linear) {
        let ink_dim = textureDimensions(ink);
        let ink_p = min(gid, ink_dim - vec2u(1u));
        let title = cn_fin4(textureLoad(ink, ink_p, 0));
        title_mask = title.a * select(stock.x, 1.0, rgb_grain);
        var exposed = select(clamp(cn_fin3(col), vec3f(-65504.0), vec3f(65504.0)),
                             sensor_exposure(cn_fin3(col), p.camera.z, p.camera.w),
                             optical);
        if (p.film2.w > 0.0 && p.d.z != 0u) {
            let fg = max(1.0 + cn_seed_tri(p.d.z, 0x3C6EF372u, 0xBB67AE85u) * p.film2.w, 0.5);
            exposed *= fg;
        }
        if (p.film1.w > 0.0) {
            exposed = cn_subtractive_dye(exposed, p.film1.w);
        }
        var negative = select(agx(exposed, p.look.x), agx_ocio(exposed, p.look.x), p.look.y > 0.5);
        if (stock.x > 0.0) {
            negative = mix(negative, release_print(negative), stock.x);
        }
        if (p.film2.x != 0.0 || p.film1.y > 0.0) {
            negative = cn_print_chemistry(negative, p.film2.x, p.film1.y, p.film1.z);
        }
        col = title.rgb + negative * (1.0 - title.a);
        c0.a = 1.0;
    }
    var e = cn_to_srgb(col);
    if (use_tooth) {
        let sp = textureLoad(tooth, gid, 0).rg;
        e *= 1.0 - 0.24 * p.optics.w * (1.0 - sp.x);
        e += 0.025 * p.optics.w * sp.y * (vec3f(1.0) - e);
    }
    if (p.optics.z > 0.0) {
        let L = dot(e, vec3f(0.2126, 0.7152, 0.0722));
        if (rgb_grain) {
            let shadow_in = smoothstep(0.0, 0.14, L);
            let hi_out = 1.0 - smoothstep(0.45, 1.0, L);
            let l2 = L * L;
            let dye_w = shadow_in * (0.20 + 0.80 * hi_out) * (1.0 - l2 * l2) * (1.0 - title_mask);
            e += cn_grain_rgb(gid, size.x, p.film0.x, p.film0.y, p.d.z) * (p.optics.z * dye_w);
        } else {
            var wgt = (1.0 - L * L) * (0.4 + 0.6 * smoothstep(0.0, 0.2, L));
            let dye = sqrt(clamp(4.0 * L * (1.0 - L), 0.0, 1.0)) * smoothstep(0.015, 0.19, L);
            wgt = mix(wgt, dye, stock.x) * (1.0 - title_mask);
            e += cn_grain(gid, p.d.z) * p.optics.z * wgt;
        }
    }
    let raw_d = vec3f(
        cn_rand(gid, 0x51ED270Bu) - cn_rand(gid, 0xB5297A4Du),
        cn_rand(gid, 0x68E31DA4u) - cn_rand(gid, 0x1B873593u),
        cn_rand(gid, 0xA24BAED4u) - cn_rand(gid, 0x9E3779B1u),
    );
    let chroma = max(e.r, max(e.g, e.b)) - min(e.r, min(e.g, e.b));
    let delta = mix(vec3f(raw_d.x), raw_d, smoothstep(1.0e-4, 1.0 / 255.0, chroma));
    let v = clamp(e, vec3f(0.0), vec3f(1.0)) * 255.0;
    let o = clamp(floor(v + delta * clamp(min(v, vec3f(255.0) - v), vec3f(0.0), vec3f(1.0)) + 0.5), vec3f(0.0), vec3f(255.0));
    let a8 = u32(clamp(floor(c0.a * 255.0 + 0.5), 0.0, 255.0));
    let r8 = u32(o.x);
    let g8 = u32(o.y);
    let b8 = u32(o.z);
    dst_bgra[gid.y * W + gid.x] = b8 | (g8 << 8u) | (r8 << 16u) | (a8 << 24u);
}
