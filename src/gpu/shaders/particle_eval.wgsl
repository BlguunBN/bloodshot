// Stateless deterministic GPU particle evaluator (both analytic and piecewise-constant forced
// emitters with plane collisions and bounce/friction). Mirrors `src/mac/particle_eval.h` and
// `src/mac/particle_force.h` using exact 2x u32 (lo, hi) 64-bit arithmetic so it requires
// neither `shaderInt64` on Vulkan nor WGSL i64 extensions.
//
// Bindings (group 0):
//   0: out_inst storage buffer (read_write array<ParticleInst>, 64 bytes each)
//   1: params uniform buffer (32 bytes: camera vec4f, view vec4f; view.y = streak_s)
//   2: packet storage buffer (read array<u32>, 236 words = 944 bytes = ParticleGpuPacket)

struct ParticleInst {
    position_size: vec4f,
    velocity_rotation: vec4f,
    rgba: vec4f,
    index_lo: u32,
    index_hi: u32,
    age_s: f32,
    life_s: f32,
}

struct Params {
    camera: vec4f,
    view: vec4f,
}

@group(0) @binding(0) var<storage, read_write> out_inst: array<ParticleInst>;
@group(0) @binding(1) var<uniform> params: Params;
@group(0) @binding(2) var<storage, read> packet: array<u32>;

// Exact unsigned 64-bit arithmetic as vec2u(lo, hi).
fn u64_add(a: vec2u, b: vec2u) -> vec2u {
    let lo = a.x + b.x;
    let carry = select(0u, 1u, lo < a.x);
    return vec2u(lo, a.y + b.y + carry);
}

fn u64_sub(a: vec2u, b: vec2u) -> vec2u {
    let borrow = select(0u, 1u, a.x < b.x);
    return vec2u(a.x - b.x, a.y - b.y - borrow);
}

fn u64_lt(a: vec2u, b: vec2u) -> bool {
    return (a.y < b.y) || (a.y == b.y && a.x < b.x);
}

fn u64_le(a: vec2u, b: vec2u) -> bool {
    return !u64_lt(b, a);
}

fn u64_ge(a: vec2u, b: vec2u) -> bool {
    return !u64_lt(a, b);
}

fn u64_min(a: vec2u, b: vec2u) -> vec2u {
    return select(b, a, u64_lt(a, b));
}

fn u64_shr(a: vec2u, s: u32) -> vec2u {
    if (s == 0u) { return a; }
    if (s < 32u) { return vec2u((a.x >> s) | (a.y << (32u - s)), a.y >> s); }
    if (s < 64u) { return vec2u(a.y >> (s - 32u), 0u); }
    return vec2u(0u, 0u);
}

fn u32_mul_wide(a: u32, b: u32) -> vec2u {
    let a0 = a & 0xffffu;
    let a1 = a >> 16u;
    let b0 = b & 0xffffu;
    let b1 = b >> 16u;
    let p00 = a0 * b0;
    let p01 = a0 * b1;
    let p10 = a1 * b0;
    let p11 = a1 * b1;
    let mid = (p00 >> 16u) + (p01 & 0xffffu) + (p10 & 0xffffu);
    let lo = (p00 & 0xffffu) | (mid << 16u);
    let hi = p11 + (p01 >> 16u) + (p10 >> 16u) + (mid >> 16u);
    return vec2u(lo, hi);
}

fn u64_mul(a: vec2u, b: vec2u) -> vec2u {
    let p = u32_mul_wide(a.x, b.x);
    return vec2u(p.x, p.y + a.x * b.y + a.y * b.x);
}

fn u64_mul_high(a: vec2u, b: vec2u) -> vec2u {
    let ll = u32_mul_wide(a.x, b.x);
    let hl = u32_mul_wide(a.y, b.x);
    let lh = u32_mul_wide(a.x, b.y);
    let hh = u32_mul_wide(a.y, b.y);
    let t = u64_add(hl, vec2u(ll.y, 0u));
    let u = u64_add(lh, vec2u(t.x, 0u));
    return u64_add(u64_add(hh, vec2u(t.y, 0u)), vec2u(u.y, 0u));
}

// Unsigned 64-bit by 32-bit division (d > 0).
fn u64_div_u32(n: vec2u, d: u32) -> vec2u {
    let q_hi = n.y / d;
    var rem = n.y - q_hi * d;
    var q_lo = 0u;
    for (var bit: i32 = 31; bit >= 0; bit = bit - 1) {
        let carry = rem >> 31u;
        rem = (rem << 1u) | ((n.x >> u32(bit)) & 1u);
        if (carry != 0u || rem >= d) {
            rem = rem - d;
            q_lo = q_lo | (1u << u32(bit));
        }
    }
    return vec2u(q_lo, q_hi);
}

fn u64_to_f32(a: vec2u) -> f32 {
    return f32(a.y) * 4294967296.0 + f32(a.x);
}

fn pkt_u64(word: u32) -> vec2u {
    return vec2u(packet[word], packet[word + 1u]);
}

fn pkt_vec4(word: u32) -> vec4f {
    return vec4f(
        bitcast<f32>(packet[word]),
        bitcast<f32>(packet[word + 1u]),
        bitcast<f32>(packet[word + 2u]),
        bitcast<f32>(packet[word + 3u]),
    );
}

fn particle_word(seed: vec2u, i: vec2u) -> vec2u {
    let k0 = vec2u(0x7f4a7c15u, 0x9e3779b9u);
    let k1 = vec2u(0x1ce4e5b9u, 0xbf58476du);
    let k2 = vec2u(0x133111ebu, 0x94d049bbu);
    var z = u64_add(seed, u64_mul(u64_add(i, vec2u(1u, 0u)), k0));
    z = u64_mul(z ^ u64_shr(z, 30u), k1);
    z = u64_mul(z ^ u64_shr(z, 27u), k2);
    return z ^ u64_shr(z, 31u);
}

fn pu(w: vec2u) -> f32 {
    return f32(w.y >> 8u) * (1.0 / 16777216.0);
}

fn pv(w: vec2u) -> f32 {
    return f32(w.x & 0xffffffu) * (1.0 / 16777216.0);
}

fn particle_birth(i: u32) -> vec2u {
    let rate = packet[12u];
    let burst = packet[13u];
    let rem = packet[15u];
    if (i < burst) { return vec2u(0u, 0u); }
    let j = i - burst;
    let step_ns = 1000000000u / rate;
    let fraction = 1000000000u - step_ns * rate;
    var birth = u64_add(pkt_u64(10u), u32_mul_wide(j, step_ns));
    if (fraction != 0u) {
        let num = u64_add(u32_mul_wide(j, fraction), vec2u(rem, 0u));
        birth = u64_add(birth, u64_div_u32(num, rate));
    }
    return birth;
}

fn particle_cap(word: vec2u, height: f32) -> vec3f {
    let d = height * pu(word);
    let r = sqrt(max(0.0, d * (2.0 - d)));
    let angle = 6.283185307179586 * pv(word);
    return vec3f(r * cos(angle), r * sin(angle), 1.0 - d);
}

fn particle_offset(key: vec2u) -> vec2f {
    let bitangent_shape = pkt_vec4(32u);
    let extent = pkt_vec4(40u);
    let kind = u32(bitangent_shape.w);
    if (kind == 0u) { return vec2f(0.0); }
    let w = particle_word(key, vec2u(0u, 0u));
    if (kind == 1u) { return extent.xy * pu(w); }
    if (kind == 2u) { return extent.xy * (2.0 * vec2f(pu(w), pv(w)) - 1.0); }
    var r = extent.x;
    if (kind == 4u) { r *= pow(pu(particle_word(key, vec2u(1u, 0u))), 1.0 / 3.0); }
    return particle_cap(w, 2.0).xy * r;
}

fn particle_launch(key: vec2u) -> vec2f {
    let origin_speed = pkt_vec4(16u);
    let emitter_random = pkt_vec4(20u);
    let direction_cap = pkt_vec4(24u);
    let tangent_drag = pkt_vec4(28u);
    let bitangent_shape = pkt_vec4(32u);
    var speed = origin_speed.w;
    if (emitter_random.w > 0.0) {
        speed *= 1.0 + emitter_random.w * (2.0 * pu(particle_word(key, vec2u(2u, 0u))) - 1.0);
    }
    var axis = direction_cap.xy;
    if (direction_cap.w > 0.0) {
        let d = particle_cap(particle_word(key, vec2u(3u, 0u)), direction_cap.w);
        axis = axis * d.z + tangent_drag.xy * d.x + bitangent_shape.xy * d.y;
    }
    return speed * axis;
}

fn particle_motion(t: f32, k: f32) -> vec3f {
    let z = k * t;
    if (z < 0.25) {
        let b = t * t * (0.5 - z * (1.0 / 6.0 - z * (1.0 / 24.0 - z * (1.0 / 120.0 - z * (1.0 / 720.0 - z / 5040.0)))));
        let a = t - k * b;
        return vec3f(a, b, 1.0 - k * a);
    }
    let decay = exp(-z);
    let a = (1.0 - decay) / k;
    return vec3f(a, (t - a) / k, decay);
}

fn particle_curve(c: vec4f, u: f32) -> f32 {
    if (u < c.w) {
        return c.x + (c.y - c.x) * (u / c.w);
    }
    return c.y + (c.z - c.y) * ((u - c.w) / (1.0 - c.w));
}

fn turning(u: f32, a: f32, k: f32) -> f32 {
    let t = -u / a;
    let z = k * t;
    if (z < 0.003) { return t * (1.0 - z * (0.5 - z / 3.0)); }
    return log(1.0 + z) / k;
}

fn first_touch(h_in: f32, u_in: f32, a: f32, k: f32, dt: f32, end_in: vec3f) -> f32 {
    var h = h_in;
    var u = u_in;
    var end_m = end_in;
    if (h == 0.0 && u < 0.0) { return 0.0; }
    if (a >= 0.0 && u >= 0.0) { return -1.0; }
    var upper = dt;
    if (a > 0.0 && end_m.z * u + end_m.x * a > 0.0) {
        upper = min(dt, turning(u, a, k));
        end_m = particle_motion(upper, k);
    }
    if (h + u * end_m.x + a * end_m.y > 0.0) { return -1.0; }
    if (k == 0.0) {
        let w0 = sqrt(max(0.0, u * u - 2.0 * a * h));
        if (u > 0.0) { return min(upper, (u + w0) / (-a)); }
        return min(upper, 2.0 * h / max(1.0e-30, w0 - u));
    }
    var offset = 0.0;
    if (u > 0.0) {
        offset = min(upper, turning(u, a, k));
        let top = particle_motion(offset, k);
        h = max(0.0, h + u * top.x + a * top.y);
        u = 0.0;
    }
    let w = -u;
    let A = -a;
    let hi = upper - offset;
    if (hi <= 0.0 || h == 0.0) { return offset; }
    var t: f32;
    if (A > k * w) {
        let b = 2.0 * w - k * h;
        let d = sqrt(b * b + 8.0 * A * h);
        t = select((d - b) / (2.0 * A), 4.0 * h / (d + b), b >= 0.0);
    } else {
        t = h / w;
        if (A > 0.0) { t = max(t, (k * h - w) / A); }
        if (A == 0.0 && k * t >= 1.0) { return -1.0; }
    }
    t = min(t, hi);
    for (var j: u32 = 0u; j < 18u; j = j + 1u) {
        let m = particle_motion(t, k);
        let s = w * m.z + A * m.x;
        if (s <= 0.0) { break; }
        let next = clamp(t + ((h - w * m.x) - A * m.y) / s, 0.0, hi);
        let diff = abs(t - next);
        t = next;
        if (diff <= 2.0e-7 * max(1.0e-5, t)) { break; }
    }
    return min(upper, offset + t);
}

struct Flight {
    p: vec2f,
    v: vec2f,
    hits: u32,
}

fn advance(f: Flight, a: vec2f, m: vec3f) -> Flight {
    return Flight(f.p + f.v * m.x + a * m.y, f.v * m.z + a * m.x, f.hits);
}

fn collide(f_in: Flight, a: vec2f, k: f32, keep: vec2f, dt_in: f32) -> Flight {
    var f = f_in;
    var dt = dt_in;
    for (var step: u32 = 0u; step < 12u; step = step + 1u) {
        if (dt <= 0.0) { break; }
        let m = particle_motion(dt, k);
        if (f.p.y == 0.0 && f.v.y == 0.0 && a.y <= 0.0) {
            return advance(f, vec2f(a.x, 0.0), m);
        }
        let t = first_touch(f.p.y, f.v.y, a.y, k, dt, m);
        if (t < 0.0) {
            f = advance(f, a, m);
            f.p.y = max(0.0, f.p.y);
            return f;
        }
        f = advance(f, a, particle_motion(t, k));
        f.p.y = 0.0;
        f.v.x *= keep.x;
        f.v.y = max(0.0, -f.v.y) * keep.y;
        f.hits += 1u;
        if (f.hits >= 12u || f.v.y * f.v.y <= -0.002 * a.y) { f.v.y = 0.0; }
        dt -= t;
        if (f.v.y == 0.0) {
            return advance(f, vec2f(a.x, max(a.y, 0.0)), particle_motion(dt, k));
        }
    }
    return f;
}

fn fly(p0: vec2f, v0: vec2f, key: vec2u, age: vec2u) -> Flight {
    // Forced extension starts at byte 256 = word 64:
    //   64..65 spans, 66..67 sample_ns, 68..99 starts[16],
    //   100..103 plane, 104..107 variation, 108..235 fields[32] (vec4f).
    let plane_v = pkt_vec4(100u);
    let variation = pkt_vec4(104u);
    let has_plane = plane_v.w != 0.0;
    let n = select(vec2f(0.0, 1.0), plane_v.xy, has_plane);
    let t = select(vec2f(1.0, 0.0), vec2f(-n.y, n.x), has_plane);
    var f = Flight(vec2f(dot(p0, t), dot(p0, n) - plane_v.z), vec2f(dot(v0, t), dot(v0, n)), 0u);
    if (has_plane) { f.p.y = max(0.0, f.p.y); }
    let x = particle_word(key, vec2u(4u, 0u));
    let y = particle_word(key, vec2u(5u, 0u));
    let scale = vec4f(1.0) + variation * (2.0 * vec4f(pu(x), pv(x), pu(y), pv(y)) - vec4f(1.0));
    let slip = 2.0 * pu(particle_word(key, vec2u(6u, 0u))) - 1.0;
    let sample_ns = pkt_u64(66u);
    var at = u64_sub(sample_ns, age);
    let count = min(packet[64u], 16u);
    var j: u32 = 0u;
    loop {
        if (j + 1u >= count) { break; }
        if (!u64_le(pkt_u64(68u + 2u * (j + 1u)), at)) { break; }
        j += 1u;
    }
    loop {
        if (j >= count || !u64_lt(at, sample_ns)) { break; }
        let until = select(sample_ns, u64_min(sample_ns, pkt_u64(68u + 2u * (j + 1u))), j + 1u < count);
        let dt = u64_to_f32(u64_sub(until, at)) * 1.0e-9;
        let field = pkt_vec4(108u + 8u * j);
        let fp = pkt_vec4(112u + 8u * j);
        let acc = field.xy * scale.x + field.zw * scale.y;
        let k = fp.x * scale.z;
        if (has_plane) {
            let keep = vec2f(1.0) - clamp(fp.zy * vec2f(1.0 + fp.w * slip, scale.w), vec2f(0.0), vec2f(1.0));
            f = collide(f, vec2f(dot(acc, t), dot(acc, n)), k, keep, dt);
        } else {
            f = advance(f, acc, particle_motion(dt, k));
        }
        at = until;
        j += 1u;
    }
    if (has_plane) {
        f.p = t * f.p.x + n * (f.p.y + plane_v.z);
        f.v = t * f.v.x + n * f.v.y;
    }
    return f;
}

@compute @workgroup_size(256, 1, 1)
fn particle_eval(@builtin(global_invocation_id) gid: vec3u) {
    let i = gid.x;
    let count = packet[14u];
    if (i >= count) { return; }
    let seed = pkt_u64(0u);
    let first = pkt_u64(2u);
    let elapsed = pkt_u64(4u);
    var life = pkt_u64(6u);
    let shorten = pkt_u64(8u);
    let birth = particle_birth(i);
    let age = u64_sub(elapsed, birth);
    let global_idx = u64_add(first, vec2u(i, 0u));
    let key = particle_word(seed, global_idx);
    if (shorten.x != 0u || shorten.y != 0u) {
        life = u64_sub(life, u64_mul_high(key, shorten));
    }
    if (u64_ge(age, life)) {
        out_inst[i] = ParticleInst(vec4f(0.0), vec4f(0.0), vec4f(0.0), 0u, 0u, 0.0, 0.0);
        return;
    }
    let age_f = u64_to_f32(age);
    let life_f = u64_to_f32(life);
    let u = age_f / life_f;
    let origin_speed = pkt_vec4(16u);
    let emitter_random = pkt_vec4(20u);
    let tangent_drag = pkt_vec4(28u);
    let gravity_knot = pkt_vec4(36u);
    let size_c = pkt_vec4(44u);
    let opacity_c = pkt_vec4(48u);
    let col_start = pkt_vec4(52u);
    let col_mid = pkt_vec4(56u);
    let col_end = pkt_vec4(60u);
    let origin = origin_speed.xy + emitter_random.xy * (u64_to_f32(birth) * 1.0e-9) + particle_offset(key);
    let v0 = particle_launch(key);
    let size = particle_curve(size_c, u);
    var pos: vec2f;
    var vel: vec2f;
    let spans = packet[64u];
    if (spans != 0u) {
        var f = fly(origin, v0, key, age);
        let plane_v = pkt_vec4(100u);
        if (plane_v.w != 0.0) {
            let gap = dot(f.p, plane_v.xy) - plane_v.z - 0.5 * size;
            f.p -= plane_v.xy * min(0.0, gap);
            let tail = dot(f.v, plane_v.xy) * params.view.y;
            if (tail > max(gap, 0.0)) {
                f.v *= max(gap, 0.0) / tail;
            }
        }
        pos = f.p;
        vel = f.v;
    } else {
        let m = particle_motion(age_f * 1.0e-9, tangent_drag.w);
        pos = origin + v0 * m.x + gravity_knot.xy * m.y;
        vel = v0 * m.z + gravity_knot.xy * m.x;
    }
    let knot = gravity_knot.w;
    var ink: vec4f;
    if (u < knot) {
        ink = col_start + (col_mid - col_start) * clamp(u / knot, 0.0, 1.0);
    } else {
        ink = col_mid + (col_end - col_mid) * clamp((u - knot) / (1.0 - knot), 0.0, 1.0);
    }
    let alpha = ink.a * particle_curve(opacity_c, u);
    out_inst[i] = ParticleInst(
        vec4f(pos, 0.0, size),
        vec4f(vel, 0.0, 0.0),
        vec4f(ink.rgb * alpha, alpha),
        global_idx.x,
        global_idx.y,
        age_f * 1.0e-9,
        life_f * 1.0e-9,
    );
}
