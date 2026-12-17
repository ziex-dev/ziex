// Full-screen aurora field. Zig writes time + resolution each frame.

struct Uniforms {
    time: f32,
    aspect: f32,
    res_x: f32,
    res_y: f32,
};

@group(0) @binding(0) var<uniform> u: Uniforms;

struct VertexOut {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
};

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> VertexOut {
    // One oversized triangle covers the clip space.
    var positions = array<vec2f, 3>(
        vec2f(-1.0, -1.0),
        vec2f(3.0, -1.0),
        vec2f(-1.0, 3.0),
    );
    let p = positions[i];
    var out: VertexOut;
    out.position = vec4f(p, 0.0, 1.0);
    out.uv = p * 0.5 + vec2f(0.5, 0.5);
    return out;
}

fn hash21(p: vec2f) -> f32 {
    return fract(sin(dot(p, vec2f(127.1, 311.7))) * 43758.5453);
}

fn noise(p: vec2f) -> f32 {
    let i = floor(p);
    let f = fract(p);
    let u = f * f * (3.0 - 2.0 * f);
    let a = hash21(i);
    let b = hash21(i + vec2f(1.0, 0.0));
    let c = hash21(i + vec2f(0.0, 1.0));
    let d = hash21(i + vec2f(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

fn fbm(p_in: vec2f) -> f32 {
    var p = p_in;
    var v = 0.0;
    var a = 0.5;
    for (var i = 0; i < 5; i++) {
        v += a * noise(p);
        p *= 2.05;
        a *= 0.5;
    }
    return v;
}

@fragment
fn fs_main(in: VertexOut) -> @location(0) vec4f {
    let res = max(vec2f(u.res_x, u.res_y), vec2f(1.0, 1.0));
    var uv = (in.position.xy / res) * 2.0 - 1.0;
    uv.x *= u.aspect;

    let t = u.time * 0.35;
    let warp = fbm(uv * 1.4 + vec2f(t * 0.4, -t * 0.25));
    let field = fbm(uv * 2.2 + vec2f(warp * 1.8, warp * 1.2) + vec2f(-t, t * 0.6));
    let ribbons = sin((uv.y + field) * 6.5 + t * 2.0) * 0.5 + 0.5;
    let glow = smoothstep(0.2, 0.95, field * 0.75 + ribbons * 0.45);

    let deep = vec3f(0.02, 0.05, 0.09);
    let green = vec3f(0.18, 0.92, 0.55);
    let cyan = vec3f(0.25, 0.78, 0.98);
    let amber = vec3f(0.98, 0.72, 0.22);
    var color = mix(deep, cyan, glow);
    color = mix(color, green, smoothstep(0.35, 0.9, ribbons) * 0.7);
    color = mix(color, amber, pow(glow, 3.0) * 0.35);

    // Soft vignette + a little sparkle.
    let r = length(uv);
    color *= 1.0 - smoothstep(0.55, 1.35, r);
    let spark = step(0.992, hash21(floor(in.position.xy * 0.35) + floor(u.time * 2.0)));
    color += vec3f(spark) * 0.55;

    return vec4f(color, 1.0);
}
