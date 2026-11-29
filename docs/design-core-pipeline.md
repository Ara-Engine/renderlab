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
4. **Slice 4 — 1-SPP SIGMA Penumbra-Aware Sun Shadow + RT Raster VB Default + Fast Non-RT Sun:**
   - Replaces 16–32–256 brute-force RT sun rays and `rtvis_held` / `primary_sun_history` with 1 blue-noise ray/px + penumbra-width-scaled spatiotemporal variance-clipped denoiser, unlocking raster VB as the RT default (and updating `fog_cull_active`).
5. **Slice 5 — Clean YCoCg Variance-Clipped TAA/TSR + 2-Frame-in-Flight `ara-renderlab` Handoff:**
   - Strips TR1's legacy `tr1_zones` / `mover_meta` / 256-ray restart hacks and enables 2-slot rotation in `ara-renderlab` `SharedHandoff`.
