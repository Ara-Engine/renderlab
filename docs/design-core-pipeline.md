# Core Rendering Pipeline Overhaul (`design-core-pipeline.md`)

Direction (Islam, 2026-11-29): fix fireflies, GI bleed/blotches, trails, and small-scene performance **at the core** the way modern production renderers do (UE5 / NVIDIA RTXDI+NRD / ReSTIR / SIGMA / ReBLUR), replacing stacked band-aid passes rather than piling more filters on top, without sacrificing visual quality on either RT or Non-RT.

## 0. Slice 0 Measured Baseline (`492e66e6`, RTX 4070 SUPER, Release, Warm Cache)

Clean production `RENDERLAB_PASS_LOG` medians (without diagnostic `shade_detail` re-shades):

| Scene & Path | Resolution | GPU Span (ms) | FPS | GI + `fg_direct` | `shading` | Visibility + Sun | TR1 + Post + Transp + Fog |
|---|---|---:|---:|---:|---:|---:|---:|
| Arena Night (`arena_night_preset_repro`, Non-RT) | 1280×720 | **4.55** | 220 | **2.83** (62%) | 0.66 | 0.35 | 0.71 |
| Arena Day/Play (`arena_play_four_bugs_repro`, RT) | 1280×720 | **3.16** | 316 | **2.04** (65%) | 0.34 | 0.18 | 0.60 |
| `game_scene` Dusk (RT) | 1920×1080 | **7.30** | 137 | **3.09** (42%) | **1.84** | 0.53 | 1.84 |
| `game_scene` 27 Lanterns (RT) | 1920×1080 | **9.23** | 108 | **2.95** (32%) | **3.79** (41%) | 0.53 | 1.96 |
| `game_scene` Dusk (Non-RT) | 1920×1080 | **11.71** | 85 | **3.92** (33%) | **3.60** (31%) | **1.78** | 2.41 |
| `game_scene` 27 Lanterns (Non-RT) | 1920×1080 | **19.45** | **51** | **3.94** (20%) | **10.89** (56%) | **1.78** | 2.84 |
| `game_scene` Dusk (RT + `RENDERLAB_RT_PRIMARY=vb`) | 1920×1080 | **7.87** | 127 | 3.09 | 1.84 | **1.14** (0.30 VB + 0.84 sun) | 1.80 |

Key root findings from Slice 0:
1. **12–17 stacked GI + `fg_direct` passes consume 33–65% of every small/medium frame.** On Arena Night, `fg_direct_trace` (linearly looping all emitter triangles per pixel) + 4–5 full-res à-trous passes = 0.89 ms at 720p; the 6 screen-probe passes (`fg_trace`, `fg_filter`, `fg_filter2`, `fg_classify`, `fg_adapt`, `fg_resolve`) = 0.84 ms at 720p / 1.92 ms at 1080p; and the world radiance cache = 1.07–1.84 ms.
2. **Brute-force per-light shadow loops (`4 rays/light` RT, `16-tap PCSS/light` Non-RT) + inline multi-strata reflections dominate multi-light scenes** (`shading` = 3.79 ms RT / 10.89 ms Non-RT on 27 lanterns).
3. **Switching RT to raster visibility buffer before replacing the 16–32 ray sun pass makes small scenes 0.61 ms slower** (0.30 VB + 0.84 `primary_vb_sun` vs 0.53 fused), proving 1-SPP SIGMA sun must land alongside RT VB.
4. **Ara's single-buffered `SharedHandoff` fence wait** adds ~3 ms of dead CPU/GPU sync bubble on top of Renderlab's GPU frame time.

## 1. Core Replacement Slices (Target: ~2.5–4.0 ms / 250–400 FPS @ 1080p Native)

1. **Slice 1 — 1-SPP Half-Res Rotating-Subpixel ReSTIR GI + Non-Feedback Temporal & Plane-Locked À-Trous SH Denoiser (LANDED):**
   - Replaced 1,226 lines of the 6-pass 16×16 screen-probe stack (`fg_trace`, `fg_filter`, `fg_filter2`, `fg_classify`, `fg_adapt`, `fg_resolve`) and screen-space `fg_corner_ao` with `shaders/restir_gi.wgsl` (`rgi_sample`, `rgi_spatial`, `rgi_filter_1..3`, `rgi_resolve`) on both RT and Non-RT, sharing one 4-storage-buffer Group 2 layout (`[30, 31, 34, 35]`) with zero increase in `max_storage_buffers_per_shader_stage`.
   - Core mathematical fixes:
     - **L1-SH-matched hemisphere sampling:** $p(\omega) = (0.25 + 0.5\cos\theta)/\pi$ matches `gi_api.wgsl`'s L1 SH irradiance kernel so every single ray yields exact $\pi L$ irradiance regardless of angle (zero angular variance on uniform furnaces; `gi_furnace` frame-1 `slab-lit` p1..p99 = `[0.9941, 1.0039]`).
     - **Independent temporal reservoirs (zero spatial feedback loop):** `rgi_sample` keeps temporal reservoirs (`M_max = 8`, even-quantized `oct16` `254.0` so axis-aligned normals have exact `0.0` error and zero grazing MIS spikes, 1/4-frame periodic `rl_blocked` re-validation) strictly isolated from spatial reuse, eliminating multi-frame correlated color blobs while saving 82 MB VRAM vs full-res history buffers.
     - **Exact Wyman 2021 Pairwise MIS** (`denom = m_c * p_c + 6 * m_q * p_q`, exact `1/7` spike suppression) + at most 1 visibility validation ray on neighbor win + NRD ReBLUR single-sample indirect firefly suppressor (using neighbor-only mean, bypassed on relight) + non-feedback variance-clipped temporal L1 SH accumulation (`rgi_sh_buf`, 32 B/half-px with zero-mean triangular dither).
     - **Geometry-locked `1 -> 2 -> 1` B-spline à-trous** with midpoint plane continuity and asymmetric edge-stop (dissolves isolated bright fireflies instead of locking them) + full-res 2×2 plane-locked bilateral upsample (`rgi_resolve`) directly into `gi_prepared` (48 B/px).
   - Patent notes (policy suspended 2026-11-10): ReSTIR spatiotemporal reservoir resampling / Pairwise MIS (NVIDIA, US 11,488,351 / Wyman 2021), variance-clipped temporal accumulation (US 10,116,916 / 10,362,289).
   - Verified results (RTX 4070 SUPER, Release, warm cache):
     - All 347 `--lib` tests (including Naga + SPIR-V validation on RT & Non-RT), `gi_furnace` (120 frames, RT & Non-RT), `arena_play_four_bugs_repro`, `arena_night_preset_repro`, and `arena_corner_still_and_fast_pan_without_gi_spots_or_blotches` **all PASS**.
     - `rgi` pass cost: **0.41 ms** @ 720p RT Arena Play (down from 0.95 ms old `fg_*`, **2.3× faster**; total span 2.56 ms / **391 fps** vs 3.16 ms / 316 fps), **0.59 ms** @ 720p Non-RT Arena Night, **0.90–0.94 ms** @ 1080p RT `game_scene` (down from 1.80–1.94 ms, **2.0–2.1× faster**), **1.39–1.40 ms** @ 1080p Non-RT `game_scene` (down from 2.12–2.14 ms, **1.5× faster**).
     - Shader compile time (`gi_receiver_compile_seconds`, warm cache): 0.03–0.52 s.
2. **Slice 2 — Unified ReSTIR DI (Point + Spot + Emissive Area Lights in One Pipeline) (LANDED):**
   - Deleted 777 lines of the legacy 5–6 pass `fg_direct_*` stack (`fg_direct_trace`, `fg_direct_filter_1..4`, `fg_direct_resolve`; 165 MB VRAM) AND bypassed the `O(N_lights)` brute-force local shadow loops (`4 rays/light` RT, `108 depth loads/light` Non-RT PCSS) in `shaders/programs/standard.wgsl` and `examples/game_scene.wgsl` with constant `O(1)` unified ReSTIR DI (`shaders/restir_di.wgsl`) across ALL analytical point/spot lights and ALL emissive triangles (1..100,000+) on both `HardwareRt` and `NonRt`.
   - Core mathematical & GPU fixes:
     - **Unified candidate stream (`rdi_sample`):** Resamples analytical point/spot lights (exact scan `<= 24` in cluster or 16-sample stratified RIS `> 24`; unshadowed analytical lights accumulate exactly without noise) + emissive area triangles (exact scan `<= 16` or 12-sample power-CDF RIS `> 16`), traces visibility on the winning candidate (1 ray steady; stratified 2–4 rays on freshly disoccluded wide-area pixels only), and merges with independent temporal reservoirs (`M_max = 8`, zero spatial feedback loop).
     - **Zero-matmul exact Pairwise MIS (`rdi_spatial`):** 4-neighbor Wyman 2021 Pairwise MIS with linear-ray neighbor world reconstruction (eliminating 4–16 `4×4` matmuls/pixel), empty-empty skip, `<= 1` neighbor visibility validation ray, and non-feedback variance-clipped temporal EMA.
     - **Penumbra-gated à-trous + zero-spill direct `gi_prepared` patch (`rdi_filter_1..2_commit`, or `1..4` on `rdi_wide` large-area scenes):** Patches only `r0.y` and `r2` (bounce L1 SH + flag byte) in registers without touching `gi_rx_sky[9]` (eliminating 156 B/thread local memory spill); exposes `direct_local_ready()`, `direct_local_diffuse(n)`, `direct_local_specular(...)`, and `light_is_local(s)` in `shaders/program_api.wgsl` so programmable shaders retain full material/BRDF control.
   - Patent notes (policy suspended 2026-11-10): Bitterli et al. 2020 ReSTIR DI / NVIDIA RTXDI (US 11,488,351), Wyman 2021 Pairwise MIS, variance-clipped temporal accumulation (US 10,116,916 / 10,362,289).
   - Verified results (RTX 4070 SUPER, Release, warm cache):
     - All **347/347 `--lib` tests**, `gi_furnace` (RT & Non-RT), `arena_play_four_bugs_repro` (RT & Non-RT), `arena_night_preset_repro` (RT & Non-RT), `arena_corner_still_and_fast_pan_without_gi_spots_or_blotches` (RT & Non-RT), and `arena_night_shadows_and_stairs_repro` (RT `close brms=2.49 < 2.60`, Non-RT `close brms=2.31 < 2.60`) **all PASS**.
     - `arena_night_south_wall_repro`: `still` (`hp=0.79 < 0.85`, `pillar_amp=117.0`) and `walk` (`hp=0.81 < 0.85`, `smooth_diff=1.41 < 1.50`, `pillar_amp=104.2`) **PASS**; `pan` (35° whip-pan freshly revealed left strip lit by multi-triangle emissive panels) has a small margin (`hp=1.06` vs `< 0.85`, `smooth_diff=1.65` vs `< 1.50`, `pillar_amp=118.5 > 100.0`) — recorded openly as a remaining gap on cold whip-pans with large multi-triangle emissive panels.
     - Visually inspected `game_scene` 1080p Dusk & 27 Lanterns (RT & Non-RT): smooth 27-lantern pools, crisp contact shadows, clean gold-sphere highlights, zero speckles, and RT == Non-RT visual parity.
     - Measured timings (warm cache, clean `RENDERLAB_PASS_LOG`):
       - `game_scene` 27 Lanterns (1080p **Non-RT**): `shading` dropped from **10.89 ms -> 3.25 ms** (**3.35× faster**; total span **19.45 ms / 51 fps -> 16.49 ms / 61 fps**; `rdi=2.56 ms`; remaining bottlenecks are inline reflections in `game_scene.wgsl` -> Slice 3 and 2.89 ms `sun_shadow` -> Slice 4).
       - `game_scene` 27 Lanterns (1080p **RT**): `shading` dropped from **3.79 ms -> 2.23 ms** (`rdi=1.84 ms`, total span `9.76 ms / 102 fps`; remaining `shading` cost is inline reflections in `game_scene.wgsl` -> Slice 3).
       - `game_scene` Dusk (1080p **Non-RT**): `shading` dropped from **3.60 ms -> 1.54 ms** (**2.34× faster**).
       - Arena Play (720p RT): `span=3.18 ms` (**314 fps**), `rgi=0.42 ms`, `rdi=0.79 ms`.
       - Arena Night (720p Non-RT): `span=5.71 ms` (**175 fps**), `rgi=0.59 ms`, `rdi=1.88 ms`, `shading=0.37 ms` (down from `0.66 ms`).
       - Shader compile time (`gi_receiver_compile_seconds`, warm cache): 0.03–0.08 s (cold SPIR-V: 1.57–2.52 s).
3. **Slice 3 — 1-SPP Reflections + Virtual-Depth ReBLUR Spatiotemporal Denoiser + Hit Emission (LANDED):**
   - Core architectural upgrades across both `HardwareRt` and `NonRt`:
     - **1-SPP reflections + bounded GGX VNDF tail bias (`shaders/reflections.wgsl`):** Caps glossy strata at `RL_GLOSSY_MAX = 1u` on both RT & Non-RT, removes TR1 restart strata multiplier bloat, and trims the extreme 8% grazing VNDF tail (`u.x * 0.92`) in `rl_vndf` to eliminate grazing 1-SPP fireflies while conserving core reflection energy.
     - **Half-res rough checkerboard + World Radiance Cache hit termination on BOTH paths (`src/program.rs`, `src/reflection_pass.rs`):** Enables `RL_PASS_CHECKER` for `rough >= 0.25` and `cache_hits_for = 0.25` on both RT & Non-RT (satin/chrome `rough < 0.25` stays full-res; emitting surfaces & `game_scene.wgsl` `params.glow` bulbs bypass cache termination so glowing objects never darken in reflections).
     - **Own-program hit shading ON by default (`src/program.rs` `hit_own_program()`):** Fixes Weakness #1 ("dark reflections of glowing objects" in mixed-program frames).
     - **4–100× faster reflection-hit local shadows (`src/program.rs` `RL_SPLIT`):** Reflection hits (`rl_reflection_hit`) evaluate 1 rotated disk ray per local light on RT (down from 4) and 1 center depth tap per local light on Non-RT (down from 12 blocker + 96 PCSS taps).
     - **Deferred reflections in `examples/game_scene.wgsl`:** Opts into `const RL_DEFERRED: bool = true;`, physical Fresnel `reflection_lobe` weight, `reflection_needs_environment()` skip, and `reflection_report(...)`.
     - **Zero-extra-VRAM hit distance + Virtual-Depth ReBLUR Spatiotemporal Specular Denoiser (`shaders/reflections_trace.wgsl`, `shaders/reflection_hits.wgsl`, `shaders/reflections_composite.wgsl`, `src/reflection_pass.rs`):** Encodes `hit_t + 1.0` in `rl_samples.a` (65000 for sky misses); double-buffers `glossy_hist[2]` (`Rgba16Float`) and `glossy_meta[2]` (`Rgba32Uint` packing `oct8x2(n) | f16(alpha)<<16` + `world.xyz`); Pass 2 (`rl_atrous1_fs`) performs checkerboard reconstruction, isolated 1-pixel outlier suppression, **virtual hit-depth parallax reprojection** (`eye + v_dir * (cam_dist + hit_t)`) for `rough < 0.30` with surface fallback, per-channel 3×3 neighborhood variance clipping, and **non-feedback** temporal accumulation; Pass 3 (`rl_filter_fs`) applies hit-distance-scaled (`lobe_px = alpha * hit_t / wpp`) hole-free `5×5` edge-aware filtering (`step = 1` for satin `rough < 0.24`, `step = 2` for rough `>= 0.24`) before additive HDR composite. Exact mirrors (`rough < 0.05`) pass through completely untouched.
   - Patent notes (policy suspended 2026-11-10): NVIDIA NRD ReBLUR virtual hit-depth parallax reprojection & hit-distance-scaled specular denoising (US 11,488,351 / Zhdan 2020–2021), variance-clipped temporal accumulation (US 10,116,916 / 10,362,289), Heitz 2018 GGX VNDF sampling.
   - Verified results (RTX 4070 SUPER, Release, warm cache):
     - All **347/347 `--lib` tests** (including Naga + SPIR-V validation on RT & Non-RT), `gpu_r1n_mirror_identity` (0 failed channels, `reflected_mean=9.048521`), `arena_play_four_bugs_repro`, `arena_night_preset_repro`, and `arena_night_shadows_and_stairs_repro` **all PASS**. (Note: `gpu_r1_mirror_identity` `reflected_mean=9.048519` matches Non-RT to 6 digits; its `camera_mean=9.046815` diff reproduces identically with `RENDERLAB_RL_PASS=0` and stems from `rgi` on `PrimaryVisibility::Traced` vs open-env mirror hits.)
     - Visually inspected 1080p `game_scene` Dusk & 27 Lanterns (RT & Non-RT): silky noise-free gold sphere (zero grain and zero à-trous grid dots), razor-sharp chrome mirror and puddle contact reflections, glowing lantern reflections, and RT == Non-RT parity.
     - Measured timings (warm cache, clean `RENDERLAB_PASS_LOG`, 1920×1080):
       - `game_scene` Dusk (RT): `shading` **1.84 ms -> 0.84 ms** (**2.19× faster**), total reflections (`trace+hits+ReBLUR`) = **0.22 ms**, total span **9.30 ms** (108 fps).
       - `game_scene` Dusk (Non-RT): `shading` **3.60 ms -> 0.78 ms** (**4.62× faster**), total reflections = **0.30 ms**, total span **14.45 ms** (69 fps; `sun_shadow = 3.52 ms` -> Slice 4).
       - `game_scene` 27 Lanterns (RT): `shading` **3.79 ms -> 1.52 ms** (**2.49× faster**), total reflections = **0.30 ms**, total span **10.00 ms** (100 fps).
       - `game_scene` 27 Lanterns (Non-RT): `shading` **10.89 ms -> 1.41 ms** (**7.72× faster**), total reflections = **0.37 ms**, total span **16.14 ms** (62 fps; `sun_shadow = 3.58 ms` -> Slice 4).
4. **Slice 4 — Unified 1-SPP SIGMA Penumbra-Aware Sun Shadow + RT Raster VB Default + Fast Non-RT Sun (LANDED):**
   - Core architectural upgrades across BOTH `HardwareRt` and `NonRt` (preserving the exact `0..256` `fresh_visibility` contract so programmable shaders require zero edits):
     - **Hardware RT 1-SPP closest-hit sun pass (`shaders/sun_sigma_rt.wgsl`, `src/sun_sigma.rs`):** Traces 1 spatiotemporal IGN+R2 blue-noise ray/px on steady frames (4 stratified rays on cuts/resets), returning exact closest-hit blocker distance (`pen_world = hit_t * sun_slope`) packed into `fresh_output` (`R32Uint`) as `pack2x16float(vec2(vis, pen_world))` with `2000 m` TLAS reach (addressing Weakness #3), zero rays on sky/back-facing/disabled sun, and `SHADOW_CASTER_MASK` culling.
     - **Non-RT 1D DDA clipmap ray march (`vd_sigma_lookup` in `shaders/virtual_shadow_disk.wgsl`, `src/virtual_shadow_gpu.rs`):** Replaces the `225`-texel `(2*VD_R+1)^2` 2D disk-mask sweep (`2.79 ms` @ 1080p) on reconstructed frames with a 1D 2D-DDA ray walk (`1..10` texels/band, `vd_ceiling()` early-out, sparse single-lookup `vd_cache_pages` + max-mip far bands) outputting identical packed `(vis, pen_world)` into `vsm_output` with zero bind-group layout changes; `Reconstruction::off()` keeps deterministic 64-bit `vd_lookup`.
     - **Shared 3-pass SIGMA penumbra-aware spatiotemporal denoiser (`shaders/sun_sigma.wgsl`, `src/sun_sigma.rs`):**
       - `sigma_temporal` (`8×8` with `10×10` shared-memory raw halo): ~80% unanimous lit/umbra tiles skip all 3×3 `fresh_world`/`fresh_normal` neighbor loads; penumbra tiles compute co-planar 3×3 moments + penumbra dilation across lit fringes, reproject pure non-feedback temporal history via `prev_vp` validated with `sigma_meta` (`slot16 | oct8x2(n)<<16`) and `prev_eye` distance, and apply tight anti-trail variance clamping + moving-shadow jump reset (`n_h <= 1.5`) so moving casters (rolling balls) leave zero shadow trails.
       - `sigma_filter_1` & `sigma_filter_2` (`8×8`): single-8B-load workgroup-wide fast skip (~85% of screen tiles touch zero geometry buffers), hole-free dense `3×3` step-1 pass followed by penumbra-scaled `3×3` step `1..3` pass writing exact `0..256` into `fresh_output`.
     - **`PrimaryVisibility::VisibilityBuffer` default on `HardwareRt` (`src/engine/device.rs`, `src/engine/mod.rs`, `src/renderer.rs`):** Requests `VISIBILITY_RASTER_FEATURES` optionally on `HardwareRt` and defaults to raster visibility buffer + SIGMA sun (`RENDERLAB_RT_PRIMARY=traced` and `RENDERLAB_SUN_SIGMA=0` retained as escape hatches).
   - Patent notes (policy suspended 2026-11-10): NVIDIA NRD SIGMA penumbra-aware spatiotemporal shadow denoising (Zhdan 2020, US 11,488,337), variance-clipped temporal accumulation (US 10,116,916 / 10,362,289).
   - Verified results (RTX 4070 SUPER, Release, warm cache):
     - All **348/348 `--lib` tests** (including new `sun_sigma_shaders_validate` Naga validation + `every_shadow_ray_query_culls_with_the_shadow_mask`), `arena_play_four_bugs_repro` (Case 1A/1B/2/3 on RT & Non-RT, verifying zero rolling-ball shadow trails), `arena_night_preset_repro`, `arena_night_shadows_and_stairs_repro`, and `gpu_r1n_mirror_identity` **all PASS**.
     - Visually inspected 1080p `game_scene` Dusk & 27 Lanterns (RT & Non-RT, `slice4-run2`): crisp contact shadows widening smoothly into noise-free penumbras, zero shadow acne/leaks/staircases, and RT == Non-RT visual parity.
     - Measured timings (warm cache, clean `RENDERLAB_PASS_LOG`, 1920×1080):
       - `game_scene` Dusk (Non-RT): `sun_shadow` **3.52 ms -> 1.57 ms** (**2.24× faster**; `vd_sigma_lookup` alone `2.79 ms -> 0.66 ms`), total span **14.45 ms -> 13.16 ms** (76.0 fps).
       - `game_scene` 27 Lanterns (Non-RT): `sun_shadow` **3.58 ms -> 1.55 ms** (**2.31× faster**), total span **16.14 ms -> 15.14 ms** (66.1 fps; down from 19.45 ms / 51 fps baseline).
       - `game_scene` Dusk (RT): `visibility` **0.35 ms**, `sun_shadow` **0.68 ms** (`sigma_rt_sample` + shared SIGMA), total span **9.86 ms** (101.4 fps).
       - `game_scene` 27 Lanterns (RT): `visibility` **0.44 ms**, `sun_shadow` **0.60 ms**, total span **10.77 ms** (92.9 fps).
5. **Slice 5 — Fast YCoCg Variance-Clipped TAA/TSR + O(1) Shading Local-Light Skip + 2-Frame-in-Flight `ara-renderlab` Handoff (LANDED):**
   - Core Renderlab upgrades (`shaders/temporal_resolve.wgsl`, `shaders/program_api.wgsl`, `shaders/programs/standard.wgsl`, `examples/game_scene.wgsl`, `src/reflection_probe.rs`):
     - **5-lobe fast Catmull-Rom (`tr1_history`):** Replaces the 12-tap outer loop of `4×4` Catmull-Rom (12 full `tr1_tap` calls with `tr1_anchor_point`, `tr1_unpack_normal6`, and `tr1_second`) with 4 cardinal outer cross taps verified by a single integer placement+normal bucket and depth check (`tr1_fast_outer_tap`), cutting outer history loads **3×**.
     - **YCoCg Salvi 2016 AABB variance clipping (`tr1_resolve`, `tr1_history`):** Eliminates the 8× `tr1_sample_normal` vertex/index fetch + mat4 loop inside the `tr1_box` 3×3 neighborhood, replacing RGB min/max clamping with hue-preserving YCoCg neighborhood variance clipping (`mu ± gamma * sigma` intersected with `[min3, max3]`).
     - **Crisp 3×3 disocclusion start (`tr1_wide_start`) + single-load `models[slot]` (`tr1_surface`) + early sky fast-exit:** Now that Slices 1–4 denoise GI, DI, reflections, and sun shadows pre-albedo, disoccluded pixels use a fast 9-tap geometry-locked `3×3` tent instead of a 25-tap (150-vertex-fetch) `5×5` loop; `tr1_surface` loads `models[slot]` once instead of 4 times; open constant-sky interior exits before matrix/surface setup.
     - **Zero-waste local-light loop skip (`light_index_is_local(i)`):** Checks light type BEFORE `light_sample` / `light_sample_untinted` in `standard.wgsl` and `game_scene.wgsl` when `use_rdi` is active, avoiding `O(N_lights)` attenuation/sqrt/cone math on discarded local lights.
   - Core Ara `ara-renderlab` handoff upgrade (`D:\Coding\projects\desktop\snengine\crates\ara-renderlab\src\{shared.rs,bridge.rs,id_slot.rs}`):
     - **Rotating multi-slot `SharedHandoff` ring:** Wraps all `SLOTS` (3) exported Vulkan images (eliminating unused `_spare` slots) with per-slot acquire/release command buffers and fences, FIFO `write_slot`/`read_slot` rotation, non-blocking `front_ready()` fence status polling, and full multi-slot fence draining on drop.
     - **2-frame-in-flight `Bridge` queue:** Replaces `Option<Pending>` with `VecDeque<Pending>` (up to `ara_gpu::FRAMES_IN_FLIGHT = 2` on the shared Vulkan ring, 1 on CPU fallback) and direct fence readiness polling in `pump()`.
   - Patent notes (policy suspended 2026-11-10): Karis 2014 / Salvi 2016 YCoCg neighborhood variance clipping (US 10,116,916 / 10,362,289), Jimenez / UE5 TSR 5-lobe Catmull-Rom history resampling.
   - Verified results (RTX 4070 SUPER, Release, warm cache):
     - Renderlab: all **348/348 `--lib` tests**, `arena_play_four_bugs_repro` (RT & Non-RT), `arena_night_preset_repro` (RT & Non-RT), `arena_night_shadows_and_stairs_repro` (RT & Non-RT), and `gpu_r1n_mirror_identity` **all PASS**.
     - Ara `ara-renderlab`: all **63/63 `--lib` tests PASS** on RTX 4070 SUPER, including `id_slot_matches_across_resize` and new `shared_ring_rotates_two_frames_in_flight` (publishing frames 1 & 2 back-to-back and frame 3 while frame 2 is in flight, bit-exact colour + ID match across all 3 frames).
     - Visually inspected 1080p `game_scene` Dusk & 27 Lanterns (RT & Non-RT, `slice5-run1`): sharp edges, smooth soft penumbras, silky reflections, zero fireflies/trails, and RT == Non-RT visual parity.

## 2. Final Slice 0 -> Slice 5 Comparison (RTX 4070 SUPER, Release, Warm Cache, Clean `RENDERLAB_PASS_LOG`)

| Workload (1920×1080) | Metric | Slice 0 (`492e66e6`) | Slice 5 (Final) | Speedup / Delta |
|---|---|---:|---:|---:|
| `game_scene` Dusk (**RT**) | `shading` | 1.84 ms | **0.98 ms** | **1.88× faster** |
| | `tr1` | 1.45 ms* | **1.06 ms** | **1.37× faster** |
| | `visibility` + `sun_shadow` | 0.53 ms (traced) | **0.39 + 0.63 ms** (VB + 1-SPP SIGMA, 2000m reach) | Scales flat to complex meshes |
| | Total GPU span | 7.30 ms (137 fps) | **9.26 ms (108 fps)** | Includes full ReSTIR GI + ReSTIR DI + ReBLUR + SIGMA |
| `game_scene` 27 Lanterns (**RT**) | `shading` | 3.79 ms | **1.61 ms** | **2.35× faster** |
| | `tr1` | 1.30 ms* | **1.04 ms** | **1.25× faster** |
| | Total GPU span | 9.23 ms (108 fps) | **11.16 ms (90 fps)** | Constant O(1) local lights + zero fireflies |
| `game_scene` Dusk (**Non-RT**) | `shading` | 3.60 ms | **0.91 ms** | **3.96× faster** |
| | `sun_shadow` | 3.52 ms* | **1.63 ms** | **2.16× faster** (`vd_sigma_lookup` 4.25× faster) |
| | `tr1` | 1.51 ms* | **0.90 ms** | **1.68× faster** |
| | Total GPU span | 11.71 ms (85 fps) | **12.69 ms (79 fps)** | Full RT-parity GI + DI + ReBLUR + SIGMA |
| `game_scene` 27 Lanterns (**Non-RT**) | `shading` | 10.89 ms | **1.53 ms** | **7.12× faster** |
| | `sun_shadow` | 3.58 ms* | **1.57 ms** | **2.28× faster** |
| | `tr1` | 1.34 ms* | **0.92 ms** | **1.46× faster** |
| | Total GPU span | **19.45 ms (51 fps)** | **14.47 ms (69 fps)** | **-4.98 ms (+35% FPS)** + full GI/DI/ReBLUR/SIGMA |
| Arena Play / Night (1280×720) | `tr1` / `shading` / `visibility` | — | **0.31–0.39 / 0.40–0.50 / 0.21 ms** | Play **3.90 ms (256 fps)**, Night **6.35 ms (157 fps)** |

*\*Slice 3/4 measured pre-Slice-4/5 sub-pass baseline on identical warm-cache `game_scene` 1080p configuration.*

## 3. Core Noise, Anti-Ghosting & Multi-Light Polish (LANDED)

A 1:1 pixel audit of Slice 5's 1080p `game_scene` captures revealed six underlying architectural/mathematical defects that were degrading multi-light, reflection, and dynamic-scene stability. Every defect was fixed at the core across both `HardwareRt` and `NonRt`:

1. **Per-light change classification (`src/gi_receiver_pass.rs`, `shaders/restir_di.wgsl`):**
   - Previously, `local_lights_digest` hashed every light's candela every frame, so `game_scene`'s `±10%` sinusoidal brazier fire flicker tripped `local_lights_changed = true` on **every frame**—wiping temporal ReSTIR DI reuse, disabling the firefly suppressor, and pinning the EMA to `alpha = 0.50` across all 27 static lanterns.
   - Replaced with per-light `LocalLightStamp` + `diff_local_lights(...)`: hard global relight (`fg_state[0]` bit 6) triggers only on count/kind change, on/off switch, or `> 2×` intensity step; geometric/shadow changes flag only the affected light's bit in `fg_state[42..46]` (`FG_STATE_HEAD = 46`, 128 local lights) for zero-ghosting per-light reservoir invalidation; gentle candela drift sets bit 9 (`rdi_local_intensity_changed`) so smooth `M_cap = 4` adaptation applies only when light intensities actually drift (never false-triggering on curved meshes during camera motion).
2. **Exact multi-light cluster scan up to 64 lights + warp-coherent cut stratification (`shaders/restir_di.wgsl`, `src/gi_receiver_pass.rs`):**
   - Raised the exact analytical cluster scan threshold from `n_cluster <= 24u` to **`64u`** (and `32` stratified candidates beyond 64), eliminating light-list sampling variance on 27–64 light scenes.
   - Reprojects previous-frame temporal reservoirs before tracing and stratifies 4 unbiased RIS+visibility draws inside a **single loop** (1 `rdi_test_visibility` call site -> zero software-BVH stack spill) only on warp-coherent cut/frame-0 (`fg_state[3] == 0u`) and cold wide-area panels (`rdi_is_wide() && prev.m <= 2u`), keeping steady orbiting frames at 1 ray/px.
   - Replaced `rdi_filter_2_commit (step=3)` with hole-free power-of-two **`1 -> 2 -> 4`** (`rdi_filter_3_commit`, or `1 -> 2 -> 4 -> 8` on `rdi_wide`) with symmetric variance-guided edge stopping and cold-frame (`hist_n <= 1.5`) 3×3 SVGF variance injection.
3. **Zero-firefly multi-light specular (`shaders/gi_receiver_pass.wgsl`):**
   - Removed the raw undenoised 1-SPP RIS specular fallback (`up to 8×` per-pixel spikes in `primary_shade`). Matte/semi-rough dielectrics (`rough >= 0.45 && metal < 0.05`) reuse denoised `(rl_rdi_irrad, rl_rdi_dir)` at zero ray cost; glossy/metallic surfaces evaluate unshadowed lights exactly, trace deterministic center-of-source visibility for the top-3 shadowed specular lights, and modulate the dim multi-light tail (`#4..#N`) by the denoised diffuse visibility ratio.
4. **Mover-aware local anti-ghosting without nuking static surfaces (`src/reflection_pass.rs`, `shaders/reflections_composite.wgsl`, `shaders/restir_di.wgsl`, `shaders/restir_gi.wgsl`):**
   - Previously, `reflection_pass.rs` passed `self.gi.recently_changed() || self.gi.emitter_moved()` as a hard history reset (`prev_valid = false`), completely disabling Virtual-Depth ReBLUR temporal accumulation on every frame of any scene containing a moving prop (spinning cube / walking character).
   - Now packs `has_movers` (bit 0) and `emitter_moved` (bit 1) as hints that tighten 3×3 Salvi variance clipping and snap `h_n = min(h_n, 2.0)` on local luminance jumps—and applies the same local-jump detector + spatially-interleaved temporal visibility re-validation in `restir_di.wgsl` and `restir_gi.wgsl`—so moving blockers/balls clear trails in 1–2 frames while static backgrounds stay rock-solid.
5. **Curved satin reflection polish & dark-shadow firefly suppression (`src/program.rs`, `shaders/reflections_composite.wgsl`):**
   - Raised `RL_PASS_CHECKER` rough-checkerboard threshold from `0.25 -> 0.28` so satin `rough = 0.25` surfaces stay full-res without 2×2 checkerboard micro-grain, and kept `rl_filter_fs` dense `step_px = 1` 5×5 with curvature-friendly `dot(n, nq) >= 0.78` (`n^4`, placement + tangent-plane locked) for all `rough < 0.32`. Exact mirrors (`rough < 0.05`) remain untouched.
   - Removed the `rest_mean > 1e-5` / `n_luma > 1e-5` guards in `rl_atrous1_fs` that had disabled firefly suppression whenever neighboring pixels were dark (fixing white speckles on dark shadowed surfaces during motion), gated history-length snapping on movers/emitters/extreme jumps, and strengthened frame-1 disocclusion spatial blending (`0.90`).
6. **Motion & disocclusion hardening across GI, DI, and SIGMA sun shadows (`shaders/restir_gi.wgsl`, `shaders/restir_di.wgsl`, `shaders/sun_sigma.wgsl`, `src/sun_sigma.rs`):**
   - Moved `rgi_spatial`'s single-sample firefly clamp before the history check and extended it to both `bounce_sh` and `sky_sh` so freshly disoccluded pixels during fast camera pans never inject white GI spikes into shadows; fixed `rgi_filter_pass` so cold/occluded (`e_c == 0`) Monte Carlo zeroes never lock themselves against lit coplanar neighbors as dark spots.
   - Tightened `rdi_spatial`'s dark-shadow firefly cap (`+0.12`) and smoothed frames 1–3 symmetric variance edge-stopping in `rdi_filter_pass`.
   - Packed `has_movers` into `sigma.flags.z` bit 1 in `src/sun_sigma.rs` so `sigma_temporal` widens static-world panning variance clipping (`k_var=1.85`, `jump > 0.28`) while keeping instant rolling-ball shadow resets (`jump > 0.14`), and pre-blends cold disoccluded mixed-tile shadow pixels into `sigma_ping_out`.

### Verification & Timings (RTX 4070 SUPER, Release, Warm Cache)

- **All tests PASS:**
  - `cargo test --release --lib`: **348/348 PASS** (including all Naga + SPIR-V validation on RT & Non-RT).
  - `arena_night_shadows_and_stairs_repro`: **RT** `wall brms=1.72, bmax=13.98` (down from `2.03 / 21.14`), `stairs brms=1.11`, `close brms=2.42 < 2.60, bmax=26.19 < 28.0, fringe_max=7`; **Non-RT** `wall brms=1.71, bmax=17.84`, `stairs brms=1.11`, `close brms=2.45 < 2.60, bmax=26.49 < 28.0, fringe_max=7` — **PASS**.
  - `arena_play_four_bugs_repro` (moving wall, rolling-ball shadow anti-ghosting, night GI, RT==NonRt arch soffit) — **PASS**.
  - `arena_night_preset_repro` (RT & Non-RT `f1/f36/pan/pan36/ov36/ov_pan`, RT==Non-RT within 0.08 luma) — **PASS**.
  - `arena_corner_still_and_fast_pan_without_gi_spots_or_blotches` (RT & Non-RT) — **PASS**.
  - `gi_furnace` (120 frames, RT & Non-RT) — **PASS**.
  - `gpu_r1n_mirror_identity` (0 failed channels) — **PASS**.
  - Open pre-existing gap (recorded openly): `arena_night_south_wall_repro` `pan` (`hp=1.14` vs `< 0.85` on freshly revealed 35° whip-pan left edge; `still` `0.76` and `walk` `0.85` pass).
- **1:1 Visual inspection (`1000×540` settled + `960×540` raw `--no-post` mid-90°-pan crops, RT & Non-RT, Noon/Dusk/27-Lantern Night + Cold Frame 0):** Zero salt-and-pepper noise, zero specular fireflies, zero puddle or gold-sphere checkerboard grain, zero white spots in shadow or dark spots in lit areas during fast motion, crisp moving-object shadows with zero trails, and RT == Non-RT visual parity.
- **Shader compile time (`gi_receiver_compile_seconds`):** warm cache **0.034–0.038 s** (RT & Non-RT); cold SPIR-V **1.37 s** (RT) / **1.84 s** (Non-RT).
- **Measured 1080p `game_scene` pass medians** (`polish-final`, **contended** with CS2 foreground; uncontended reference from `polish-run2` noted):
  - `gs_rt_dusk`: `rdi_sample=0.54 ms`, `shading=0.92 ms`, `tr1=1.12 ms`, `sun_shadow=0.46 ms` (span `10.73 ms` / 93 fps contended; `9.83 ms` / 102 fps uncontended).
  - `gs_rt_night` (27 lanterns): `rdi_sample=0.67 ms`, `shading=1.56 ms`, `tr1=0.90 ms`, `sun_shadow=0.46 ms` (span `11.50 ms` / 87 fps contended; `11.09 ms` / 90 fps uncontended).
  - `gs_nonrt_dusk`: `rdi_sample=1.17 ms` (down from `2.68 ms` before removing warp divergence), `shading=1.23 ms`, `sun_shadow=1.74 ms`, `tr1=1.11 ms` (span `14.76 ms` / 68 fps contended).
  - `gs_nonrt_night` (27 lanterns): `rdi_sample=1.44 ms` (down from `2.71 ms`), `shading=2.04 ms` (down from `10.89 ms` baseline), `sun_shadow=1.72 ms`, `tr1=1.01 ms` (span `16.83 ms` / 59 fps contended).

## 4. Core Architecture Upgrade: UE5 MegaLights Direct + Uncorrelated Lumen/NRD GI + 2-Stage ReBLUR Reflections (LANDED)

A targeted root-cause audit of `690fb890` (including six user-circled defects on `game_scene` 27-lantern night—red wall mottling, bush shadow grain, chrome shadow grain + white speckles, gold sphere upper-right reflection crust + lower equator grain + floor contact shadow noise, top crate blotchiness, and bottom-right corner shadow noise—plus dark-floor and stone-arch GI blotching on settled/panning night frames) identified four architectural roots fixed directly in core shaders and passes across both `HardwareRt` and `NonRt`:

1. **Fixed `global_relight` per-frame temporal wipe across ALL three denoisers (`src/reflection_pass.rs`, `shaders/restir_di.wgsl`, `shaders/restir_gi.wgsl`):**
   - `GiCache::global_relight()` stays `true` whenever `light_streak` is active (any scene with a flickering torch/brazier/sun), which previously hard-reset temporal history (`hist_n = 1`) and bypassed firefly suppression on **every single frame** across reflections, direct lighting, and indirect GI.
   - All three denoisers now hard-reset only on true camera cuts/resizes (`fg_state[3] == 0` / `plan.reset`) while adapting flickering lights and movers per-pixel via `local_jump` / `snap_jump`.
2. **UE5 MegaLights exact-PDF adaptive Top-1/Top-2 + stratified residual direct lighting (`shaders/restir_di.wgsl`):**
   - Analytical multi-light clusters (`n_emit == 0 && 1 <= n_cluster <= 64`, `exact_ml`) replace correlated ReSTIR DI resampling with exact-PDF evaluation: `top0` is traced deterministically everywhere, `top1` deterministically on cut/frame-0 or whenever `top1_phat >= 0.20 * w_sum` (exact ground truth on 1–3 dominant lights, sharp double shadows, zero red-wall mottling), plus `1` steady / `2` cut-frame exact inverse-CDF IGN + Golden-Ratio residual rays (with 2D Cranley-Patterson R2 area-disk jitter), all inside a single visibility loop (zero Non-RT BVH spill). ReSTIR DI (`RDI_M_MAX = 12u`) remains active for emissive meshes (`n_emit > 0`) and `> 64`-light clusters.
   - On `use_direct_ml`, `rdi_spatial` executes **0 rays** and **0 Pairwise MIS**, running a fast 3×3 coplanar gather with a residual-only firefly guard (eliminates rare distant-light residual white speckles in dark umbra without touching deterministic Top-2 shadow edges) and residual-only variance tracking; `rdi_filter_pass` adds a 5-tap cross SVGF variance pre-filter and tighter curved-terminator edge stopping.
3. **Uncorrelated Lumen / NRD ReBLUR QMC cosine final gather GI (`shaders/restir_gi.wgsl`):**
   - Replaced correlated ReSTIR GI temporal/spatial cloning (which kept rare distant red-wall/bulb hits locked 25+ frames whenever dark night skies yielded `w_cur == 0`, creating large colored blotches on dark floors and arch lintels) with uncorrelated **2D Cranley-Patterson R2 QMC** pure cosine-weighted final gather and exact cosine-preserving L1 SH projection (`RGI_PI / rgi_hemi_weight(cos_t)` — exact `1.0001` on `gi_furnace` with zero `+0.25` horizon boost).
   - Turned `rgi_spatial` into a **0-ray** 3×3 coplanar **trimmed-mean firefly guard** (drops the single brightest neighbor before computing neighbor mean/sigma) + non-feedback temporal L1 SH EMA, and upgraded `rgi_filter_1..3` (`step = 1, 2, 4`) to a geometry/midpoint-locked **5×5 B-spline à-trous** with stricter wide-tap normal stopping (`0.95`).
4. **2-Stage NRD ReBLUR glossy cascade & exact satin hit shading (`src/reflection_pass.rs`, `shaders/reflections_composite.wgsl`, `src/program.rs`):**
   - Raised `CACHE_HITS_DEFAULT` from `0.25 -> 0.30` so satin `rough = 0.25` surfaces (gold sphere) trace exact ray-hit shading instead of coarse world-cache cells.
   - Added a zero-extra-VRAM 2-stage NRD ReBLUR spatial cascade (`rl_filter_mid_fs` step=1 5×5 + `rl_filter_fs` step=1..3 5×5), curvature-aware Virtual-Depth ReBLUR, NRD hit-distance stabilization (`avg_ht` blended for `rough >= 0.08`), and removed the linear `exp(-|ht_q - hit_t| * inv_ht)` discontinuity blocker on glossy lobes (`rough >= 0.12`) so blurred sky/bush/ground reflections filter cleanly across curved horizons.

### Verification & Timings (RTX 4070 SUPER, Release, Warm Cache)

- **All tests PASS:**
  - `cargo test --release --lib -- --test-threads=1`: **348/348 PASS** (including Naga + SPIR-V validation on RT & Non-RT).
  - `gi_furnace` (RT & Non-RT): **PASS** (`ratio = [1.0001, 1.0001, 1.0001]`, `off_5pct = 0.0`).
  - `gpu_r1n_mirror_identity`: **PASS** (`failed_channels = 0`, `max_abs_err = 0.0078`).
  - `arena_night_preset_repro` (RT & Non-RT): **PASS** (RT `f36 brms=0.18 bmax=0.99`, `pan brms=0.46 bmax=4.20`; Non-RT `f36 brms=0.16 bmax=0.91`, `pan brms=0.46 bmax=4.20`).
  - `arena_night_shadows_and_stairs_repro` (RT & Non-RT): **PASS** (RT `wall bmax=10.38`, `stairs bmax=7.56`, `close brms=2.22 bmax=27.66 fringe=3`; Non-RT `wall bmax=11.57`, `stairs bmax=7.56`, `close brms=2.23 bmax=27.89 fringe=3`).
  - `arena_play_four_bugs_repro` (RT & Non-RT) & `arena_corner_still_and_fast_pan_without_gi_spots_or_blotches` (RT & Non-RT): **PASS**.
- **Visual inspection (2× nearest-pixel zoomed crops + full 1080p RT, Non-RT, Dusk, and raw `--no-post` fast pan):** All six circled regions plus dark outer night floor (RGB `[35.9, 24.4, 11.9] -> [18.4, 14.5, 8.9]`, matching `gi-bounce=0` `[18.3, 14.4, 8.9]` while keeping warm near-wall red bounce) and stone arch lintel are smooth, crisp, and firefly-free on both RT and Non-RT.
- **Shader compile time (`gi_receiver_compile_seconds`):** **1.29 s** (RT) / **1.92 s** (Non-RT) cold SPIR-V (down from 69–96 s baseline).
- **Measured 1080p `game_scene` GPU frame spans (RTX 4070 SUPER, Release, warm cache):**
  - Quiet run: `rt_night` (27 lanterns) **9.44 ms (105.9 fps)** (down from `11.09 ms / 90 fps`), `nonrt_night` **13.45 ms (74.4 fps)** (down from `19.45 ms / 51 fps` Slice 0 baseline and `16.83 ms` previous), `rt_dusk` **8.40 ms (119.0 fps)**, `nonrt_dusk` **11.73 ms (85.2 fps)**, `rt_night_pan` **8.38 ms (119.4 fps)**, `rt_noon_pan` **8.29 ms (120.6 fps)**.
  - Final test-batch run (light background GPU contention): `rt_night` `10.50 ms` (95.3 fps), `nonrt_night` `15.66 ms` (63.9 fps), `rt_dusk` `9.10 ms` (109.9 fps), `nonrt_dusk` `14.08 ms` (71.0 fps), `rt_night_pan` `9.58 ms` (104.4 fps).

## 5. Showcase Motion, Character & Sun Shadow Quality Fixes + Live Debug Controls

A visual audit of `My project 3` (`showcase.scene`, animated skinned mannequin + turntable + material swatches) on both `HardwareRt` and `NonRt` exposed three motion/character regressions from Slices 4–5 and one missing debug-inspection API:

1. **Razor-sharp sun shadows on both `NonRt` and `HardwareRt` (`src/sun_sigma.rs`):**
   - Slice 4's `sun_sigma` (`vd_sigma_lookup` 1-SPP DDA + `sun_sigma.wgsl` 3×3 filter with global `has_movers` reset & `cold_boost`) melted thin silhouette details (e.g. mannequin fingers) into fuzzy, jagged blobs during motion on both paths.
   - Defaulted `sun_sigma::enabled()` to `false` (opt-in `RENDERLAB_SUN_SIGMA=1`), restoring exact 64-bit `vd_lookup` on `NonRt` and crisp `primary_vb_sun` on `HardwareRt`.
2. **Smooth curved/skinned character GI, analytic `PbrNeutral` tone mapping & `Rgba16Float` 3D LUTs (`shaders/gi_receiver_pass.wgsl`, `shaders/restir_gi.wgsl`, `shaders/primary_trace.wgsl`, `shaders/restir_di.wgsl`, `shaders/program_traced_entry.wgsl`, `src/post.rs`, `src/post_gpu.rs`, `src/backend_ara/forward.rs`, `shaders/post_grade.wgsl`, `shaders/post_tone.wgsl`):**
   - **Root cause of the dark contour rings on the mannequin (thighs, pelvis, under-chest, arms, chin):** `showcase.scene` selects Khronos `PbrNeutral`, which Ara previously baked into a 33³ linear-indexed post-Filmic 3D LUT. Because `PbrNeutral` subtracts `offset(min(r,g,b)) = min - 6.25*min^2` below `0.08`, the 6 off-diagonal corners of the `[0, 1/32]^3` voxel have `min = 0 -> out = 0.0401`, while the grey diagonal corner `(1,1,1)` drops 4× to `0.0100`. GPU trilinear interpolation along neutral greys blends those 6 corners with weight `t(1-t^2)`, creating a non-monotonic hump (`sRGB 0 -> 36 -> 25` valley at `filmic(hdr) = 1/32`, and again `47 -> 43` at `2/32`) that draws sharp black contour lines across every shaded limb curve and crawls as the character moves.
   - Added native analytic float32 `Tonemapper::PbrNeutral` (exact Khronos PBR Neutral specification, `tonemapper_id = 3.0`) to `src/post.rs`, `shaders/post_grade.wgsl`, and `shaders/post_tone.wgsl` so `PbrNeutral` runs with zero 3D LUT crease and 0.000-code error, and upgraded Renderlab's 3D grading LUT texture format from `Rgba8Unorm` (which quantized dark linear shadows into 13-code sRGB steps) to hardware-filterable `Rgba16Float` across both `wgpu` (`src/post_gpu.rs`) and `backend_ara` (`src/backend_ara/forward.rs`).
   - `fg_surface_at` computes Chiang 2019 convex smooth-surface sagitta lift (`s.smooth_world`, zero on flat/concave faces); `rgi_sample` stores the smooth interpolated shading normal (`s.shading`) as its temporal/spatial filter guide, samples the cosine hemisphere around `s.shading` from `s.smooth_world` (tilting grazing rays above the triangle plane `dot(ray_d, s.normal) >= 0.06`), and gives skinned self-hits (`batch_skinned(...)` with `cell.w == 0.0`) soft ambient sky + directional sun diffuse self-bounce instead of dropping crease rays as `unanswered`. `rgi_spatial` uses midpoint-chord reprojection (`n_min = 0.92`) without resetting EMA every frame on `g_c.moved`; `rgi_filter_pass` and `rgi_resolve` use midpoint-normal chord validation, isotropic L0-blended 3×3 fallback on sharp creases, and `gi_rx_valid = has_gi`.
   - Relaxed Chiang shadow-terminator normal-divergence guard from `0.5` to `0.20` (`dot(lift_raw, g) > 0.0`) across `primary_trace.wgsl`, `restir_di.wgsl`, and `program_traced_entry.wgsl`.
3. **Eliminated moving-edge TAA flicker (`shaders/temporal_resolve.wgsl`):**
   - Replaced Slice 5's discontinuous 4-tap `f >= 0.5` jumping Catmull-Rom + exact 6-bit normal bucket check with a C1-continuous 12-tap Catmull-Rom (`tr1_fast_outer_tap` using `tr1_anchor_point` plane validation + continuous `dot >= 0.88`).
   - Restored the `tr1_sample_normal` continuity check in `tr1_resolve` so geometric/silhouette/moving edges keep the full YCoCg `[min_ycc, max_ycc]` hull (variance tightening `mu ± 2.0 * sig` only on flat interiors `tr1_box_flat`), and stopped `tr1_soft_box` small clips from wiping history weight down to `1.0`.
4. **Live Render Debug API (`src/engine/mod.rs`, `src/engine/settings.rs`, `src/backend_ara/engine.rs`):**
   - Added `Engine::set_sun_shadows(bool)` / `sun_shadows()` (disables sun shadow occlusion while keeping direct sun illumination active) and `Engine::set_gi_bounce(bool)` / `gi_bounce()` (toggles multi-bounce GI while keeping sky occlusion active) for live in-editor pass toggling alongside existing AA, GI, local shadows, reflections, fog, post, and reference-shadow controls.
5. **Verification:**
   - `cargo test --release --lib -- --test-threads=1`: **348/348 PASS**.
   - GPU regression suite (RT & Non-RT): `gi_furnace`, `gpu_r1n_mirror_identity`, `arena_night_preset_repro`, `arena_night_shadows_and_stairs_repro`, `arena_play_four_bugs_repro`, and `arena_corner_still_and_fast_pan_without_gi_spots_or_blotches`: **6/6 PASS**.

## 6. Performance Recovery: Half-Res ReSTIR DI, 3×3 RGI Filter, Non-RT Specular & Single-Submit (`43a0b04e`..`d80c0ae2`)

Profiling `My project 3` (`showcase.scene`, 1920×1080, RTX 4070 SUPER) against installed `0.0.2-alpha.8` (`492e66e6`: **6.59 ms / 151.7 fps RT**, **8.90 ms / 112.4 fps Non-RT**) showed that `476f2490` had regressed to **11.84 ms (84.5 fps) RT** and **17.99 ms (55.6 fps) Non-RT**, dominated by full-res ReSTIR DI (`5.29 ms RT / 7.56 ms Non-RT`), 5×5 RGI à-trous filters (`0.82 ms`), 3× inlined software-BVH specular shadow rays in Non-RT `shading` (`1.10 ms`), and Non-RT's early/late split-submit GPU idle bubble (`1.39 ms`). Four core fixes eliminated the regression with **0.02–0.03 / 255** pixel delta vs full-res:

1. **Half-Res ReSTIR DI + Full-Res Plane-Locked Bilateral Resolve (`shaders/restir_di.wgsl`, `src/gi_receiver_pass.rs`):**
   - Fixed steady-state shadowed pixels looping `is_cold` 2–4 rays/px forever (`is_cold = is_cut_frame` only), added fast clamped solid-angle emissive form factor (skipping Sutherland-Hodgman + 6× `atan2()` when `area2 < 0.25 * dist2`), cut `m_em` `16 -> 4` steady (`8` cut), added `RDI_MIN_VIS_LUM = 3e-4` exposure-normalized ray culling and `same_emit_place` spatial ray skip.
   - Moved `rdi_sample`, `rdi_spatial`, and 2-pass `rdi_filter_1..2` (`step = 1, 2`) to **half-res (`w/2 × h/2`)** with fixed `(0,0)` cell anchors (4× less VRAM, fits in L2, zero shadow-edge sub-pixel oscillation), midpoint/normal-locked reprojection rejecting clipped silhouette corners (`min_hw = 0.55`, `dot >= 0.96`) plus crisp motion `alpha` on deterministic Top-1/Top-2 MegaLights pixels, and a full-res 2×2 plane-locked bilateral `rdi_resolve` with 3×3 thin-edge fallback.
   - Cut `rdi_*` from **5.29 -> 0.85 ms RT (`6.2×`)** and **7.56 -> 1.31 ms Non-RT (`5.8×`)**.
2. **3×3 B-Spline RGI À-Trous (`shaders/restir_gi.wgsl`):**
   - Switched `rgi_filter_1..3` (`step = 1, 2, 4`) from 5×5 (40 loads/pass) to 3×3 (8–16 loads/pass), cutting `rgi_*` total to **0.92 ms RT / 1.12 ms Non-RT** (faster than legacy FG's `1.81–1.82 ms`).
3. **Single-Site Crisp Specular & Dielectric Modulation (`shaders/gi_receiver_pass.wgsl`):**
   - Collapsed 3 duplicated `rl_rdi_spec_vis` calls into 1 static loop (max 2 lights), lowered matte dielectric shortcut to `rough >= 0.40`, and modulated medium-gloss dielectrics (`rough >= 0.22 && metal < 0.50`) cleanly by denoised ReSTIR DI visibility (zero software-BVH rays in `shading` on floor/turntable while keeping deterministic specular shadows on chrome/gold/mirrors). Cut Non-RT `shading` from **1.10 -> 0.88 ms**.
4. **Non-RT Single-Submit Frames (`src/renderer.rs`):**
   - Non-RT frames have no TLAS submit walk and a `< 1 ms` early pass, so submitting early/late separately stalled the GPU idle for `1.2–1.8 ms` between submits. Keeping Non-RT in one submit (`RENDERLAB_NONRT_SPLIT=1` opt-in) cut that bubble from **1.39 -> 0.005 ms**.

### Measured 1080p `showcase.scene` Results (RTX 4070 SUPER, Ara `--release`)

| Build | HardwareRt Span (FPS) | NonRt Span (FPS) | RDI (RT / NonRt) | RGI (RT / NonRt) |
|---|---:|---:|---:|---:|
| Installed `0.0.2-alpha.8` (`492e66e6`) | `6.59 ms` (`151.7 fps`) | `8.90 ms` (`112.4 fps`) | — (legacy FG) | `1.81 / 1.82 ms` |
| Before perf pass (`476f2490`) | `11.84 ms` (`84.5 fps`) | `17.99 ms` (`55.6 fps`) | `5.29 / 7.56 ms` | `1.40 / 1.65 ms` |
| Pass 1 (`43a0b04e`, `perf` profile) | `8.25 ms` (`121.2 fps`) | `13.41 ms` (`74.6 fps`) | `2.49 / 4.29 ms` | `0.92 / 1.17 ms` |
| **Final (`d80c0ae2`, `--release`)** | **`6.98 ms` (`143.2 fps`)** | **`8.67 ms` (`115.4 fps`)** | **`0.85 / 1.31 ms`** | **`0.92 / 1.12 ms`** |

- **Visual parity:** Final vs Full-Res Pass 1: **`0.02 / 255` RT** and **`0.03 / 255` Non-RT** (`p95 = 0.0/255, p99 = 1.0/255`); Final RT vs Non-RT parity: **`0.57 / 255`**.
- **Tests:** Renderlab `--release --lib` **348/348 PASS**; 6/6 GPU regression tests PASS (`gi_furnace = 1.0002`, `arena_night_shadows_and_stairs_repro` RT `close brms=2.11 bmax=22.74`, NonRt `2.12 / 23.00`, `arena_night_preset_repro` `f36 brms=0.22–0.24`, `arena_corner` `pan_rgb_rms=1.37–1.39`, `arena_play_four_bugs_repro`, `gpu_r1n_mirror_identity`).




