// Slice 4 (docs/design-core-pipeline.md): Shared SIGMA penumbra-aware spatiotemporal sun shadow
// denoiser (inspired by NVIDIA NRD SIGMA / Zhdan 2020) for BOTH HardwareRt and NonRt paths.
//
// Input (fresh_output / sigma_raw_u32, R32Uint):
//   0xffffffffu -> sky / uncovered pixel
//   otherwise pack2x16float(vec2(vis in [0,1], pen_world >= 0 or -1 if unoccluded))
//
// Pass 1 (sigma_temporal, 8x8 with 10x10 shared-memory raw cache):
//   - Unanimous lit/umbra 10x10 tiles (~80% of screen) skip all 3x3 world/normal neighbor loads
//   - Penumbra tiles compute co-planar 3x3 mean/std + penumbra dilation across lit shadow fringes
//   - Reprojects previous non-feedback history via prev_vp + placement/oct-normal/depth validation
//   - Tight variance clamping + moving-shadow jump reset (zero rolling-ball trails!)
//   - Writes pure non-feedback temporal history to sigma_hist_out + sigma_meta_out
//   - Writes (vis_acc, pen_px, std3, hist_n) to sigma_ping_out (pen_px = -1.0 for sky/invalid)
//
// Pass 2 (sigma_filter_1, 8x8):
//   - Single-8B-load workgroup-wide fast skip (~85% of screen tiles touch zero geometry buffers)
//   - Dense 3x3 (step 1) plane+normal edge-stopping spatial filter weighted by pen_px
//
// Pass 3 (sigma_filter_2, 8x8):
//   - Single-8B-load workgroup-wide fast skip writing exact 0u / 256u directly
//   - Penumbra-adaptive 3x3 (step 1..3) edge-stopping spatial filter -> exact 0..256 in fresh_output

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
@group(0) @binding(1) var fresh_world: texture_2d<f32>;
@group(0) @binding(2) var fresh_normal: texture_2d<f32>;
@group(0) @binding(3) var primary_hit: texture_2d<u32>;

// Temporal pass bindings
@group(0) @binding(5) var sigma_raw_u32: texture_2d<u32>;
@group(0) @binding(6) var sigma_hist_in: texture_2d<f32>;
@group(0) @binding(7) var sigma_meta_in: texture_2d<u32>;
@group(0) @binding(8) var sigma_hist_out: texture_storage_2d<rgba16float, write>;
@group(0) @binding(9) var sigma_meta_out: texture_storage_2d<r32uint, write>;
@group(0) @binding(10) var sigma_ping_out: texture_storage_2d<rgba16float, write>;

// Filter pass bindings
@group(0) @binding(11) var sigma_in: texture_2d<f32>;
@group(0) @binding(12) var sigma_out: texture_storage_2d<rgba16float, write>;
@group(0) @binding(13) var fresh_output_out: texture_storage_2d<r32uint, write>;

var<workgroup> sigma_wg_active: atomic<u32>;
var<workgroup> sigma_sh_raw: array<u32, 100>;

fn sigma_oct_encode(n: vec3<f32>) -> u32 {
    let inv_l1 = 1.0 / max(abs(n.x) + abs(n.y) + abs(n.z), 1e-6);
    var p = n.xy * inv_l1;
    if n.z < 0.0 {
        let sx = select(-1.0, 1.0, p.x >= 0.0);
        let sy = select(-1.0, 1.0, p.y >= 0.0);
        p = (vec2<f32>(1.0) - abs(p.yx)) * vec2<f32>(sx, sy);
    }
    let u = vec2<u32>(clamp(round((p * 0.5 + vec2<f32>(0.5)) * 255.0), vec2<f32>(0.0), vec2<f32>(255.0)));
    return u.x | (u.y << 8u);
}

fn sigma_oct_decode(code: u32) -> vec3<f32> {
    let p = vec2<f32>(f32(code & 255u), f32((code >> 8u) & 255u)) * (2.0 / 255.0) - vec2<f32>(1.0);
    var n = vec3<f32>(p.x, p.y, 1.0 - abs(p.x) - abs(p.y));
    if n.z < 0.0 {
        let sx = select(-1.0, 1.0, n.x >= 0.0);
        let sy = select(-1.0, 1.0, n.y >= 0.0);
        n = vec3<f32>((1.0 - abs(n.y)) * sx, (1.0 - abs(n.x)) * sy, n.z);
    }
    return normalize(n);
}

fn sigma_pack_slot(hit_x: u32) -> u32 {
    let lo = hit_x & 0xffffu;
    return select(lo, 1u, lo == 0u);
}

@compute @workgroup_size(8, 8)
fn sigma_temporal(
    @builtin(global_invocation_id) id: vec3<u32>,
    @builtin(workgroup_id) group: vec3<u32>,
    @builtin(local_invocation_id) local: vec3<u32>,
    @builtin(local_invocation_index) li: u32,
) {
    let size = textureDimensions(fresh_world);
    let isize = vec2<i32>(size);
    let origin = vec2<i32>(group.xy * vec2<u32>(8u, 8u)) - vec2<i32>(1, 1);

    if li == 0u {
        atomicStore(&sigma_wg_active, 0u);
    }
    workgroupBarrier();

    // Cooperatively load the 10x10 raw shadow halo (100 x 4B = 400B total across 64 threads)
    // and classify unanimity: bit 0 = any lit, bit 1 = any occluded, bit 2 = any blocker pen >= 0.
    var local_flags = 0u;
    for (var idx = li; idx < 100u; idx += 64u) {
        let q = origin + vec2<i32>(i32(idx % 10u), i32(idx / 10u));
        var word = SIGMA_SKIP;
        if all(q >= vec2<i32>(0)) && all(q < isize) {
            word = textureLoad(sigma_raw_u32, q, 0).x;
        }
        sigma_sh_raw[idx] = word;
        if word != SIGMA_SKIP {
            let v = unpack2x16float(word);
            if v.x > 0.002 {
                local_flags |= 1u;
            }
            if v.x < 0.998 {
                local_flags |= 2u;
            }
            if v.y >= 0.0 {
                local_flags |= 4u;
            }
        }
    }
    if local_flags != 0u {
        atomicOr(&sigma_wg_active, local_flags);
    }
    workgroupBarrier();

    if any(id.xy >= size) {
        return;
    }
    let p = vec2<i32>(id.xy);
    let sh_center = (local.y + 1u) * 10u + (local.x + 1u);
    let raw_word = sigma_sh_raw[sh_center];
    if raw_word == SIGMA_SKIP {
        textureStore(sigma_meta_out, p, vec4<u32>(0u));
        textureStore(sigma_hist_out, p, vec4<f32>(1.0, -1.0, 0.0, 0.0));
        textureStore(sigma_ping_out, p, vec4<f32>(1.0, -1.0, 0.0, 0.0));
        return;
    }
    let hit = textureLoad(primary_hit, p, 0);
    let norm = textureLoad(fresh_normal, p, 0);
    if hit.x == 0u || norm.w == 0.0 {
        textureStore(sigma_meta_out, p, vec4<u32>(0u));
        textureStore(sigma_hist_out, p, vec4<f32>(1.0, -1.0, 0.0, 0.0));
        textureStore(sigma_ping_out, p, vec4<f32>(1.0, -1.0, 0.0, 0.0));
        return;
    }

    let world = textureLoad(fresh_world, p, 0).xyz;
    let gn = norm.xyz;
    let n = select(-gn, gn, dot(gn, sigma.eye_ang.xyz - world) >= 0.0);
    let cam_dist = length(world - sigma.eye_ang.xyz);
    let wpp = max(cam_dist * sigma.eye_ang.w, 1e-4);

    let raw = unpack2x16float(raw_word);
    let vis_cur = clamp(raw.x, 0.0, 1.0);
    let pen_self = select(-1.0, clamp(raw.y / wpp, 0.0, 28.0), raw.y >= 0.0);

    let tile_flags = atomicLoad(&sigma_wg_active);
    let unanimous_lit = (tile_flags & 6u) == 0u;
    let unanimous_dark = (tile_flags & 1u) == 0u;

    var mean3 = vis_cur;
    var std3 = 0.0;
    var pen_px = select(0.0, pen_self, pen_self >= 0.0);

    if !unanimous_lit && !unanimous_dark {
        // Only mixed/penumbra tiles (~15-20% of screen) inspect 3x3 world/normal neighbors.
        var m1 = vis_cur;
        var m2 = vis_cur * vis_cur;
        var cnt = 1.0;
        var pen_sum = select(0.0, pen_self, pen_self >= 0.0);
        var pen_min = select(28.0, pen_self, pen_self >= 0.0);
        var pen_cnt = select(0.0, 1.0, pen_self >= 0.0);
        let plane_tol = max(3.5 * wpp, 0.03);

        for (var dy = -1; dy <= 1; dy += 1) {
            for (var dx = -1; dx <= 1; dx += 1) {
                if dx == 0 && dy == 0 {
                    continue;
                }
                let q_raw_word = sigma_sh_raw[u32(i32(local.y) + 1 + dy) * 10u + u32(i32(local.x) + 1 + dx)];
                if q_raw_word == SIGMA_SKIP {
                    continue;
                }
                let q = p + vec2<i32>(dx, dy);
                let q_norm = textureLoad(fresh_normal, q, 0);
                if q_norm.w == 0.0 {
                    continue;
                }
                let q_world = textureLoad(fresh_world, q, 0).xyz;
                let q_n = select(-q_norm.xyz, q_norm.xyz, dot(q_norm.xyz, sigma.eye_ang.xyz - q_world) >= 0.0);
                if dot(n, q_n) < 0.85 {
                    continue;
                }
                if abs(dot(n, q_world - world)) > plane_tol {
                    continue;
                }
                let q_raw = unpack2x16float(q_raw_word);
                let q_vis = clamp(q_raw.x, 0.0, 1.0);
                m1 += q_vis;
                m2 += q_vis * q_vis;
                cnt += 1.0;
                if q_raw.y >= 0.0 {
                    let q_pen = clamp(q_raw.y / wpp, 0.0, 28.0);
                    pen_sum += q_pen;
                    pen_min = min(pen_min, q_pen);
                    pen_cnt += 1.0;
                }
            }
        }
        mean3 = m1 / cnt;
        std3 = sqrt(max(m2 / cnt - mean3 * mean3, 0.0));
        if pen_self >= 0.0 {
            pen_px = select(pen_self, min(pen_self, pen_min * 1.25 + 0.5), pen_cnt > 1.0);
        } else if pen_cnt > 0.0 {
            pen_px = pen_sum / pen_cnt;
        } else {
            pen_px = 0.0;
        }
    } else if unanimous_dark {
        // Deep umbra interior: zero spatial filtering needed (pen_px = 0.0).
        pen_px = 0.0;
    }

    let slot16 = sigma_pack_slot(hit.x);
    let geom_meta = slot16 | (sigma_oct_encode(n) << 16u);
    textureStore(sigma_meta_out, p, vec4<u32>(geom_meta));

    var vis_acc = vis_cur;
    var pen_acc = pen_px;
    var hist_n = 1.0;

    if sigma.flags.y != 0u && sigma.flags.w == 0u {
        let prev_clip = sigma.prev_vp * vec4<f32>(world, 1.0);
        if prev_clip.w > 1e-4 {
            let prev_ndc = prev_clip.xy / prev_clip.w;
            let prev_uv = vec2<f32>(prev_ndc.x * 0.5 + 0.5, 0.5 - prev_ndc.y * 0.5);
            let prev_pf = prev_uv * vec2<f32>(size) - vec2<f32>(0.5);
            let base = vec2<i32>(floor(prev_pf));
            let frac = fract(prev_pf);
            let expected_dist = length(world - sigma.prev_eye.xyz);
            let dist_tol = max(0.03 * expected_dist, 4.0 * wpp);

            var h_vis = 0.0;
            var h_pen = 0.0;
            var h_n = 0.0;
            var wsum = 0.0;

            for (var oy = 0; oy <= 1; oy += 1) {
                for (var ox = 0; ox <= 1; ox += 1) {
                    let qp = base + vec2<i32>(ox, oy);
                    if any(qp < vec2<i32>(0)) || any(qp >= isize) {
                        continue;
                    }
                    let pm = textureLoad(sigma_meta_in, qp, 0).x;
                    if pm == 0u || (pm & 0xffffu) != slot16 {
                        continue;
                    }
                    let pn = sigma_oct_decode(pm >> 16u);
                    if dot(n, pn) < 0.85 {
                        continue;
                    }
                    let h = textureLoad(sigma_hist_in, qp, 0);
                    if abs(h.w - expected_dist) > dist_tol {
                        continue;
                    }
                    let wx = select(1.0 - frac.x, frac.x, ox == 1);
                    let wy = select(1.0 - frac.y, frac.y, oy == 1);
                    let w = wx * wy;
                    h_vis += h.x * w;
                    h_pen += h.y * w;
                    h_n += h.z * w;
                    wsum += w;
                }
            }

            if wsum > 1e-4 {
                let vis_h = h_vis / wsum;
                let pen_h = h_pen / wsum;
                var n_h = h_n / wsum;

                let still = (sigma.flags.z & 1u) != 0u;
                let has_movers = (sigma.flags.z & 2u) != 0u;
                let k_var = select(select(1.85, 1.35, has_movers), 2.25, still);
                let pad = select(select(0.10, 0.05, has_movers), 0.07, still);
                let lo = clamp(mean3 - k_var * std3 - pad, 0.0, 1.0);
                let hi = clamp(mean3 + k_var * std3 + pad, 0.0, 1.0);
                let vis_clamped = clamp(vis_h, lo, hi);
                let jump = abs(vis_h - vis_clamped);
                let jump_thresh = select(0.28, 0.14, has_movers);
                if jump > jump_thresh {
                    n_h = min(n_h, 1.5);
                }
                let max_n = select(12.0, 24.0, still);
                hist_n = min(n_h + 1.0, max_n);
                let alpha = 1.0 / hist_n;
                vis_acc = mix(vis_clamped, vis_cur, alpha);
                if pen_px > 0.0 && pen_h > 0.0 {
                    pen_acc = mix(pen_h, pen_px, max(alpha, 0.25));
                } else if pen_px > 0.0 {
                    pen_acc = pen_px;
                } else if vis_acc > 0.01 && vis_acc < 0.99 {
                    pen_acc = pen_h;
                } else {
                    pen_acc = 0.0;
                }
            }
        }
    }

    // Pure non-feedback temporal history goes to sigma_hist_out; freshly disoccluded mixed-tile
    // pixels pre-blend with co-planar 3x3 mean in sigma_ping_out so frame-1 motion never flashes
    // raw 1-SPP binary white/black shadow speckles.
    let vis_ping = select(vis_acc, mix(vis_acc, mean3, 0.65), hist_n <= 1.5 && std3 > 0.01);
    textureStore(sigma_hist_out, p, vec4<f32>(vis_acc, pen_acc, hist_n, min(cam_dist, 60000.0)));
    textureStore(sigma_ping_out, p, vec4<f32>(vis_ping, pen_acc, std3, hist_n));
}

fn sigma_spatial_step(
    p: vec2<i32>,
    size: vec2<u32>,
    center: vec4<f32>,
    step_px: i32,
) -> f32 {
    let world = textureLoad(fresh_world, p, 0).xyz;
    let norm = textureLoad(fresh_normal, p, 0);
    let n = select(-norm.xyz, norm.xyz, dot(norm.xyz, sigma.eye_ang.xyz - world) >= 0.0);
    let cam_dist = length(world - sigma.eye_ang.xyz);
    let wpp = max(cam_dist * sigma.eye_ang.w, 1e-4);

    let pen_px = center.y;
    let hist_n = center.w;
    let cold_boost = select(0.0, max(1.6 - 0.35 * hist_n, 0.0), hist_n < 4.5);
    let sigma_s = max(pen_px * 0.42 + cold_boost, 0.55);
    let inv_2s2 = 0.5 / (sigma_s * sigma_s);
    let plane_sigma = max(1.6 * wpp, 0.015);
    let inv_2p2 = 0.5 / (plane_sigma * plane_sigma);
    let isize = vec2<i32>(size);

    var vis_sum = center.x;
    var w_sum = 1.0;

    for (var dy = -1; dy <= 1; dy += 1) {
        for (var dx = -1; dx <= 1; dx += 1) {
            if dx == 0 && dy == 0 {
                continue;
            }
            let offset = vec2<i32>(dx, dy) * step_px;
            let q = p + offset;
            if any(q < vec2<i32>(0)) || any(q >= isize) {
                continue;
            }
            let qc = textureLoad(sigma_in, q, 0);
            if qc.y < 0.0 {
                continue;
            }
            let q_norm = textureLoad(fresh_normal, q, 0);
            if q_norm.w == 0.0 {
                continue;
            }
            let q_world = textureLoad(fresh_world, q, 0).xyz;
            let q_n = select(-q_norm.xyz, q_norm.xyz, dot(q_norm.xyz, sigma.eye_ang.xyz - q_world) >= 0.0);
            let ndot = dot(n, q_n);
            if ndot < 0.85 {
                continue;
            }
            let pdist = abs(dot(n, q_world - world));
            if pdist > 3.5 * plane_sigma {
                continue;
            }
            let r2 = f32(offset.x * offset.x + offset.y * offset.y);
            let w_spatial = exp(-r2 * inv_2s2);
            let w_plane = exp(-pdist * pdist * inv_2p2);
            let w_norm = pow(ndot, 32.0);
            let w = w_spatial * w_plane * w_norm;
            if w > 1e-4 {
                vis_sum += qc.x * w;
                w_sum += w;
            }
        }
    }
    return clamp(vis_sum / w_sum, 0.0, 1.0);
}

@compute @workgroup_size(8, 8)
fn sigma_filter_1(
    @builtin(global_invocation_id) id: vec3<u32>,
    @builtin(local_invocation_index) li: u32,
) {
    let size = textureDimensions(fresh_world);
    let inside = all(id.xy < size);
    let p = vec2<i32>(id.xy);

    if li == 0u {
        atomicStore(&sigma_wg_active, 0u);
    }
    workgroupBarrier();

    var center = vec4<f32>(1.0, -1.0, 0.0, 0.0);
    var needs = false;
    if inside {
        center = textureLoad(sigma_in, p, 0);
        if center.y >= 0.0 {
            needs = center.y >= 0.45
                || (center.x > 0.004 && center.x < 0.996)
                || (center.w < 4.5 && (center.z > 0.005 || center.y >= 0.25));
            if needs {
                atomicOr(&sigma_wg_active, 1u);
            }
        }
    }
    workgroupBarrier();

    if !inside {
        return;
    }
    if atomicLoad(&sigma_wg_active) == 0u || !needs {
        textureStore(sigma_out, p, center);
        return;
    }

    let vis_out = sigma_spatial_step(p, size, center, 1);
    textureStore(sigma_out, p, vec4<f32>(vis_out, center.y, center.z, center.w));
}

@compute @workgroup_size(8, 8)
fn sigma_filter_2(
    @builtin(global_invocation_id) id: vec3<u32>,
    @builtin(local_invocation_index) li: u32,
) {
    let size = textureDimensions(fresh_world);
    let inside = all(id.xy < size);
    let p = vec2<i32>(id.xy);

    if li == 0u {
        atomicStore(&sigma_wg_active, 0u);
    }
    workgroupBarrier();

    var center = vec4<f32>(1.0, -1.0, 0.0, 0.0);
    var valid = false;
    var needs = false;
    if inside {
        center = textureLoad(sigma_in, p, 0);
        valid = center.y >= 0.0;
        if valid {
            needs = center.y >= 0.85
                || (center.x > 0.004 && center.x < 0.996 && (center.y >= 0.45 || center.w < 4.5));
            if needs {
                atomicOr(&sigma_wg_active, 1u);
            }
        }
    }
    workgroupBarrier();

    if !inside {
        return;
    }
    if !valid {
        textureStore(fresh_output_out, p, vec4<u32>(256u));
        return;
    }
    if atomicLoad(&sigma_wg_active) == 0u || !needs {
        let q = u32(round(clamp(center.x, 0.0, 1.0) * 256.0));
        textureStore(fresh_output_out, p, vec4<u32>(q));
        return;
    }

    let step_px = select(1, select(2, 3, center.y >= 7.0), center.y >= 2.2 || center.w < 3.5);
    let vis_out = sigma_spatial_step(p, size, center, step_px);
    let q = u32(round(clamp(vis_out, 0.0, 1.0) * 256.0));
    textureStore(fresh_output_out, p, vec4<u32>(q));
}
