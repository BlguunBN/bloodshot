// Static print-tooth lattice bake (mirrors `cinema_tooth_bake` in cinema.metal.inc).
@group(0) @binding(0) var dst: texture_storage_2d<rgba16float, write>;

fn cn_hash(x_in: u32) -> u32 {
    var x = x_in;
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}

fn cn_rand(p: vec2u, seed: u32) -> f32 {
    return f32(cn_hash(p.x + cn_hash(p.y + seed)) >> 8u) * (1.0 / 16777216.0);
}

fn cn_vnoise(p: vec2f, seed: u32) -> f32 {
    let i = floor(p);
    var f = p - i;
    f = f * f * (3.0 - 2.0 * f);
    let c = vec2u(vec2i(i) + vec2i(8192));
    let a = mix(cn_rand(c, seed), cn_rand(c + vec2u(1u, 0u), seed), f.x);
    let b = mix(cn_rand(c + vec2u(0u, 1u), seed), cn_rand(c + vec2u(1u, 1u), seed), f.x);
    return mix(a, b, f.y);
}

fn cn_tooth(p: vec2f, seed: u32) -> f32 {
    var n = vec3f(0.0);
    for (var ch: u32 = 0u; ch < 3u; ch = ch + 1u) {
        let s = cn_hash(seed * 3u + ch + 1u);
        let v = (cn_vnoise(p, s) + 0.5 * cn_vnoise(p * 2.0 + vec2f(7.31), s ^ 0x68E31DA4u)) * (1.0 / 1.5);
        if (ch == 0u) { n.x = v; } else if (ch == 1u) { n.y = v; } else { n.z = v; }
    }
    return 0.5 + (dot(n, vec3f(0.2126, 0.7152, 0.0722)) - 0.5) * 0.7;
}

@compute @workgroup_size(16, 16, 1)
fn cinema_tooth_bake(@builtin(global_invocation_id) id: vec3u) {
    let gid = id.xy;
    let size = textureDimensions(dst);
    if (gid.x >= size.x || gid.y >= size.y) {
        return;
    }
    let tp = (vec2f(gid) + 0.5) * (0.425 * 1080.0 / f32(size.y));
    let speck = clamp(4.0 * cn_tooth(tp, 4u) - 1.1, 0.0, 1.0);
    let paper = clamp(2.6 - 4.0 * cn_tooth(tp, 9u), 0.0, 1.0);
    textureStore(dst, gid, vec4f(speck, paper, 0.0, 0.0));
}
