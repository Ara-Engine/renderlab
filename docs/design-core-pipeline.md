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
2. **Slice 2 — Unified ReSTIR DI (Point + Spot + Emissive Lights in One Pass):**
   - Deletes the entire 5–6 pass `fg_direct_*` stack (165 MB VRAM) AND replaces the `O(N_lights)` brute-force local shadow loop (`4 rays/light` RT, `108 depth loads/light` Non-RT PCSS) in `shading` with constant `O(1)` unified ReSTIR DI across ALL analytical point/spot lights and ALL emissive triangles (1 to 100,000+).
3. **Slice 3 — 1-SPP Reflections + Virtual-Depth ReBLUR Denoiser:**
   - Replaces 4–16 VNDF strata, `lone-stratum` firefly clamp, inline reflections, and 2-stage scatter/à-trous with 1 ray/px (half-res for roughness > 0.25), GGX VNDF tail bias + hit roughness regularization + World Radiance Cache hits + own-program hit emission + virtual hit-depth parallax reprojection.
4. **Slice 4 — 1-SPP SIGMA Penumbra-Aware Sun Shadow + RT Raster VB Default + Fast Non-RT Sun:**
   - Replaces 16–32–256 brute-force RT sun rays and `rtvis_held` / `primary_sun_history` with 1 blue-noise ray/px + penumbra-width-scaled spatiotemporal variance-clipped denoiser, unlocking raster VB as the RT default (and updating `fog_cull_active`).
5. **Slice 5 — Clean YCoCg Variance-Clipped TAA/TSR + 2-Frame-in-Flight `ara-renderlab` Handoff:**
   - Strips TR1's legacy `tr1_zones` / `mover_meta` / 256-ray restart hacks and enables 2-slot rotation in `ara-renderlab` `SharedHandoff`.
