enable wgpu_ray_query;

// Slice 4 (docs/design-core-pipeline.md): 1-SPP hardware-RT sun shadow pass feeding
// the shared SIGMA penumbra-aware spatiotemporal denoiser (shaders/sun_sigma.wgsl).
// Traces 1 spatiotemporal blue-noise ray/px on steady frames (4 stratified rays on
// cuts/resets), returning exact closest-hit blocker distance for penumbra estimation
// packed into fresh_output (R32Uint) as pack2x16float(vec2(vis, pen_world)).
// Uncovered / sky pixels write 0xffffffffu.

const SIGMA_TILE: vec2<u32> = vec2<u32>(8u, 4u);
const SIGMA_SKIP: u32 = 0xffffffffu;

struct SigmaFrame {
    prev_vp: mat4x4<f32>,
    eye_ang: vec4<f32>,
    sun_slope: vec4<f32>,
    sun_u: vec4<f32>,
    sun_v: vec4<f32>,
    prev_eye: vec4<f32>,
    flags: vec4<u32>,
};

@group(0) @binding(0) var<uniform> sigma: SigmaFrame;
@group(0) @binding(1) var fresh_scene: acceleration_structure;
@group(0) @binding(2) var fresh_world: texture_2d<f32>;
@group(0) @binding(3) var fresh_normal: texture_2d<f32>;
@group(0) @binding(4) var primary_hit: texture_2d<u32>;
@group(0) @binding(5) var primary_tiles: texture_2d<u32>;
@group(0) @binding(6) var fresh_output: texture_storage_2d<r32uint, write>;

fn sigma_rt_hash(input: u32) -> u32 {
    var x = input;
    x = (x ^ (x >> 16u)) * 0x7feb352du;
    x = (x ^ (x >> 15u)) * 0x846ca68bu;
    return x ^ (x >> 16u);
}

fn sigma_rt_disk_sample(pixel: vec2<u32>, frame: u32, sample_idx: u32, sample_count: u32) -> vec2<f32> {
    let fp = vec2<f32>(pixel);
    let ign = fract(52.9829189 * fract(dot(fp, vec2<f32>(0.06711056, 0.00583715))));
    let h = sigma_rt_hash(pixel.x ^ (pixel.y * 1664525u) ^ 0x9e3779b9u);
    let j2 = f32(h >> 8u) * (1.0 / 16777216.0);
    let idx = f32(frame & 1023u) * f32(sample_count) + f32(sample_idx);
    let u = fract(vec2<f32>(ign, j2) + idx * vec2<f32>(0.7548776662466927, 0.5698402909980532));
    let r_u = select(u.x, (f32(sample_idx) + u.x) / f32(sample_count), sample_count > 1u);
    let r = sqrt(max(r_u, 0.0));
    let phi = 6.283185307179586 * u.y;
    return vec2<f32>(r * cos(phi), r * sin(phi));
}

@compute @workgroup_size(8, 4)
fn sigma_rt_sample(
    @builtin(global_invocation_id) id: vec3<u32>,
    @builtin(workgroup_id) group: vec3<u32>,
) {
    let size = textureDimensions(fresh_world);
    if any(id.xy >= size) {
        return;
    }
    let p = vec2<i32>(id.xy);
    if textureLoad(primary_tiles, group.xy, 0).x == 0u {
        textureStore(fresh_output, p, vec4<u32>(SIGMA_SKIP));
        return;
    }
    let hit = textureLoad(primary_hit, p, 0);
    let normal = textureLoad(fresh_normal, p, 0);
    if hit.x == 0u || normal.w == 0.0 {
        textureStore(fresh_output, p, vec4<u32>(SIGMA_SKIP));
        return;
    }
    if sigma.sun_u.w <= 0.0 {
        textureStore(fresh_output, p, vec4<u32>(pack2x16float(vec2<f32>(1.0, -1.0))));
        return;
    }
    let world = textureLoad(fresh_world, p, 0);
    let thin = normal.w < 0.0;
    let gn = normal.xyz;
    let toward_eye = sigma.eye_ang.xyz - world.xyz;
    let n_view = select(-gn, gn, dot(gn, toward_eye) >= 0.0);
    let l_dir = sigma.sun_slope.xyz;
    let slope = sigma.sun_slope.w;
    if !thin {
        let nl = dot(n_view, l_dir);
        if nl < 0.0 && nl * nl >= max(1.0 - nl * nl, 0.0) * slope * slope {
            textureStore(fresh_output, p, vec4<u32>(pack2x16float(vec2<f32>(0.0, 0.0))));
            return;
        }
    }

    let sample_count = select(1u, 4u, sigma.flags.y == 0u || sigma.flags.w != 0u);
    let tmin = max(world.w, 1e-4);
    let tmax = sigma.sun_v.w;
    let opaque_origin = fma(n_view, vec3<f32>(world.w), world.xyz);

    var vis_sum = 0.0;
    var min_hit_t = tmax;
    var any_hit = false;
    var query: ray_query;

    for (var s = 0u; s < sample_count; s += 1u) {
        let g = sigma_rt_disk_sample(id.xy, sigma.flags.x, s, sample_count);
        let dir = normalize(l_dir + slope * (g.x * sigma.sun_u.xyz + g.y * sigma.sun_v.xyz));
        if !thin && dot(n_view, dir) <= 0.0 {
            min_hit_t = 0.0;
            any_hit = true;
            continue;
        }
        let ray_origin = select(
            opaque_origin,
            fma(select(-gn, gn, dot(gn, dir) >= 0.0), vec3<f32>(world.w), world.xyz),
            thin,
        );
        // Closest hit (no TERMINATE_ON_FIRST_HIT) yields exact blocker distance for SIGMA penumbra width.
        rayQueryInitialize(
            &query,
            fresh_scene,
            RayDesc(RAY_FLAG_FORCE_OPAQUE, SHADOW_CASTER_MASK, tmin, tmax, ray_origin, dir),
        );
        while rayQueryProceed(&query) {}
        let committed = rayQueryGetCommittedIntersection(&query);
        if committed.kind != 0u {
            min_hit_t = min(min_hit_t, committed.t);
            any_hit = true;
        } else {
            vis_sum += 1.0;
        }
    }

    let vis = vis_sum / f32(sample_count);
    let pen_world = select(-1.0, min(min_hit_t * slope, 60000.0), any_hit);
    textureStore(fresh_output, p, vec4<u32>(pack2x16float(vec2<f32>(vis, pen_world))));
}
