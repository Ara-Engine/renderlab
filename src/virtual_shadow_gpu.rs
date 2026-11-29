//! N8/N8b/N8c (docs/non-rt-n8.md, docs/non-rt-n8b.md, docs/non-rt-n8c.md):
//! `SoftShadows::Virtual`, Interactive's eight sun directions with no ray queries or
//! acceleration structure in the visibility pass.
//!
//! Near field: the receiver triangle and its vertex 1-ring (the exact-position edge
//! adjacency stored after each mesh's indices), tested with the watertight test over the
//! whole ray, unless a per-triangle ring horizon shows no ring triangle can block. Far
//! field: a sun clipmap whose levels hold about one texel per receiver pixel, each with two
//! 64-bit layers of (height, triangle id): the highest surface toward the sun and the next
//! one below it (a depth peel). Like a virtual shadow map, work is page-driven: receivers
//! request 128-texel pages at their level and every coarser one the march continues into,
//! only stale requested pages are rasterized, and rasterized pages stay cached until the sun
//! turns, the level's window moves, or a moved caster's light-space bounds touch them.
//! Casters are the meshes' visibility-buffer clusters, cut per level at a texel-scale error
//! (N8c) and rasterized in software (small clusters) or hardware into the stale pages only.
//! Memory is dense per level (no physical page pool). The march uses the map as an index
//! only: a candidate texel is decided by an exact walk to the triangle under the ray.
//!
//! Receivers and `(placement, primitive)` records come from traced primaries or the N1c
//! visibility buffer; the shadow pass itself only rasterizes and reads buffers.
//!
//! N8e (docs/non-rt-n8e.md) spends quality surplus over Unreal on cost: a walk cap, a map
//! that keeps its sun basis through small turns, and a rolling refresh that looks up one
//! trace tile in sixteen per frame while the camera, casters and settings hold still.
// PC1: only the device type changes; pipeline creation uses the shared cache.
use super::primary_ray_gpu::temporal_reconstruction::ZONES_BYTES;
use super::*;
use crate::pipeline_compilation::PipelineDevice;
use visibility_buffer::{ClusterInstances, cluster_data_group, data_entry};
#[path = "sunvis_s4.rs"]
mod sunvis_s4;
#[path = "virtual_shadow_cache.rs"]
mod surface_cache;
use crate::readback_ring::ReadbackRing;
use surface_cache::SurfaceCache;
// VF1: a read-only fog accessor; cache internals and page work stay owned here.
#[path = "atmosphere_shadow.rs"]
pub(super) mod atmosphere_shadow;

/// Levels a frame can use; also the WGSL `VSM_MAX_LEVELS`.
pub(super) const MAX_LEVELS: usize = 8;
const MAX_RECTS: usize = 48;
const PAGE: u32 = 128;
/// The Disk mark pass's receiver counters (WGSL `vsm_reach`): four words, then (copied after
/// the page work) the sparse pool's header words 4..11 (`POOL_*`).
const REACH_BYTES: u64 = 48;

// Sparse clipmap (U-CLIPMAP, on by default with dense-matched windows so receivers take the exact
// dense levels while only requested pages allocate physical storage from the pool — saving ~400+
// MiB on Outpost, ~320+ MiB on Glint, and ~350+ MiB on Showcase; `RENDERLAB_VSM_SPARSE=0` reverts
// to the dense array and `RENDERLAB_VSM_SPARSE_DENSE=0` widens windows to 32x32). Each level is
// addressed toroidally through a page table (shaders/virtual_shadow.wgsl `vsm_vpage`), so a window
// following the eye keeps every page it still covers. Only pages receivers request this frame are
// resident: they take 128x128-texel physical pages (both layers, 256 KiB, plus in-page max-mips)
// from a pool that grows on demand, at most `pool_settings().1` new pages are rasterized per frame
// (coarse levels first, the lookup reads a coarser level while a page is missing), and pages nobody
// requested return to the pool after a while or under pressure.
/// The sparse windows' side in pages when `sparse_dense_windows()` is off.
const SPARSE_PAGES: u32 = 32;
/// Default on with sparse VSM (`RENDERLAB_VSM_SPARSE_DENSE=0` turns it off): the sparse pool stores
/// the dense clipmap's own windows (the settings' side in pages, kept until the eye's page moves
/// more than one page from their centre), so receivers take the levels they take dense and the
/// picture is the dense one; only the storage differs (pages receivers request, from the pool).
fn sparse_dense_windows() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("RENDERLAB_VSM_SPARSE_DENSE").map_or(true, |v| v.trim() != "0")
    })
}
/// WGSL `VSM_POOL_FREE`: header words before the free stack.
const POOL_FREE: u64 = 16;
/// WGSL `VSM_PAGE_MIPS`: in-page max-mip words per physical page.
const PAGE_MIP_WORDS: u64 = 5461;
/// The pool's largest size: one layer of 1024 pages is the 128 MiB storage binding.
const POOL_MAX: u32 = 1024;
/// Whether the sparse clipmap is on (default on; `RENDERLAB_VSM_SPARSE=0` reverts to dense).
fn sparse_switch() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_VSM_SPARSE").map_or(true, |v| v.trim() != "0"))
}
/// Measurement: `RENDERLAB_VD_DUMP=<dir>;<first>;<count>` writes, for `count` renderer frames
/// from frame `first`, the sun visibility the lookup produced before reconstruction (one u32 a
/// pixel, 256 lit) as `<dir>/vis-<frame>-<w>x<h>.bin`, and on the first frame the receivers'
/// world positions (`world-<frame>-<w>x<h>.bin`, four f32 a pixel) and the clipmap's levels
/// (`levels-<frame>.txt`: origin x, y, texel per level; then u, v, l).
fn dump_spec() -> Option<&'static (std::path::PathBuf, u64, u64)> {
    static SPEC: std::sync::OnceLock<Option<(std::path::PathBuf, u64, u64)>> = std::sync::OnceLock::new();
    SPEC.get_or_init(|| {
        let value = std::env::var("RENDERLAB_VD_DUMP").ok()?;
        let mut parts = value.split(';');
        let dir = parts.next()?.into();
        let first = parts.next()?.trim().parse().ok()?;
        let count = parts.next()?.trim().parse().ok()?;
        Some((dir, first, count))
    })
    .as_ref()
}
/// A texture copy in flight for `RENDERLAB_VD_DUMP`.
struct Dump {
    path: std::path::PathBuf,
    buffer: wgpu::Buffer,
    row: u32,
    width_bytes: u32,
    height: u32,
    frame: u64,
    done: Option<Arc<std::sync::OnceLock<bool>>>,
}
static DUMPS: std::sync::Mutex<Vec<Dump>> = std::sync::Mutex::new(Vec::new());
/// Copies `texture` for the dump (written once mapped, `dump_poll`).
fn dump_texture(device: &wgpu::Device, encoder: &mut wgpu::CommandEncoder, texture: &wgpu::Texture, path: std::path::PathBuf, frame: u64) {
    let bytes = texture.format().block_copy_size(None).unwrap();
    let width_bytes = texture.width() * bytes;
    let row = width_bytes.div_ceil(256) * 256;
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("sun visibility dump"),
        size: u64::from(row) * u64::from(texture.height()),
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    encoder.copy_texture_to_buffer(
        texture.as_image_copy(),
        wgpu::TexelCopyBufferInfo {
            buffer: &buffer,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(row),
                rows_per_image: Some(texture.height()),
            },
        },
        texture.size(),
    );
    DUMPS.lock().unwrap().push(Dump { path, buffer, row, width_bytes, height: texture.height(), frame, done: None });
}
/// Maps the dumps of frames before `frame` (submitted) and writes those already mapped.
fn dump_poll(frame: u64) {
    let mut dumps = DUMPS.lock().unwrap();
    for d in dumps.iter_mut().filter(|d| d.done.is_none() && d.frame < frame) {
        let done = Arc::new(std::sync::OnceLock::new());
        let callback = done.clone();
        d.buffer.slice(..).map_async(wgpu::MapMode::Read, move |r| {
            let _ = callback.set(r.is_ok());
        });
        d.done = Some(done);
    }
    dumps.retain(|d| match d.done.as_ref().and_then(|done| done.get()) {
        None => true,
        Some(&ok) => {
            if let (true, Ok(data)) = (ok, d.buffer.slice(..).get_mapped_range()) {
                let rows: Vec<u8> = data
                    .chunks(d.row as usize)
                    .take(d.height as usize)
                    .flat_map(|r| &r[..d.width_bytes as usize])
                    .copied()
                    .collect();
                let _ = std::fs::write(&d.path, rows);
            }
            false
        }
    });
}
/// Straight occluder outlines in the Disk lookup (shaders/virtual_shadow_disk.wgsl VD_EDGES):
/// the page pass that stores each outline texel's edge line runs, its buffer (2 bytes a texel)
/// exists and the lookup clips by it. `RENDERLAB_VD=VD_EDGES=true|false` overrides the default.
const EDGES_DEFAULT: bool = false;
fn edges_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("RENDERLAB_VD")
            .iter()
            .flat_map(|list| list.split(','))
            .filter_map(|item| item.split_once('='))
            .find(|(name, _)| name.trim() == "VD_EDGES")
            .map_or(EDGES_DEFAULT, |(_, value)| matches!(value.trim(), "true" | "1"))
    })
}
/// The pool's first size in pages and the per-frame raster budget in pages:
/// `RENDERLAB_VSM_POOL=pages[,budget]` (measurement), defaults 384 and 64. Outpost requests
/// about 300 pages, Glint 450, Showcase 550 (the pool grows to fit). A budget of 64 took the
/// cut frame's sun pass on Outpost from 45 ms (192) to 31 ms, the rest arriving over about
/// five frames (the dense clipmap: 38-46 ms, then 28-35 ms).
fn pool_settings() -> (u32, u32) {
    static POOL: std::sync::OnceLock<(u32, u32)> = std::sync::OnceLock::new();
    *POOL.get_or_init(|| {
        let value = std::env::var("RENDERLAB_VSM_POOL").unwrap_or_default();
        let mut parts = value.split(',').map(|p| p.trim().parse::<u32>().ok());
        let pages = parts.next().flatten().unwrap_or(384).clamp(16, POOL_MAX);
        let budget = parts.next().flatten().unwrap_or(64).max(1);
        (pages, budget)
    })
}
/// WGSL `VsmFrame`: six vec4s, two uvec4s, eight levels, sixteen light-space and sixteen
/// screen rectangles, the TRACED_DRAWS per-batch horizon offsets and (first record, recorded) pairs,
/// N8e's uvec4, P-NSQ's sampling uvec4 (`SAMPLING_OFFSET`) and TR1's restart zones
/// (`ZONES_OFFSET`).
const FRAME_BYTES: usize = 6 * 16
    + 2 * 16
    + MAX_LEVELS * 32
    + 2 * MAX_RECTS * 16
    + 12 * crate::TRACED_DRAWS as usize
    + 16
    + 16
    + ZONES_BYTES;
/// `VsmFrame::nsq`: direction batches and the frame's sequence rotation (docs/p-nsq.md).
const SAMPLING_OFFSET: u64 = ZONES_OFFSET - 16;
/// `VsmFrame::zones` (P-RELIT): TR1's restart zones, where a receiver evaluates the restart
/// count instead of the frame's batches.
const ZONES_OFFSET: u64 = (FRAME_BYTES - ZONES_BYTES) as u64;
/// Per-draw `VsmHorizonPass` uniforms at the minimum dynamic-offset alignment.
const HORIZON_STRIDE: u64 = 256;
/// `VsmPass` uniforms (a clip level or a mip index) at the minimum dynamic-offset alignment.
const PASS_STRIDE: u64 = 256;
/// Entries 0..16 hold an index (a level or a mip) in their first word; entries 16 + 4 level +
/// tile hold (level, tile) for the hardware raster's areas (WGSL `vsm_area_tiles`).
const PASS_ENTRIES: usize = 16 + 4 * MAX_LEVELS;
const PASS_TILES: usize = 16;
/// Per-level WGSL `VsmArgs`: the software dispatch and the hardware draw.
const ARGS_BYTES: u64 = 32;
/// The WGSL `VsmScratch` header (N8m): the persistent lookup's tile queue, three reserved words
/// (the hybrid's queue keeps its spread in the first) and the tile order's bucket counts and
/// cursors (`VSM_HEAD` words), zeroed before each persistent lookup.
const SCRATCH_HEADER: u64 = 16 + 4 * 32;
/// N8m: the lookup schedule's defaults, the module's `VSM_PERSIST` and `VSM_ORDER` declarations
/// (shaders/virtual_shadow.wgsl). A module without them (a test variant file of main's lookup
/// before N8m) launches one workgroup per tile, unordered.
fn schedule_defaults(source: &str) -> (u32, bool) {
    let groups = source
        .split("override VSM_PERSIST:u32=")
        .nth(1)
        .and_then(|rest| rest.split('u').next()?.parse().ok())
        .unwrap_or(0);
    (groups, source.contains("override VSM_ORDER:bool=true;"))
}
/// The most storage buffers any sun-shadow pipeline layout makes visible to the compute stage
/// (the Disk lookup's: its own group, the draws' geometry arrays and the lighting group), which
/// `visibility_limits` requests. gpu_non_rt_requested_limit_pipelines sums the layouts' entries
/// and fails when a layout outgrows it.
pub(crate) const STORAGE_BUFFERS: u32 = 16;
/// Trace tiles (WGSL `VSM_TRACE_TILE`, 8x4 pixels) over a `size` image.
fn trace_tiles(size: [u32; 2]) -> u64 {
    u64::from(size[0].div_ceil(8)) * u64::from(size[1].div_ceil(4))
}
/// The scratch's bytes before the decision trace: the header, then per trace tile its place
/// in the order and its recorded work.
pub(super) fn scratch_trace_offset(size: [u32; 2]) -> u64 {
    SCRATCH_HEADER + 8 * trace_tiles(size)
}
/// Device features the page raster needs: 64-bit (height, id) max atomics. Casters are the
/// meshes' visibility-buffer clusters, so the device must also support
/// `visibility_buffer::supported` when meshes are uploaded.
pub const VIRTUAL_FEATURES: wgpu::Features =
    wgpu::Features::SHADER_INT64.union(wgpu::Features::SHADER_INT64_ATOMIC_MIN_MAX);

/// Tuning of `SoftShadows::Virtual`. Disk is the default lookup (docs/n-vsm1.md); Surface and
/// Exact remain selectable, Exact as the reference. Other defaults follow docs/non-rt-n8.md,
/// non-rt-n8c.md and non-rt-n8e.md; N8c's output is
/// `walk_cap: 0, refresh: 1, sun_hysteresis: 0.0` with `lookup: VirtualLookup::Exact`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct VirtualShadowSettings {
    /// Metres beyond which other surfaces are found only through the map. The receiver's
    /// own 1-ring is always tested exactly over the whole ray.
    pub near: f32,
    /// log2 of map texels per screen pixel at the receiver; 0 is one texel per pixel.
    pub texels_per_pixel_log2: f32,
    /// Window side in 128-texel pages, a power of two from 4 to 32.
    pub pages: u32,
    /// Map samples per direction beyond `near`, geometrically spaced.
    pub march_samples: u32,
    /// Texel of the finest absolute level, metres; level k has `finest_texel * 2^k`.
    pub finest_texel: f32,
    /// Height-comparison bias in units of 2^-24 of the scene's height range.
    pub bias_ulps: u32,
    /// Walk the receiver's vertex 1-ring for the exact near test; false tests only the
    /// receiver's own triangle (cheaper; nearby own-surface blockers then come from the map).
    pub ring: bool,
    /// Also test the peel layer where it belongs to the same placement as the top layer
    /// (N8b): surfaces hidden under their own mesh, such as scan overhangs. Off, those are
    /// treated as folds the top layer decides: fewer exact walks (the quarry's static shadow
    /// cost falls from about 4.9 to 2.8 ms) for more leaks (docs/non-rt-n8b.md).
    pub peel_own: bool,
    /// Caster LOD (N8c): a level rasterizes each mesh's clusterLOD cut whose simplification
    /// error is within this many of its texels. Negative rasterizes original geometry only.
    /// Meshes without an attached hierarchy always cast original geometry. Opt-in: on the
    /// quarry the cut's caster surfaces shadow lit receivers beyond Unreal's floor, with and
    /// without N1c's receiver lift, and moving shadow origins out by the cut error instead
    /// loses too many umbra receivers (docs/non-rt-n8c.md). Hence the negative default.
    pub caster_error_texels: f32,
    /// The march's first step also tests the 2x2 texel block around the ray: near-contact
    /// occluder edges that miss the texel centre (N8b). 0 off; 1 every surface (N8b); 2 only
    /// other placements' surfaces beyond the texel under the ray (N8c): their contacts are
    /// what it was for (docs/non-rt-n8b.md S1), and the receiver's own relief there cost the
    /// quarry 0.85 ms for few blocks.
    pub first_block: u32,
    /// N8e: directions evaluated per batch, 1-8: the first of each receiver's R2 sequence.
    /// Visibility is the visible share of those (docs/non-rt-n8e.md). P-NSQ: on TR1 frames
    /// the Exact and Surface lookups follow RT Interactive's sampling: the engine's
    /// `ReconstructionShadowBudget` sets the batches (its ray count over eight, so 256, 64,
    /// 32 or 8 directions with the default 8) and every frame rotates each pixel's sequence
    /// as RT does, so TR1's history integrates the disk (docs/p-nsq.md).
    pub directions: u32,
    /// N8e walk cap: once a receiver's exact walks have visited this many triangles and one
    /// of its directions is proven blocked, every direction still open is taken as blocked
    /// (0: no cap, the default since P-NSQ). It cut leaks and a sixth of the cost
    /// (docs/non-rt-n8e.md), but a penumbra receiver of a distant caster always reaches it,
    /// so it turned wide penumbrae into umbra (docs/p-nsq.md). `truncated_walks_block` now
    /// decides the undecided directions one by one.
    pub walk_cap: u32,
    /// N8e rolling refresh: on a frame with the last frame's camera, casters, settings and
    /// map, one trace tile in every `refresh` (1, 2, 4, 8 or 16) is looked up again and the
    /// others keep their counts, so each is at most `refresh - 1` frames old. With the sun
    /// turning inside `sun_hysteresis`, kept counts lag the sun by up to that many frames.
    /// 1 looks up every tile every frame.
    pub refresh: u32,
    /// N8g/N8h per-triangle walk records (docs/non-rt-n8h.md): 36-byte copies of a
    /// triangle's position bits, which the lookup reads instead of index -> vertex chains.
    /// They change cost and VRAM, never output.
    pub walk_records: WalkRecords,
    /// N8e map hysteresis (radians): the clipmap keeps its light basis, and its cached pages,
    /// while the sun stays within this angle of the direction it was rasterized for. Every
    /// lookup still tests the current sun's directions exactly; the map only finds candidates,
    /// and its march and page requests widen their cone by this angle. 0 rasterizes again
    /// whenever the sun turns.
    pub sun_hysteresis: f32,
    /// Which lookup decides visibility from the shared clipmap: Surface by default,
    /// Exact for the reference (docs/non-rt-n8p.md).
    pub lookup: VirtualLookup,
    /// P-NSQ (docs/p-nsq.md), Exact and Surface lookups: a direction one of whose candidate
    /// walks ran out of steps before locating the triangle under its aim is blocked once its
    /// march ends (that map texel's surface is above the ray), and only that direction.
    /// Every other direction keeps its exact verdict.
    pub truncated_walks_block: bool,
    /// Triangles one candidate walk may cross at the receiver's level before it is
    /// undecided (32; N8b used 8); each coarser level doubles it, up to four times. Walks that
    /// locate their triangle sooner stop sooner, so a larger budget costs only long walks.
    pub walk_steps: u32,
    /// P-S4B/P-S4C (docs/p-s4b.md, docs/p-s4c.md): on Surface frames of 8 or more direction
    /// batches (cuts and history restarts) where it is measured to beat the march
    /// (`sunvis_s4::chosen`: large screens, small suns), each queued pixel's directions are
    /// decided by S4's occluder-centric gather instead of the march: every direction's exact hit
    /// test over every triangle in its cone, on game-class scenes whose GI keeps full-detail
    /// geometry (src/sunvis_s4.rs). Other frames and scenes keep the march. Scaffolding until S4
    /// replaces the march everywhere (docs/p-s4c.md "Retiring the march"), then it goes.
    pub occluder_gather: bool,
}

/// The per-pixel decision of `SoftShadows::Virtual` (`VirtualShadowSettings::lookup`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum VirtualLookup {
    /// Exact watertight tests of the receiver's 1-ring and of every map candidate's triangles
    /// (shaders/virtual_shadow.wgsl): the reference.
    Exact,
    /// N8k: light-space map data only (shaders/virtual_shadow_lookup.wgsl): per-texel height
    /// planes and planarity errors written at page-draw time, rebuilt between texel centres.
    /// No triangle is read per pixel, and no walk records or ring horizons are kept.
    Map,
    /// N8k: `Map`, then the exact lookup only for the receivers whose map decision used an
    /// ambiguous block (shaders/virtual_shadow_hybrid.wgsl); keeps both lookups' resources.
    Hybrid,
    /// The default until 2026-11-11 (N-VSM2 replaced it with `Disk`). N8n/N8o: `Exact`'s walks kept
    /// per receiver surface cell across frames in a hash table
    /// (shaders/virtual_shadow_cache.wgsl, docs/non-rt-n8n.md, docs/non-rt-n8o.md). A pixel
    /// shows its cell's count only where the cell is solid and every pixel that computed it agreed
    /// with its neighbourhood; every other pixel walks as `Exact` does. Static frames run nothing,
    /// and camera motion walks only shadow-boundary pixels and cells not seen yet. Deterministic;
    /// caster motion retires exactly the cells it can reach. Adds the table and its claim words
    /// (64 MiB) and the miss queue (8 bytes per pixel).
    Surface,
    /// N-VSM1 (docs/n-vsm1.md, shaders/virtual_shadow_disk.wgsl): the disk's visible share
    /// from the cached map alone. Every map texel near the receiver is projected back onto
    /// the sun disk and the blocked directions are OR-ed into a 52-sample mask, level by
    /// level as the occluder's height grows; the visible surface around the pixel supplies
    /// the occluders closer than a texel. No triangle is read per pixel, no walk records or
    /// ring horizons are kept, and the cost does not depend on TR1's shadow budget, so a cut
    /// frame costs what a moving frame does. The default since 2026-11-11 (N-VSM2,
    /// decision M8-DISK-DEFAULT): against the film references it beats `Surface` and Unreal's
    /// VSM on S1-S3, and on the quarry it is the same picture at 0.24 ms instead of 4.5.
    #[default]
    Disk,
}
impl VirtualLookup {
    /// Whether the map lookup and its per-texel data run.
    fn map(self) -> bool {
        matches!(self, Self::Map | Self::Hybrid)
    }
    /// Whether the lookup reads triangles: ring horizons and walk records are kept for it.
    fn walks(self) -> bool {
        !matches!(self, Self::Map | Self::Disk)
    }
    /// Whether the lookup queues receivers in `Resources::queue` (8 bytes per pixel).
    fn queues(self) -> bool {
        matches!(self, Self::Hybrid | Self::Surface)
    }
}
impl Default for VirtualShadowSettings {
    fn default() -> Self {
        Self {
            near: 0.002,
            texels_per_pixel_log2: 0.0,
            pages: 16,
            march_samples: 10,
            finest_texel: 1.0 / 16384.0,
            bias_ulps: 4,
            ring: true,
            peel_own: false,
            caster_error_texels: -1.0,
            first_block: 2,
            directions: 8,
            walk_cap: 0,
            refresh: 16,
            sun_hysteresis: 0.01,
            walk_records: WalkRecords::Source,
            lookup: VirtualLookup::Disk,
            truncated_walks_block: true,
            walk_steps: 32,
            occluder_gather: true,
        }
    }
}
impl VirtualShadowSettings {
    fn validate(&self) -> Result<(), Error> {
        if !(self.near.is_finite() && self.near > 0.0)
            || !self.texels_per_pixel_log2.is_finite()
            || !self.pages.is_power_of_two()
            || !(4..=32).contains(&self.pages)
            || !(2..=64).contains(&self.march_samples)
            || !(self.finest_texel.is_finite() && self.finest_texel > 0.0)
            || !self.caster_error_texels.is_finite()
            || self.first_block > 2
            || !(1..=8).contains(&self.directions)
            || ![1, 2, 4, 8, 16].contains(&self.refresh)
            || !(self.sun_hysteresis.is_finite() && (0.0..=0.05).contains(&self.sun_hysteresis))
            || !(1..=256).contains(&self.walk_steps)
        {
            return Err(Error::InvalidInput(
                "virtual shadow settings: near > 0, pages a power of two in [4,32], 2..=64 samples, positive texel, finite caster error, 1..=8 directions, refresh 1/2/4/8/16, hysteresis in [0, 0.05] rad, 1..=256 walk steps",
            ));
        }
        Ok(())
    }
}

/// Which triangles get walk records (`VirtualShadowSettings::walk_records`), 36 bytes each.
/// On the no-RT quarry, Source keeps the speed of All at half its memory (docs/non-rt-n8h.md).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WalkRecords {
    /// None: the lookup reads the index, vertex and adjacency buffers.
    Off,
    /// Each mesh's source triangles: every caster, and every receiver of traced visibility.
    Source,
    /// Source triangles and appended LOD triangles (the visibility buffer's LOD receivers).
    All,
}

/// Cache counters for the last prepared frame (tests and reports).
#[derive(Clone, Copy, Debug, Default)]
pub struct VirtualShadowStats {
    pub levels: u32,
    pub finest_level: i32,
    /// Levels whose cached pages were all invalidated this frame (sun, window, range).
    pub invalidated_levels: u32,
    /// Moved-caster rectangles uploaded this frame.
    pub moved_rects: u32,
    /// Receivers whose level the Disk lookup found past the clip-map ladder and dropped, summed
    /// since the renderer started (a pass wrote levels the lookup's ladder no longer holds; the
    /// lookup's band walk once never ended on them). Zero in a correct frame.
    pub stale_levels: u32,
    /// Caster cluster instances the page raster culls.
    pub clusters: u32,
    pub bytes: u64,
    /// Whether this frame ran the request, compaction and raster passes.
    pub page_work: bool,
    /// P-S4B: the scene qualifies for the occluder gather (its records are resident), and this
    /// frame ran it.
    pub occluder_gather_ready: bool,
    pub occluder_gather_frame: bool,
    /// Octaves the ladder skips far out because its span exceeded `MAX_LEVELS` (`ladder`).
    pub skipped_levels: u32,
    /// Disk lookup, from a mark pass a frame or two earlier (`reach`): the nearest receiver's
    /// distance from the eye, the receivers seen, and those no level's window held (shaded
    /// without the map).
    pub nearest_receiver: Option<f32>,
    pub receivers: u32,
    pub unplaced_receivers: u32,
    /// The nearest of the unplaced receivers (metres from the eye): the reach this frame.
    pub nearest_unplaced: Option<f32>,
    /// Sparse clipmap (0 when dense), from the same readback: the pool's pages and those free,
    /// pages requested, pages rasterized (or that wanted to be, past the budget) and pages
    /// that found no free physical page.
    pub pool_pages: u32,
    pub free_pages: u32,
    pub requested_pages: u32,
    pub rendered_pages: u32,
    pub failed_pages: u32,
}

struct Pipelines {
    mark: Owned<wgpu::ComputePipeline>,
    compact: Owned<wgpu::ComputePipeline>,
    clear: Owned<wgpu::ComputePipeline>,
    cull: Owned<wgpu::ComputePipeline>,
    finish: Owned<wgpu::ComputePipeline>,
    mip: Owned<wgpu::ComputePipeline>,
    /// Software and hardware rasters: top layer, then peel layer.
    software: [Owned<wgpu::ComputePipeline>; 2],
    hardware: [Owned<wgpu::RenderPipeline>; 2],
    lookup: Owned<wgpu::ComputePipeline>,
    horizon: Owned<wgpu::ComputePipeline>,
    /// N8g walk records (shaders/virtual_shadow_records.wgsl).
    record: Owned<wgpu::ComputePipeline>,
    /// The lookup with `VSM_DEBUG`, built on first use (tests only).
    debug: Option<Owned<wgpu::ComputePipeline>>,
    /// N8m: the tile order's count and place passes, built when a persistent lookup first
    /// orders its tiles.
    order: Option<[Owned<wgpu::ComputePipeline>; 2]>,
    /// N8k (shaders/virtual_shadow_lookup.wgsl): per-texel planes of rasterized pages, and
    /// the map-only lookup.
    resolve: Owned<wgpu::ComputePipeline>,
    map: Owned<wgpu::ComputePipeline>,
    /// N8k: this frame's mip dispatch arguments (zero without a rendered page), and the top
    /// layer's min-mips.
    mip_dispatch: Owned<wgpu::ComputePipeline>,
    minmip: Owned<wgpu::ComputePipeline>,
    /// N8k hybrid: the queue's indirect dispatch, and the exact lookup over the queue (built
    /// on first use with the exact lookup's constants).
    queue_args: Owned<wgpu::ComputePipeline>,
    queued: Option<Owned<wgpu::ComputePipeline>>,
    /// N-VSM1 (shaders/virtual_shadow_disk.wgsl): its page requests, 64-bit lookup, and
    /// Slice 4 1-SPP SIGMA 1D clipmap ray march (`vd_sigma_lookup`).
    disk_mark: Owned<wgpu::ComputePipeline>,
    disk: Owned<wgpu::ComputePipeline>,
    disk_sigma: Owned<wgpu::ComputePipeline>,
    /// The sparse pool's passes (vsm_release, vsm_allocate, vsm_clear_sparse, vsm_mip_sparse).
    release: Owned<wgpu::ComputePipeline>,
    allocate: Owned<wgpu::ComputePipeline>,
    clear_sparse: Owned<wgpu::ComputePipeline>,
    mip_sparse: Owned<wgpu::ComputePipeline>,
    /// The Disk lookup's outline bits per drawn page (vsm_outline_dense, vsm_outline_sparse).
    outline: [Owned<wgpu::ComputePipeline>; 2],
    /// The covered fraction's count into the top words of the drawn texels (vsm_fold_dense,
    /// vsm_fold_sparse; `fraction_on`).
    fold: [Owned<wgpu::ComputePipeline>; 2],
    /// The covered fraction's silhouette texels from ids (vsm_silhouette_dense, _sparse).
    silhouette: [Owned<wgpu::ComputePipeline>; 2],
}
struct Layouts {
    mark: Owned<wgpu::BindGroupLayout>,
    compact: Owned<wgpu::BindGroupLayout>,
    cull: Owned<wgpu::BindGroupLayout>,
    raster: Owned<wgpu::BindGroupLayout>,
    mip: Owned<wgpu::BindGroupLayout>,
    data: Owned<wgpu::BindGroupLayout>,
    pass: Owned<wgpu::BindGroupLayout>,
    lookup: Owned<wgpu::BindGroupLayout>,
    horizon: Owned<wgpu::BindGroupLayout>,
    /// The lookup's group 2: every batch's walk records.
    records: Owned<wgpu::BindGroupLayout>,
    /// N8k: the plane resolve's and the map-only lookup's group 0.
    resolve: Owned<wgpu::BindGroupLayout>,
    map: Owned<wgpu::BindGroupLayout>,
    mip_dispatch: Owned<wgpu::BindGroupLayout>,
    minmip: Owned<wgpu::BindGroupLayout>,
    queue: Owned<wgpu::BindGroupLayout>,
    /// N-VSM1: the disk lookup's group 0.
    disk: Owned<wgpu::BindGroupLayout>,
}
/// Ring horizons (N8b lever 1): 4 bytes per triangle of every traced draw, computed once
/// per draw list by `vsm_horizon`. Elevations do not change under the similarity transforms
/// the lookup accepts, so camera, sun and instance motion keep them.
///
/// N8g walk records, built with them: per recorded triangle, its object-space position bits
/// in 36 contiguous bytes (`RECORD_BYTES`), so the lookup's ring fans and walks read one
/// record per triangle instead of index -> vertex chains. Camera, sun and instance
/// independent; copied bits, so the lookup's output is unchanged. N8h packs every batch's
/// records into one numbering, so all but the last segment are whole 72 MiB buffers.
struct Horizons {
    /// Each draw's index buffer, addressed triangle count and recorded triangle count, in
    /// batch order.
    key: Vec<(usize, u32, u32, u64)>,
    /// First word of each batch's triangles.
    offsets: Vec<u32>,
    buffer: Owned<wgpu::Buffer>,
    params: Owned<wgpu::Buffer>,
    group: Owned<wgpu::BindGroup>,
    /// Per batch its first record and recorded triangles (both 0 without records).
    records: Vec<[u32; 2]>,
    /// The record segments, then per build piece (one batch within one segment) its triangle
    /// count and build group (pass uniforms in `record_params`: batch, count, first triangle,
    /// first record in the segment).
    segments: Vec<Owned<wgpu::Buffer>>,
    pieces: Vec<(u32, u32, Owned<wgpu::BindGroup>)>,
    record_params: Owned<wgpu::Buffer>,
    /// The lookup's group 2 over `records`, placeholders after them.
    record_array: Owned<wgpu::BindGroup>,
    _absent: Owned<wgpu::Buffer>,
    _allocation: Allocation,
    /// Whether this frame computes them (the first frame of a draw list).
    dispatch: bool,
    /// SK1: only changed poses rebuild their horizons and copied walk records.
    dirty: Vec<bool>,
}
/// One walk record: three corners' position bits.
const RECORD_BYTES: u64 = 36;
/// Records per segment (WGSL `1 << VSM_SEGMENT_BITS`): 72 MiB, within the default 128 MiB
/// storage binding.
const SEGMENT: u32 = 1 << 21;
const SEGMENT_BYTES: u64 = SEGMENT as u64 * RECORD_BYTES;
/// Build pieces at most: every batch plus every segment boundary.
const MAX_PIECES: u64 = 2 * crate::TRACED_DRAWS as u64;
/// The draw list's caster clusters (N8c): every draw's clusters per placement, their raster
/// lists and the cluster data bindings. Rebuilt when the draw list changes.
struct Casters {
    /// Each draw's index buffer and placement count.
    /// Per draw: its mesh, its placement count and its non-casting bits.
    key: Vec<(usize, usize, Vec<u64>)>,
    /// Bumped on every rebuild, so bind groups over these buffers follow.
    generation: u64,
    instances: ClusterInstances,
    /// Per level the raster's indirect arguments (`ARGS_BYTES`), then per level software
    /// and hardware cluster slots (`instances.count` each).
    work: Owned<wgpu::Buffer>,
    data: Owned<wgpu::BindGroup>,
    _absent: Owned<wgpu::Buffer>,
    /// Bits of the largest primitive ID (source and appended LOD triangles) in the map IDs.
    primitive_bits: u32,
    _allocation: Allocation,
}
/// Map storage sized by (levels, pages) and the per-pixel level target by image size.
struct Resources {
    levels: usize,
    pages: u32,
    size: [u32; 2],
    /// Sparse: `top`, `peel` and `mips` are a pool of `capacity` physical pages, `state` holds
    /// the page table's sections (WGSL `vsm_section`) and `pool` the free stack and lists.
    sparse: bool,
    capacity: u32,
    pool: Owned<wgpu::Buffer>,
    /// Both layers: one 64-bit word per texel per level (normalized height << 32 | id).
    top: Owned<wgpu::Buffer>,
    peel: Owned<wgpu::Buffer>,
    /// Max-mips of the top layer's heights per level (mips 1..log2(side)).
    mips: Owned<wgpu::Buffer>,
    /// The Disk lookup's outline bits: 4 per texel, word = top word index / 8 (VD_EDGES).
    outline: Owned<wgpu::Buffer>,
    /// N8k: per texel per level, the top and peel planes (8 bytes) and their planarity
    /// errors (4 bytes); 16 bytes each unless the lookup is `VirtualLookup::Map`.
    planes: Owned<wgpu::Buffer>,
    errors: Owned<wgpu::Buffer>,
    /// N8k: min-mips of the top layer (as `mips`; 16 bytes unless `VirtualLookup::Map`), and
    /// the max- and min-mip passes' indirect arguments, three words per mip.
    minmips: Owned<wgpu::Buffer>,
    mip_args: Owned<wgpu::Buffer>,
    /// N8k hybrid: the queue of ambiguous receivers (count, three reserved words, then two
    /// words per receiver; 32 bytes unless `VirtualLookup::Hybrid`) and its dispatch.
    queue: Owned<wgpu::Buffer>,
    queue_dispatch: Owned<wgpu::Buffer>,
    /// N-VSM1: the disk lookup's WGSL `VdFrame` (`DISK_FRAME_BYTES`).
    disk_frame: Owned<wgpu::Buffer>,
    /// The Disk mark pass's receiver counters (WGSL `vsm_reach`), cleared on every page-work
    /// frame and copied into `VirtualState::reach`.
    reach: Owned<wgpu::Buffer>,
    /// The Disk lookup's edge pixel counts (WGSL `vd_edge_count`).
    edges: Owned<wgpu::Buffer>,
    /// The covered fraction's lines (`fraction_on`), 16 bits a texel at the top map's index: a
    /// partly covered texel's covered part as a line (WGSL `vsm_cover_line`), and while the
    /// multisampled raster runs its sample bits; four bytes when off.
    cover: Owned<wgpu::Buffer>,
    /// The covered fraction's side table (`side_table`, WGSL `vd_sides`), written once.
    sides: Owned<wgpu::Buffer>,
    /// The Disk lookup's per-pixel answer history, two halves ping-ponged by frame (WGSL
    /// `vd_history`), and the previous frame's world-to-clip matrix and half.
    history: Owned<wgpu::Buffer>,
    disk_clip: Option<[f32; 16]>,
    disk_parity: u32,
    /// The Disk mark's generation: one more on every frame whose requests do not hold
    /// (`VdFrame::reuse.y`, WGSL `vd_level_word`).
    mark_generation: u32,
    /// The hardware raster's attachment, which only sizes its raster area.
    _area: Owned<wgpu::Texture>,
    area: Owned<wgpu::TextureView>,
    _level: Owned<wgpu::Texture>,
    level_view: Owned<wgpu::TextureView>,
    /// The lookup's scratch (`VsmScratch`, N8m): the header, the per-tile order and work
    /// words (`scratch_trace_offset`), then the per-pixel decision trace (`VSM_DEBUG`), two
    /// uvec4s per pixel, which is one placeholder uvec4 unless `VirtualState::debug`.
    debug: Owned<wgpu::Buffer>,
    debug_sized: bool,
    frame: Owned<wgpu::Buffer>,
    requests: Owned<wgpu::Buffer>,
    state: Owned<wgpu::Buffer>,
    /// Per page slot: 1 when it is cleared and rasterized this frame.
    render: Owned<wgpu::Buffer>,
    /// N8f: the caster cull's indirect dispatch, set by `vsm_compact` once a page is stale.
    cull_args: Owned<wgpu::Buffer>,
    pass: Owned<wgpu::Buffer>,
    _allocation: Allocation,
    groups: Option<Groups>,
}
/// Bind groups over this frame's receiver targets and casters; rebuilt when any changes.
struct Groups {
    key: [wgpu::Texture; 4],
    models: wgpu::Buffer,
    horizons: wgpu::Buffer,
    casters: u64,
    mark: Owned<wgpu::BindGroup>,
    compact: Owned<wgpu::BindGroup>,
    cull: Owned<wgpu::BindGroup>,
    raster: Owned<wgpu::BindGroup>,
    mip: Owned<wgpu::BindGroup>,
    pass: Owned<wgpu::BindGroup>,
    lookup: Owned<wgpu::BindGroup>,
    resolve: Owned<wgpu::BindGroup>,
    map: Owned<wgpu::BindGroup>,
    mip_dispatch: Owned<wgpu::BindGroup>,
    minmip: Owned<wgpu::BindGroup>,
    queue: Owned<wgpu::BindGroup>,
    disk: Owned<wgpu::BindGroup>,
    /// The exact lookup's group with the queue in its scratch binding.
    queued: Owned<wgpu::BindGroup>,
    /// N8n: the surface cache's probe, dispatch and insert groups.
    surface: Option<[Owned<wgpu::BindGroup>; 3]>,
}
/// What the cache remembers between frames to decide which pages are still valid.
#[derive(Default)]
struct Cache {
    light: Option<[u32; 3]>,
    /// The sun direction the map was rasterized for (N8e `sun_hysteresis`).
    toward: Option<glam::DVec3>,
    /// Absolute level per ladder index (`ladder`).
    ladder: Vec<i32>,
    /// Window minimum page per level, in absolute light-space page units.
    origins: [Option<[i64; 2]>; MAX_LEVELS],
    epochs: [u32; MAX_LEVELS],
    /// U-FIXED forward windows (`forward_windows`): the sector of the view's light-space
    /// direction the shifted levels' windows sit toward; None while unshifted.
    forward: Option<u8>,
    /// Grow-only caster height range along the light, which the depth encoding uses.
    heights: Option<[f64; 2]>,
    models: Vec<[u32; 16]>,
    /// Per placement, whether it casts (`Instances::set_casts_shadows`).
    casts: Vec<bool>,
    bounds: Vec<crate::shadow_plan::Bounds>,
    /// Skinned poses per placement (`skinning::placement_poses`).
    poses: Vec<crate::renderer::skinning::PlacementPose>,
}
pub(super) struct VirtualState {
    pub settings: VirtualShadowSettings,
    pub stats: VirtualShadowStats,
    layouts: Layouts,
    lookup_layout: Owned<wgpu::PipelineLayout>,
    pipelines: Pipelines,
    resources: Option<Resources>,
    retired: Vec<(u64, Resources)>,
    cache: Cache,
    casters: Option<Casters>,
    retired_casters: Vec<(u64, Casters)>,
    levels: usize,
    /// The Disk mark pass's receiver counters (`Resources::reach`), read back a frame or two
    /// late (recorded while encoding, which borrows the renderer shared), tagged with the eye
    /// and the view epoch of their frame.
    reach: std::sync::Mutex<ReadbackRing<(glam::DVec3, u32)>>,
    /// Exact hard edges: the edge counts' readback (`RENDERLAB_VD_EDGE_LOG`).
    edge_counts: std::sync::Mutex<ReadbackRing<()>>,
    /// The nearest receiver's distance in the current view epoch and the eye it was measured
    /// from (None after a cut until its own mark pass is read back).
    seen: Option<(f64, glam::DVec3)>,
    /// This frame's eye, for the counters' tag.
    eye: glam::DVec3,
    /// Camera cuts so far (`cut`): readbacks from an earlier view are ignored.
    epoch: u32,
    /// Sparse: page-work frames so far (the pool's page ages) and the pool size the readbacks
    /// asked for (grows when a frame's requests did not fit).
    pool_frame: u32,
    capacity: u32,
    /// Page requests depend only on the camera, the sun, the casters and the cache
    /// windows. A frame identical in all of them finds nothing stale, so it skips the
    /// request, compaction and raster passes and only runs the lookup.
    key: Vec<u64>,
    page_work: bool,
    /// N8e rolling refresh: frames since the last full lookup, whether the next frame may
    /// roll (cleared by the renderer when another pass writes the visibility target), and
    /// this frame's schedule word (`VsmFrame::n8e.y`; 0 looks up every tile).
    history_frames: u32,
    pub rolling: bool,
    schedule: u32,
    /// N8f: this rolling frame moved casters only, so the lookup visits every tile and also
    /// looks up the pixels they can reach (`VsmFrame::n8e.w` bit 0).
    casters_only: bool,
    /// This frame keeps last frame's page requests and receiver levels (WGSL vd_mark does not
    /// run), and the key that decides it.
    requests_held: bool,
    requests_key: Vec<u64>,
    horizons: Option<Horizons>,
    /// Tests: run the `VSM_DEBUG` lookup and keep its per-pixel trace in `debug_buffer`.
    pub debug: bool,
    /// Tests: lookup override constants for variant screens (`built`: those compiled).
    pub constants: Vec<(&'static str, f64)>,
    built: Vec<(&'static str, f64)>,
    module: Owned<wgpu::ShaderModule>,
    /// N8m: the module's lookup schedule defaults (`schedule_defaults`).
    lookup_defaults: (u32, bool),
    /// N8k: shaders/virtual_shadow_lookup.wgsl and the map lookup's layout (rebuilt with
    /// the screens' `VMAP_` constants).
    map_module: Owned<wgpu::ShaderModule>,
    map_layout: Owned<wgpu::PipelineLayout>,
    /// N8m: the hybrid queue dispatch's layout (its pass is rebuilt with the `VMAP_` constants).
    queue_layout: Owned<wgpu::PipelineLayout>,
    /// N-VSM1: shaders/virtual_shadow_disk.wgsl and its lookup's layout (rebuilt with the
    /// screens' `VD_` constants).
    disk_module: Owned<wgpu::ShaderModule>,
    disk_layout: Owned<wgpu::PipelineLayout>,
    /// N8k hybrid: the exact module with shaders/virtual_shadow_hybrid.wgsl appended (first use).
    hybrid_module: Option<Owned<wgpu::ShaderModule>>,
    /// N8n: the surface cache while `VirtualLookup::Surface` is the lookup; kept across resets,
    /// which retire its cells.
    surface: Option<SurfaceCache>,
    /// P-S4B: the occluder gather while the Surface lookup and `occluder_gather` are on.
    s4: Option<sunvis_s4::S4>,
}
/// Screen constants with this prefix belong to the map lookup's module, the others to the
/// exact one.
const MAP_CONSTANTS: &str = "VMAP_";
/// And these to the disk lookup's.
const DISK_CONSTANTS: &str = "VD_";
/// The disk lookup's window radius in texels per level (WGSL `VD_R`): a level serves the
/// occluder heights whose reach is half to all of this many of its texels.
const DISK_RADIUS: u32 = 3;
/// WGSL `VdFrame` up to its constant tail: this and the previous frame's world-to-clip
/// matrices, `reuse`, the moved rectangles' tops, the image size.
const DISK_HEAD_BYTES: u64 = 64 + 64 + 16 + MAX_RECTS as u64 * 4 + 16;
/// WGSL `VdFrame`: the head, the 65 y-rank masks and the 64 sample positions.
const DISK_FRAME_BYTES: u64 = DISK_HEAD_BYTES + 33 * 16 + 32 * 16;
/// `VdFrame::reuse`.
const DISK_REUSE_OFFSET: u64 = 128;
/// `VdFrame::size.w`.
const DISK_HISTORY_OFFSET: u64 = DISK_HEAD_BYTES - 4;
/// The disk lookup's 64 sample directions (tools/n-vsm1/pattern.py): sample s has the s-th
/// smallest x in the disk, and this is its y rank. Both coordinates sit at the 64 quantiles of
/// the disk's marginal distribution (`disk_quantile`). No sample lies outside the disk, and the
/// nearest pair is 0.205 radii apart (a square lattice of 64 in the disk: 0.222).
const DISK_Y_RANK: [u8; 64] = [
    34, 48, 19, 40, 30, 11, 51, 4, 23, 36, 57, 45, 13, 29, 6, 21, 1, 59, 42, 50, 33, 9, 63, 17, 25,
    55, 46, 38, 5, 61, 12, 20, 0, 28, 56, 49, 41, 7, 14, 62, 22, 31, 54, 2, 39, 47, 16, 60, 8, 24,
    53, 32, 43, 3, 18, 10, 26, 58, 35, 44, 52, 15, 27, 37,
];
/// The coordinate below which share `u` of a unit disk's area lies (the inverse of WGSL
/// `vd_share`).
fn disk_quantile(u: f64) -> f64 {
    let share = |g: f64| 0.5 + (g * (1.0 - g * g).sqrt() + g.asin()) / std::f64::consts::PI;
    let (mut lo, mut hi) = (-1.0, 1.0);
    for _ in 0..60 {
        let mid = 0.5 * (lo + hi);
        if share(mid) < u {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    0.5 * (lo + hi)
}
/// The covered fraction's side table (WGSL `vd_sides`): for each of `SIDE_ANGLES` directions n
/// of a texel's covered side, the masks of the r disk samples furthest along n, r in 0..=64
/// (two u32s each). Sample s sits at the disk quantiles of its x rank s and y rank
/// `DISK_Y_RANK[s]`, as in `disk_pattern`.
const SIDE_ANGLES: usize = 32;
fn side_table() -> Vec<u8> {
    let quantile = |rank: usize| disk_quantile((rank as f64 + 0.5) / 64.0);
    let mut bytes = Vec::with_capacity(SIDE_ANGLES * 65 * 8);
    for a in 0..SIDE_ANGLES {
        let angle = a as f64 * std::f64::consts::TAU / SIDE_ANGLES as f64;
        let along = |s: usize| angle.cos() * quantile(s) + angle.sin() * quantile(usize::from(DISK_Y_RANK[s]));
        let mut order: Vec<usize> = (0..64).collect();
        order.sort_by(|&x, &y| along(y).total_cmp(&along(x)));
        let mut mask = 0u64;
        for r in 0..=64 {
            if r > 0 {
                mask |= 1 << order[r - 1];
            }
            bytes.extend_from_slice(&(mask as u32).to_ne_bytes());
            bytes.extend_from_slice(&((mask >> 32) as u32).to_ne_bytes());
        }
    }
    bytes
}
/// `VdFrame`'s constant tail: per k in 0..=64 the mask of the samples whose y rank is at least
/// k (two u32s each, padded to 33 vec4s), then the 64 sample positions.
fn disk_pattern() -> Vec<u8> {
    let mut bytes = Vec::with_capacity(33 * 16 + 32 * 16);
    for k in 0..66u8 {
        let mask = (0..64).fold(0u64, |m, s| m | u64::from(DISK_Y_RANK[s] >= k) << s);
        bytes.extend_from_slice(&(mask as u32).to_ne_bytes());
        bytes.extend_from_slice(&((mask >> 32) as u32).to_ne_bytes());
    }
    let quantile = |rank: usize| disk_quantile((rank as f64 + 0.5) / 64.0) as f32;
    for s in 0..64 {
        bytes.extend_from_slice(&quantile(s).to_ne_bytes());
        bytes.extend_from_slice(&quantile(usize::from(DISK_Y_RANK[s])).to_ne_bytes());
    }
    bytes
}

fn layout_entry(
    binding: u32,
    visibility: wgpu::ShaderStages,
    ty: wgpu::BindingType,
) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility,
        ty,
        count: None,
    }
}
fn storage(
    binding: u32,
    read_only: bool,
    visibility: wgpu::ShaderStages,
) -> wgpu::BindGroupLayoutEntry {
    layout_entry(
        binding,
        visibility,
        wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Storage { read_only },
            has_dynamic_offset: false,
            min_binding_size: None,
        },
    )
}
fn frame_uniform(visibility: wgpu::ShaderStages) -> wgpu::BindGroupLayoutEntry {
    layout_entry(
        0,
        visibility,
        wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Uniform,
            has_dynamic_offset: false,
            min_binding_size: wgpu::BufferSize::new(FRAME_BYTES as u64),
        },
    )
}
fn sampled(
    binding: u32,
    sample_type: wgpu::TextureSampleType,
    view_dimension: wgpu::TextureViewDimension,
) -> wgpu::BindGroupLayoutEntry {
    layout_entry(
        binding,
        wgpu::ShaderStages::COMPUTE,
        wgpu::BindingType::Texture {
            sample_type,
            view_dimension,
            multisampled: false,
        },
    )
}
fn written(binding: u32) -> wgpu::BindGroupLayoutEntry {
    layout_entry(
        binding,
        wgpu::ShaderStages::COMPUTE,
        wgpu::BindingType::StorageTexture {
            access: wgpu::StorageTextureAccess::WriteOnly,
            format: wgpu::TextureFormat::R32Uint,
            view_dimension: wgpu::TextureViewDimension::D2,
        },
    )
}

/// The module source: the shared draw-slot count, then shaders/virtual_shadow.wgsl. Tests
/// may substitute a shader variant file through `RENDERLAB_VSM_SHADER` (N8d cost bisection
/// without a rebuild per variant).
pub(super) fn shader_source() -> String {
    #[cfg(test)]
    let variant = std::env::var("RENDERLAB_VSM_SHADER")
        .ok()
        .map(|path| std::fs::read_to_string(path).unwrap());
    #[cfg(not(test))]
    let variant: Option<String> = None;
    // P-RELIT: the restart-zone tests over VsmFrame's copy (vsm_prepare's batches).
    let source = format!(
        "enable wgpu_binding_array;\nconst PRIMARY_BATCHES:u32={}u;\n{}\n{}",
        crate::TRACED_DRAWS,
        variant
            .as_deref()
            .unwrap_or(&crate::program::engine_shader("virtual_shadow.wgsl", include_str!("../shaders/virtual_shadow.wgsl"))),
        super::primary_ray_gpu::temporal_reconstruction::zones_source("vsm.zones")
    )
    .replacen(
        "override VSM_FRACTION:bool=false;",
        &format!("override VSM_FRACTION:bool={};", fraction_on()),
        1,
    )
    .replacen(
        "override VSM_MSAA:bool=false;",
        &format!("override VSM_MSAA:bool={};", fraction_mode() == 2),
        1,
    )
    .replacen(
        "override VSM_SIL_GEOM:bool=false;",
        &format!("override VSM_SIL_GEOM:bool={};", fraction_mode() == 3),
        1,
    );
    // Measurement: `RENDERLAB_VSM=NAME=value,...` sets the page module's overrides.
    let mut source: String = source;
    for (name, value) in std::env::var("RENDERLAB_VSM")
        .iter()
        .flat_map(|list| list.split(','))
        .filter_map(|item| item.split_once('='))
    {
        let declaration = format!("override {name}:");
        let Some(at) = source.find(&declaration) else {
            panic!("RENDERLAB_VSM: no override named {name}");
        };
        let equals = at + source[at..].find('=').unwrap() + 1;
        let end = equals + source[equals..].find(';').unwrap();
        source.replace_range(equals..end, value);
    }
    with_pitch(source)
}
/// The covered fraction (off by default; `RENDERLAB_VSM_FRACTION=1` turns it on, with the
/// receiver jitter off, WGSL `VD_JITTER`): each silhouette texel's
/// near-layer coverage becomes a count of eighths and its covered side (WGSL `vsm_cover`), and
/// the Disk lookup lets a partly covered column block that share of its directions from that
/// side where the sun's cone there is a texel wide or more, the texel binary where it is
/// narrower (WGSL `vd_side`). `=1` takes them from the map's ids after a raster at texel centres
/// (WGSL `vsm_silhouette`); `=msaa` from a multisampled raster, the comparison; `=line` the
/// parked edge-line form.
fn fraction_on() -> bool {
    fraction_mode() != 0
}
/// 0 off, 1 from ids, 2 multisampled, 3 from ids as edge lines (`=line`, parked: WGSL
/// `VSM_SIL_GEOM`, `VD_SIDE_LINE`) (`fraction_on`).
fn fraction_mode() -> u8 {
    static MODE: std::sync::OnceLock<u8> = std::sync::OnceLock::new();
    *MODE.get_or_init(|| match std::env::var("RENDERLAB_VSM_FRACTION").as_deref().map(str::trim) {
        Ok("1") => 1,
        Ok("msaa") => 2,
        Ok("line") => 3,
        _ => 0,
    })
}
/// The covered fraction's samples a texel (WGSL `VSM_SAMPLES`): the hardware raster runs on a
/// multisampled attachment of this count and reads each fragment's sample mask. 8 where the device
/// takes more than 4 samples (TEXTURE_ADAPTER_SPECIFIC_FORMAT_FEATURES), else 4; 1 when off.
fn fraction_samples(device: &wgpu::Device) -> u32 {
    // Measurement: `RENDERLAB_VSM_FRACTION_SAMPLES=4` takes the 4x attachment on any device.
    let forced = std::env::var("RENDERLAB_VSM_FRACTION_SAMPLES").ok().and_then(|v| v.trim().parse().ok());
    if fraction_mode() != 2 {
        1
    } else if let Some(samples) = forced {
        samples
    } else if device.features().contains(wgpu::Features::TEXTURE_ADAPTER_SPECIFIC_FORMAT_FEATURES) {
        8
    } else {
        4
    }
}
/// The multisampled attachment's format: one byte a sample, never written.
const FRACTION_AREA_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::R8Unorm;

/// The walk-record build module (N8g): the shared draw-slot count, then
/// shaders/virtual_shadow_records.wgsl.
fn records_source() -> String {
    format!(
        "enable wgpu_binding_array;\nconst PRIMARY_BATCHES:u32={}u;\n{}",
        crate::TRACED_DRAWS,
        &crate::program::engine_shader("virtual_shadow_records.wgsl", include_str!("../shaders/virtual_shadow_records.wgsl"))
    )
}

/// The N8k hybrid's exact module: shader_source() with shaders/virtual_shadow_hybrid.wgsl
/// appended, whose entry calls the exact lookup's per-pixel functions.
pub(super) fn hybrid_source() -> String {
    format!(
        "{}\n{}",
        shader_source(),
        &crate::program::engine_shader("virtual_shadow_hybrid.wgsl", include_str!("../shaders/virtual_shadow_hybrid.wgsl"))
    )
}

/// The N8k map-only lookup module: the shared draw-slot count, then
/// shaders/virtual_shadow_lookup.wgsl. Tests may substitute a variant file through
/// `RENDERLAB_VMAP_SHADER`, as `RENDERLAB_VSM_SHADER` does for the exact lookup.
pub(super) fn map_source() -> String {
    #[cfg(test)]
    let variant = std::env::var("RENDERLAB_VMAP_SHADER")
        .ok()
        .map(|path| std::fs::read_to_string(path).unwrap());
    #[cfg(not(test))]
    let variant: Option<String> = None;
    with_pitch(format!(
        "enable wgpu_binding_array;\nconst PRIMARY_BATCHES:u32={}u;\n{}",
        crate::TRACED_DRAWS,
        variant
            .as_deref()
            .unwrap_or(&crate::program::engine_shader("virtual_shadow_lookup.wgsl", include_str!("../shaders/virtual_shadow_lookup.wgsl")))
    ))
}

/// CPU-only access to nested production source composers.
#[cfg(test)]
pub(super) fn compile_structure_sources() -> Vec<(&'static str, String)> {
    vec![
        ("virtual", shader_source()),
        ("records", records_source()),
        ("hybrid", hybrid_source()),
        ("map", map_source()),
        ("surface", surface_cache::surface_source()),
        ("s4", sunvis_s4::source()),
    ]
}

/// The N-VSM1 disk lookup module: the window radius, then shaders/virtual_shadow_disk.wgsl.
/// Measurement only: `RENDERLAB_VD=NAME=VALUE,...` replaces the defaults of the module's `VD_`
/// override constants (screens and cost splits without a build per variant; docs/n-vsm1.md).
/// `RENDERLAB_VD_SHADER=PATH` reads the module from a variant file instead (the same layouts
/// and entries), as `RENDERLAB_VSM_SHADER` does for the exact lookup. Unset, the module is the
/// file.
pub(super) fn disk_source() -> String {
    let variant = std::env::var("RENDERLAB_VD_SHADER")
        .ok()
        .map(|path| std::fs::read_to_string(path).unwrap());
    // The outline refinement reads the draws' triangles (group 1, as the exact lookup).
    let mut source = format!(
        "enable wgpu_binding_array;\nconst PRIMARY_BATCHES:u32={}u;\nconst VD_R:u32={DISK_RADIUS}u;\n{}",
        crate::TRACED_DRAWS,
        variant
            .as_deref()
            .unwrap_or(&crate::program::engine_shader("virtual_shadow_disk.wgsl", include_str!("../shaders/virtual_shadow_disk.wgsl")))
    )
    .replace(
        "override VD_EDGES:bool=false;",
        &format!("override VD_EDGES:bool={};", edges_on()),
    );
    // Exact hard edges (`RENDERLAB_VD_HARD_EDGES=0` keeps the map's texels there).
    let edges = "override VD_HARD_EDGES:bool=true;";
    assert_eq!(source.matches(edges).count(), 1, "virtual_shadow_disk.wgsl: VD_HARD_EDGES moved");
    source = source
        .replacen(edges, &format!("override VD_HARD_EDGES:bool={};", hard_edges_on()), 1)
        .replacen(
            "override VD_FRACTION:bool=false;",
            &format!("override VD_FRACTION:bool={};", fraction_on()),
            1,
        )
        .replacen(
            "override VD_SIDE_LINE:bool=false;",
            &format!("override VD_SIDE_LINE:bool={};", fraction_mode() == 3),
            1,
        )
        // The fraction smooths the staircase the receiver jitter dithered: off with it.
        .replacen(
            "override VD_JITTER:f32=0.5;",
            if fraction_on() { "override VD_JITTER:f32=0.0;" } else { "override VD_JITTER:f32=0.5;" },
            1,
        );
    // Last, so a measurement can set the switches above as well.
    for (name, value) in std::env::var("RENDERLAB_VD")
        .iter()
        .flat_map(|list| list.split(','))
        .filter_map(|item| item.split_once('='))
    {
        let declaration = format!("override {name}:");
        let Some(at) = source.find(&declaration) else {
            panic!("RENDERLAB_VD: no override named {name}");
        };
        let equals = at + source[at..].find('=').unwrap() + 1;
        let end = equals + source[equals..].find(';').unwrap();
        source.replace_range(equals..end, value);
    }
    with_pitch(source)
}
/// Merges moved casters' light-space rectangles, and their screen rectangles alike, the pair
/// whose union adds the least area first, until at most `max` remain: many movers invalidate the
/// pages around them, not the whole map.
fn cluster_rects(
    rects: &mut Vec<[glam::DVec2; 2]>,
    screens: &mut Vec<[glam::DVec2; 2]>,
    tops: &mut Vec<f64>,
    max: usize,
) {
    let area = |r: &[glam::DVec2; 2]| (r[1] - r[0]).max(glam::DVec2::ZERO).element_product();
    let union = |a: &[glam::DVec2; 2], b: &[glam::DVec2; 2]| [a[0].min(b[0]), a[1].max(b[1])];
    while rects.len() > max {
        let mut best = (f64::INFINITY, 0, 1);
        for i in 0..rects.len() {
            for j in i + 1..rects.len() {
                let grown = area(&union(&rects[i], &rects[j])) - area(&rects[i]) - area(&rects[j]);
                if grown < best.0 {
                    best = (grown, i, j);
                }
            }
        }
        let (_, i, j) = best;
        rects[i] = union(&rects[i], &rects[j]);
        rects.swap_remove(j);
        screens[i] = union(&screens[i], &screens[j]);
        screens.swap_remove(j);
        tops[i] = tops[i].max(tops[j]);
        tops.swap_remove(j);
    }
}
/// Measurement: `RENDERLAB_VSM_LOG=<file>` appends a line a frame: placements, moved casters,
/// whether the placement count changed, the uploaded rectangles, invalidated levels, the
/// rectangles' summed and union areas (m^2) and each level's texel.
fn vsm_log() -> Option<&'static std::path::Path> {
    static PATH: std::sync::OnceLock<Option<std::path::PathBuf>> = std::sync::OnceLock::new();
    PATH.get_or_init(|| std::env::var_os("RENDERLAB_VSM_LOG").map(Into::into)).as_deref()
}
/// `RENDERLAB_VD_EDGE_LOG`: the file the Disk lookup's edge pixel counts go to.
fn edge_log() -> Option<&'static std::path::Path> {
    static PATH: std::sync::OnceLock<Option<std::path::PathBuf>> = std::sync::OnceLock::new();
    PATH.get_or_init(|| std::env::var_os("RENDERLAB_VD_EDGE_LOG").map(Into::into)).as_deref()
}
/// The Disk lookup's peel gap (virtual_shadow.wgsl `vsm_write`): the peel layer skips the
/// surfaces within the columns' least thickness under the top, so a thin closed caster (a pole)
/// no longer hides what lies under it. `RENDERLAB_VD_PEEL_GAP=0` peels the next surface.
fn peel_gap_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_VD_PEEL_GAP").map_or(true, |v| v.trim() != "0"))
}
/// The Disk lookup's page requests hold while only TR1's jitter moved the camera
/// (`requests_held`): the mark pass does not run, and the lookup chooses the level of a receiver
/// the last mark did not reach itself (WGSL `vd_level_at`). `RENDERLAB_VD_REQUESTS_HOLD=0` marks
/// every page-work frame.
fn requests_hold_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_VD_REQUESTS_HOLD").map_or(true, |v| v.trim() != "0"))
}
/// Answer reuse (WGSL `vd_lookup`): a pixel whose surface point was on screen last frame, out
/// of the moving casters' swept shadow, with its own and its 3x3 neighbours' answers one fully
/// lit or fully shadowed class settled over several walks, keeps the answer without a walk.
/// Answer reuse for `VirtualLookup::Disk` (WGSL `vd_lookup`): a pixel whose point was on screen
/// last frame at the same depth, out of every moved caster's light-space rectangle (`vsm.rects`
/// + `vd.tops`, covering both rigid and skinned movers), with its own and its 3x3 neighbours'
/// answers one fully lit or fully shadowed class settled over several walks, keeps the answer
/// without a walk. Default on (`RENDERLAB_VD_REUSE=0` turns it off); moving frames with many
/// mover rectangles skip reuse so per-pixel rectangle testing never outweighs walking.
fn reuse_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_VD_REUSE").map_or(true, |v| v.trim() != "0"))
}
/// TR1 history frames before answers are reused: the pages of a cut's new view have arrived.
const REUSE_AFTER: u32 = 8;
/// The Disk lookup's exact hard contact edges (WGSL `VD_HARD_EDGES`): at a hard contact shadow's
/// outline the map's square texels are replaced by the triangles they hold, exactly, as with ray
/// hardware. `RENDERLAB_VD_HARD_EDGES=0` keeps the texels' stairs.
fn hard_edges_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("RENDERLAB_VD_HARD_EDGES").map_or(true, |v| v.trim() != "0"))
}

fn corners(b: &crate::shadow_plan::Bounds) -> impl Iterator<Item = glam::DVec3> + '_ {
    (0..8).map(move |i| {
        glam::DVec3::new(
            f64::from(if i & 1 == 0 { b.min.x } else { b.max.x }),
            f64::from(if i & 2 == 0 { b.min.y } else { b.max.y }),
            f64::from(if i & 4 == 0 { b.min.z } else { b.max.z }),
        )
    })
}
/// The dense layers' row padding in texels (WGSL `VSM_PITCH_PAD`; `RENDERLAB_VSM_PITCH_PAD=N`
/// measurement, 0 the unpadded layout): rows a power of two apart made the lookup's cost depend on
/// where the driver placed the layers (Glint's cannon and flight views: 0.55/0.93 ms or 2.6/4.0).
fn pitch_pad() -> u32 {
    static PAD: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    *PAD.get_or_init(|| std::env::var("RENDERLAB_VSM_PITCH_PAD").ok().and_then(|v| v.parse().ok()).unwrap_or(32))
}
/// `source` with the row padding `pitch_pad` sets.
pub(crate) fn with_pitch(source: String) -> String {
    const PAD: &str = "const VSM_PITCH_PAD:u32=32u;";
    if pitch_pad() == 32 || !source.contains(PAD) {
        return source;
    }
    source.replacen(PAD, &format!("const VSM_PITCH_PAD:u32={}u;", pitch_pad()), 1)
}
fn buffer(binding: u32, b: &wgpu::Buffer) -> wgpu::BindGroupEntry<'_> {
    wgpu::BindGroupEntry {
        binding,
        resource: b.as_entire_binding(),
    }
}
fn texture(binding: u32, v: &wgpu::TextureView) -> wgpu::BindGroupEntry<'_> {
    wgpu::BindGroupEntry {
        binding,
        resource: wgpu::BindingResource::TextureView(v),
    }
}

/// The clipmap's absolute levels, finest first (level k's texel is `finest_texel * 2^k`):
/// every level from `finest` to `coarsest` while they fit in `MAX_LEVELS`; past that, the
/// steps far out grow to 4x (then 8x), the coarsest end first, so the near levels keep the 2x
/// ladder and the last level is still `coarsest`. A `coarsest` under `finest` gives `finest`.
fn ladder(finest: i32, coarsest: i32) -> Vec<i32> {
    let span = (coarsest - finest + 1).max(1) as usize;
    let count = span.min(MAX_LEVELS);
    let mut steps = vec![1; count - 1];
    for k in 0..span - count {
        let n = steps.len();
        steps[n - 1 - k % n] += 1;
    }
    std::iter::once(finest)
        .chain(steps.iter().scan(finest, |level, step| {
            *level += step;
            Some(*level)
        }))
        .collect()
}

/// Measurement only: `RENDERLAB_VSM_LADDER=old` keeps the ladder before the reach fix (from the
/// nearest caster's level, at most `MAX_LEVELS` consecutive levels, cut short far out) for A/Bs
/// in one binary.
fn old_ladder() -> bool {
    static OLD: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *OLD.get_or_init(|| std::env::var("RENDERLAB_VSM_LADDER").is_ok_and(|v| v == "old"))
}

/// Measurement only, default off: `RENDERLAB_VSM_FORWARD=f[,n]` shifts the windows of the
/// finest `n` levels (all when omitted) ahead of the eye along the view's direction in light
/// space, by `f` of a half window. Eye-centred windows spend half their texels behind the camera,
/// so receivers toward the far end of a level's distance band fell back a level or two (P197:
/// Glint's goal rim 1.5-2.5 octaves coarser than its footprint, a 3-6 px staircase).
fn forward_windows() -> Option<(f64, usize)> {
    static FORWARD: std::sync::OnceLock<Option<(f64, usize)>> = std::sync::OnceLock::new();
    *FORWARD.get_or_init(|| {
        let value = std::env::var("RENDERLAB_VSM_FORWARD").ok()?;
        let mut parts = value.split(',');
        let f = parts.next().and_then(|f| f.trim().parse::<f64>().ok()).filter(|f| *f > 0.0);
        let n = parts.next().map_or(Some(MAX_LEVELS), |n| n.trim().parse().ok());
        // A measurement switch: a bad value warns and leaves the windows centred, never panics.
        let (Some(f), Some(n)) = (f, n) else {
            eprintln!("renderlab: RENDERLAB_VSM_FORWARD={value:?} is not f[,n] (f > 0); forward windows off");
            return None;
        };
        Some((f.min(1.0), n))
    })
}

/// The shift's direction as one of 8 sectors (45 degrees) of the view's light-space direction
/// `dir` (the forward vector's u and v components): a window moves, and its level re-rasterizes,
/// only when the view leaves its sector by a margin, so small turns re-render nothing. None
/// when the view looks nearly along the sun (no direction to shift toward).
fn forward_sector(previous: Option<u8>, dir: glam::DVec2) -> Option<u8> {
    const STEP: f64 = std::f64::consts::FRAC_PI_4;
    let length = dir.length();
    if length < if previous.is_some() { 0.25 } else { 0.35 } {
        return None;
    }
    let angle = dir.y.atan2(dir.x);
    if let Some(p) = previous {
        let off = (angle - f64::from(p) * STEP + std::f64::consts::PI)
            .rem_euclid(std::f64::consts::TAU)
            - std::f64::consts::PI;
        if off.abs() <= 0.5 * STEP + 0.1 {
            return Some(p);
        }
    }
    Some((angle / STEP).round().rem_euclid(8.0) as u8)
}

#[cfg(test)]
#[test]
fn forward_sector_holds_small_turns() {
    let at = |deg: f64| glam::DVec2::new(deg.to_radians().cos(), deg.to_radians().sin());
    assert_eq!(forward_sector(None, at(10.0)), Some(0));
    // Within the sector and its margin: no move.
    assert_eq!(forward_sector(Some(0), at(27.0)), Some(0));
    assert_eq!(forward_sector(Some(0), at(-27.0)), Some(0));
    // A 90 degree pan crosses two sectors.
    assert_eq!(forward_sector(Some(0), at(30.0)), Some(1));
    assert_eq!(forward_sector(Some(1), at(90.0)), Some(2));
    assert_eq!(forward_sector(Some(7), at(-30.0)), Some(7));
    // Looking along the sun: no shift, with hysteresis on the way back.
    assert_eq!(forward_sector(Some(2), at(90.0) * 0.3), Some(2));
    assert_eq!(forward_sector(None, at(90.0) * 0.3), None);
    assert_eq!(forward_sector(Some(2), at(90.0) * 0.2), None);
}

#[cfg(test)]
#[test]
fn ladder_skips_far_octaves_only_past_max_levels() {
    assert_eq!(ladder(-1, 5), (-1..=5).collect::<Vec<_>>());
    assert_eq!(ladder(0, 7), (0..=7).collect::<Vec<_>>());
    assert_eq!(ladder(0, 12), [0, 1, 2, 4, 6, 8, 10, 12]);
    assert_eq!(ladder(0, 20), [0, 2, 5, 8, 11, 14, 17, 20]);
    assert_eq!(ladder(3, 1), [3]);
}

/// N8e rolling refresh: the block of trace tiles (a x b) that shares one lookup per frame.
fn refresh_block(refresh: u32) -> [u32; 2] {
    match refresh {
        2 => [2, 1],
        4 => [2, 2],
        8 => [4, 2],
        16 => [4, 4],
        _ => [1, 1],
    }
}
/// The tile of the block a rolling frame looks up: blocks are visited in ordered-dither
/// (Bayer) order, so consecutive frames refresh tiles far apart.
fn refresh_tile(refresh: u32, frame: u32) -> [u32; 2] {
    const BAYER: [[u32; 4]; 4] = [[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]];
    let [a, b] = refresh_block(refresh);
    let mut cells: Vec<(u32, [u32; 2])> = (0..b)
        .flat_map(|y| (0..a).map(move |x| (BAYER[y as usize][x as usize], [x, y])))
        .collect();
    cells.sort_unstable();
    cells[(frame % refresh) as usize].1
}

/// Orthonormal sun basis (u, v, toward-light l), from the light direction alone so cached
/// pages survive camera motion.
fn basis(toward: glam::DVec3) -> [glam::DVec3; 3] {
    let l = toward.normalize();
    let up = if l.y.abs() < 0.999 {
        glam::DVec3::Y
    } else {
        glam::DVec3::X
    };
    let u = up.cross(l).normalize();
    let v = l.cross(u);
    [u, v, l]
}

/// Triangles a mesh's primitive IDs address: source triangles plus appended LOD triangles,
/// from the index buffer's layout (an optional exact-adjacency suffix doubles it, plus one
/// word).
fn addressed_triangles(mesh: &Mesh) -> u64 {
    let words = mesh.index.size() / 4;
    if words % 3 == 1 {
        (words - 1) / 6
    } else {
        words / 3
    }
}

impl Renderer {
    /// Measurement (`RENDERLAB_VD_DUMP`): after either path's sun pass, the per-pixel answer
    /// before reconstruction (`fresh.visibility`), and the receivers' positions on the first frame.
    pub(super) fn dump_sun_visibility(&self, encoder: &mut wgpu::CommandEncoder) {
        let Some((dir, first, count)) = dump_spec() else {
            return;
        };
        let frame = self.frames + 1;
        dump_poll(frame);
        if !(*first..first + count).contains(&frame) {
            return;
        }
        let Some(fresh) = self.view.fresh.as_ref().and_then(|f| f.targets.as_ref()) else {
            return;
        };
        let _ = std::fs::create_dir_all(dir);
        let (w, h) = (fresh.visibility.texture.width(), fresh.visibility.texture.height());
        dump_texture(&self.device, encoder, &fresh.visibility.texture, dir.join(format!("vis-{frame}-{w}x{h}.bin")), frame);
        if frame == *first {
            dump_texture(&self.device, encoder, &fresh.world.texture, dir.join(format!("world-{frame}-{w}x{h}.bin")), frame);
            dump_texture(&self.device, encoder, &fresh.normal.texture, dir.join(format!("normal-{frame}-{w}x{h}.bin")), frame);
            // The clipmap's top layer (dense: levels x side x side words of (id, height bits)),
            // and with the covered fraction its lines (16 bits a texel, the same index).
            let resources = self.view.virtual_shadows.as_ref().and_then(|s| s.resources.as_ref());
            let planes = resources.into_iter().flat_map(|r| {
                [Some((&r.top, "top")), fraction_on().then_some((&r.cover, "cover"))].into_iter().flatten()
            });
            let rows = resources.map(|r| (r.pages * PAGE, r.levels as u32)).unwrap_or((0, 0));
            for (source, name) in planes {
                let bytes = source.size();
                // Bytes per texel: 8 in the top layer, 2 in the cover lines.
                let texel = if name == "top" { 8 } else { 2 };
                let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("clipmap top layer dump"),
                    size: bytes,
                    usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                });
                encoder.copy_buffer_to_buffer(source, 0, &buffer, 0, bytes);
                DUMPS.lock().unwrap().push(Dump {
                    path: dir.join(format!("{name}-{frame}.bin")),
                    buffer,
                    row: (rows.0 + pitch_pad()) * texel,
                    width_bytes: rows.0 * texel,
                    height: rows.0 * rows.1,
                    frame,
                    done: None,
                });
            }
        }
    }
}
impl VirtualState {
    /// After the frame's submission: maps the receiver counters it copied.
    pub(super) fn submitted(&mut self) {
        self.reach.get_mut().unwrap().submitted();
        self.edge_counts.get_mut().unwrap().submitted();
    }
    /// A camera cut: the nearest receiver seen so far belonged to the old view.
    pub(super) fn cut(&mut self) {
        self.epoch = self.epoch.wrapping_add(1);
        self.seen = None;
    }
    pub fn new(
        device: &PipelineDevice,
        ledger: &Ledger,
        arrays: &wgpu::BindGroupLayout,
        lighting: &wgpu::BindGroupLayout,
    ) -> Self {
        use wgpu::ShaderStages as S;
        use wgpu::TextureSampleType as T;
        use wgpu::TextureViewDimension as D;
        let group = |label, entries: &[wgpu::BindGroupLayoutEntry]| {
            let layout = ledger.own(
                device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                    label: Some(label),
                    entries,
                }),
                ResourceKind::BindGroupLayout,
            );
            #[cfg(test)]
            super::storage_need::record_group(&layout, entries);
            layout
        };
        let uint = T::Uint;
        let float = T::Float { filterable: false };
        let raster_stages = S::COMPUTE | S::VERTEX_FRAGMENT;
        // Writable storage stays out of the vertex stage (no VERTEX_WRITABLE_STORAGE).
        let writes = S::COMPUTE | S::FRAGMENT;
        let reads = S::COMPUTE | S::VERTEX;
        let layouts = Layouts {
            mark: group(
                "N8 page requests",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(1, false, S::COMPUTE),
                    sampled(7, uint, D::D2),
                    sampled(8, uint, D::D2),
                    sampled(9, float, D::D2),
                    written(14),
                    // The Disk mark pass: TR1's frame (its level dither) and its receiver counters.
                    layout_entry(
                        50,
                        S::COMPUTE,
                        wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: false,
                            min_binding_size: wgpu::BufferSize::new(DISK_FRAME_BYTES),
                        },
                    ),
                    storage(52, false, S::COMPUTE),
                ],
            ),
            compact: group(
                "N8 page cache",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(1, false, S::COMPUTE),
                    storage(2, false, S::COMPUTE),
                    storage(29, false, S::COMPUTE),
                    storage(37, false, S::COMPUTE),
                    storage(53, false, S::COMPUTE),
                ],
            ),
            cull: group(
                "N8c caster cut and cull",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(25, true, S::COMPUTE),
                    storage(26, true, S::COMPUTE),
                    storage(27, false, S::COMPUTE),
                    storage(29, false, S::COMPUTE),
                ],
            ),
            raster: group(
                "N8c page raster",
                &[
                    frame_uniform(raster_stages),
                    storage(25, true, reads),
                    storage(29, false, writes),
                    storage(31, false, writes),
                    storage(32, false, writes),
                    storage(33, true, reads),
                    storage(54, true, S::COMPUTE),
                    storage(55, true, writes),
                    // The covered fraction's sample bits (`fraction_on`).
                    storage(65, false, writes),
                ],
            ),
            mip: group(
                "N8c max-mips",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(16, true, S::COMPUTE),
                    storage(29, false, S::COMPUTE),
                    storage(36, false, S::COMPUTE),
                    storage(54, true, S::COMPUTE),
                    storage(55, true, S::COMPUTE),
                    storage(57, false, S::COMPUTE),
                ],
            ),
            data: group(
                "N8c caster cluster data",
                &[data_entry(8, S::COMPUTE | S::VERTEX)],
            ),
            pass: group(
                "N8 page raster level",
                &[layout_entry(
                    30,
                    raster_stages,
                    wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: true,
                        min_binding_size: wgpu::BufferSize::new(16),
                    },
                )],
            ),
            lookup: group(
                "N8 visibility",
                &[
                    frame_uniform(S::COMPUTE),
                    sampled(7, uint, D::D2),
                    sampled(8, uint, D::D2),
                    sampled(9, float, D::D2),
                    sampled(10, float, D::D2),
                    written(15),
                    storage(16, true, S::COMPUTE),
                    sampled(18, uint, D::D2),
                    storage(19, true, S::COMPUTE),
                    storage(20, false, S::COMPUTE),
                    storage(24, true, S::COMPUTE),
                    storage(35, true, S::COMPUTE),
                ],
            ),
            horizon: group(
                "N8 ring horizon pass",
                &[
                    layout_entry(
                        22,
                        S::COMPUTE,
                        wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: true,
                            min_binding_size: wgpu::BufferSize::new(16),
                        },
                    ),
                    storage(23, false, S::COMPUTE),
                ],
            ),
            records: group(
                "N8g walk records",
                &[wgpu::BindGroupLayoutEntry {
                    count: std::num::NonZeroU32::new(crate::TRACED_DRAWS),
                    ..storage(9, true, S::COMPUTE)
                }],
            ),
            resolve: group(
                "N8k texel planes",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(16, true, S::COMPUTE),
                    storage(19, true, S::COMPUTE),
                    storage(29, true, S::COMPUTE),
                    storage(41, false, S::COMPUTE),
                    storage(43, false, S::COMPUTE),
                ],
            ),
            map: group(
                "N8k map visibility",
                &[
                    frame_uniform(S::COMPUTE),
                    sampled(7, uint, D::D2),
                    sampled(8, uint, D::D2),
                    sampled(9, float, D::D2),
                    sampled(10, float, D::D2),
                    written(15),
                    storage(16, true, S::COMPUTE),
                    sampled(18, uint, D::D2),
                    storage(19, true, S::COMPUTE),
                    storage(35, true, S::COMPUTE),
                    storage(40, true, S::COMPUTE),
                    storage(42, true, S::COMPUTE),
                    storage(45, true, S::COMPUTE),
                    storage(47, false, S::COMPUTE),
                ],
            ),
            queue: group(
                "N8k hybrid queue dispatch",
                &[
                    storage(47, false, S::COMPUTE),
                    storage(48, false, S::COMPUTE),
                ],
            ),
            mip_dispatch: group(
                "N8k mip dispatch arguments",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(37, true, S::COMPUTE),
                    storage(46, false, S::COMPUTE),
                ],
            ),
            minmip: group(
                "N8k min-mips",
                &[
                    frame_uniform(S::COMPUTE),
                    storage(16, true, S::COMPUTE),
                    storage(29, true, S::COMPUTE),
                    storage(44, false, S::COMPUTE),
                ],
            ),
            disk: group(
                "N-VSM1 disk visibility",
                &[
                    frame_uniform(S::COMPUTE),
                    sampled(7, uint, D::D2),
                    sampled(8, uint, D::D2),
                    sampled(9, float, D::D2),
                    sampled(10, float, D::D2),
                    written(15),
                    storage(16, true, S::COMPUTE),
                    sampled(18, uint, D::D2),
                    storage(19, true, S::COMPUTE),
                    storage(35, true, S::COMPUTE),
                    layout_entry(
                        50,
                        S::COMPUTE,
                        wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: false,
                            min_binding_size: wgpu::BufferSize::new(DISK_FRAME_BYTES),
                        },
                    ),
                    storage(55, true, S::COMPUTE),
                    storage(56, true, S::COMPUTE),
                    // Exact hard edges: the edge pixel count.
                    storage(62, false, S::COMPUTE),
                    // Held views: the per-pixel answer history.
                    storage(63, false, S::COMPUTE),
                    // The covered fraction: the raster's sample bits and the side table.
                    storage(66, true, S::COMPUTE),
                    layout_entry(
                        68,
                        S::COMPUTE,
                        wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: false,
                            min_binding_size: wgpu::BufferSize::new((SIDE_ANGLES * 65 * 8) as u64),
                        },
                    ),
                ],
            ),
        };
        let pipeline_layout = |label, groups: &[Option<&wgpu::BindGroupLayout>]| {
            #[cfg(test)]
            super::storage_need::record_pipeline(label, groups);
            ledger.own(
                device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                    label: Some(label),
                    bind_group_layouts: groups,
                    immediate_size: 0,
                }),
                ResourceKind::PipelineLayout,
            )
        };
        let mark_layout = pipeline_layout("N8 page request ABI", &[Some(&layouts.mark)]);
        let compact_layout = pipeline_layout("N8 page cache ABI", &[Some(&layouts.compact)]);
        let allocate_layout = pipeline_layout(
            "Sparse page allocation ABI",
            &[Some(&layouts.compact), None, None, Some(&layouts.pass)],
        );
        let cull_layout =
            pipeline_layout("N8c caster cull ABI", &[Some(&layouts.cull), Some(arrays)]);
        let clear_layout = pipeline_layout("N8c page clear ABI", &[Some(&layouts.raster)]);
        let mip_layout = pipeline_layout(
            "N8c max-mip ABI",
            &[Some(&layouts.mip), None, None, Some(&layouts.pass)],
        );
        // The outline lines read the draws' triangles (group 1).
        let outline_layout = pipeline_layout(
            "Outline line ABI",
            &[Some(&layouts.mip), Some(arrays), None, Some(&layouts.pass)],
        );
        let raster_layout = pipeline_layout(
            "N8c page raster ABI",
            &[
                Some(&layouts.raster),
                Some(arrays),
                Some(&layouts.data),
                Some(&layouts.pass),
            ],
        );
        let horizon_layout = pipeline_layout(
            "N8 ring horizon ABI",
            &[Some(&layouts.horizon), Some(arrays)],
        );
        let lookup_layout = pipeline_layout(
            "N8 visibility ABI",
            &[
                Some(&layouts.lookup),
                Some(arrays),
                Some(&layouts.records),
                Some(lighting),
            ],
        );
        let resolve_layout = pipeline_layout(
            "N8k texel plane ABI",
            &[Some(&layouts.resolve), Some(arrays)],
        );
        let map_layout = pipeline_layout(
            "N8k map visibility ABI",
            &[Some(&layouts.map), None, None, Some(lighting)],
        );
        let map_module = ledger.own(
            device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("N8k map-only sun visibility"),
                source: wgpu::ShaderSource::Wgsl(map_source().into()),
            }),
            ResourceKind::ShaderModule,
        );
        let mip_dispatch_layout =
            pipeline_layout("N8k mip dispatch ABI", &[Some(&layouts.mip_dispatch)]);
        let minmip_layout = pipeline_layout(
            "N8k min-mip ABI",
            &[Some(&layouts.minmip), None, None, Some(&layouts.pass)],
        );
        let queue_layout = pipeline_layout("N8k hybrid queue ABI", &[Some(&layouts.queue)]);
        let disk_layout = pipeline_layout(
            "N-VSM1 disk visibility ABI",
            &[Some(&layouts.disk), Some(arrays), None, Some(lighting)],
        );
        let disk_module = ledger.own(
            device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("N-VSM1 disk sun visibility"),
                source: wgpu::ShaderSource::Wgsl(disk_source().into()),
            }),
            ResourceKind::ShaderModule,
        );
        let record_module = ledger.own(
            device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("N8g walk records"),
                source: wgpu::ShaderSource::Wgsl(records_source().into()),
            }),
            ResourceKind::ShaderModule,
        );
        let module = ledger.own(
            device.create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("N8 virtual sun shadows"),
                source: wgpu::ShaderSource::Wgsl(shader_source().into()),
            }),
            ResourceKind::ShaderModule,
        );
        // The covered fraction's samples a texel: the attachment's when multisampled, else the 8x
        // pattern (WGSL VSM_SAMPLES, on every entry of the page module).
        let samples = fraction_samples(device);
        let samples_constant = ("VSM_SAMPLES", f64::from(if samples > 1 { samples } else { 8 }));
        // Every pipeline, created at once (each takes one of the process's compile slots: prepare
        // holds four, frames one). Order matters: they are taken back in this order below.
        enum Job<'a> {
            Compute(&'a wgpu::ShaderModule, &'static str, &'a wgpu::PipelineLayout, Vec<(&'static str, f64)>),
            /// A page-caster raster pipeline: its label and VSM_PEEL_PASS.
            Hardware(&'static str, f64),
        }
        enum Built {
            Compute(Owned<wgpu::ComputePipeline>),
            Render(Owned<wgpu::RenderPipeline>),
        }
        // The page module's constants: its own and the samples a texel.
        let vsm = |mut c: Vec<(&'static str, f64)>| {
            c.push(samples_constant);
            c
        };
        let peel = |p: f64| vsm(vec![("VSM_PEEL_PASS", p)]);
        let jobs = vec![
            Job::Compute(&map_module, "vmap_resolve", &resolve_layout, vec![]),
            Job::Compute(&map_module, "vmap_mip_dispatch", &mip_dispatch_layout, vec![]),
            Job::Compute(&map_module, "vmap_minmip", &minmip_layout, vec![]),
            Job::Compute(&map_module, "vmap_queue_args", &queue_layout, vec![]),
            Job::Compute(&map_module, "vmap_lookup", &map_layout, vec![]),
            Job::Compute(&disk_module, "vd_mark", &mark_layout, vec![]),
            Job::Compute(&disk_module, "vd_lookup", &disk_layout, vec![]),
            Job::Compute(&disk_module, "vd_sigma_lookup", &disk_layout, vec![]),
            Job::Compute(&record_module, "vsm_record", &horizon_layout, vec![]),
            Job::Compute(&module, "vsm_mark", &mark_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_compact", &compact_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_clear", &clear_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_cull", &cull_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_finish", &cull_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_mip", &mip_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_raster", &raster_layout, peel(0.0)),
            Job::Compute(&module, "vsm_raster", &raster_layout, peel(1.0)),
            Job::Hardware("N8c hardware page casters", 0.0),
            Job::Hardware("N8c hardware page peel", 1.0),
            Job::Compute(&module, "vsm_lookup", &lookup_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_horizon", &horizon_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_release", &compact_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_allocate", &allocate_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_clear_sparse", &clear_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_mip_sparse", &mip_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_outline_dense", &outline_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_outline_sparse", &outline_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_fold_dense", &clear_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_fold_sparse", &clear_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_silhouette_dense", &raster_layout, vsm(vec![])),
            Job::Compute(&module, "vsm_silhouette_sparse", &raster_layout, vsm(vec![])),
        ];
        // The covered fraction's multisampled raster: a colour attachment that is never written,
        // whose samples give each fragment its mask (FRACTION_AREA_FORMAT); otherwise the depth
        // attachment only sizes the raster area.
        let targets = [Some(wgpu::ColorTargetState {
            format: FRACTION_AREA_FORMAT,
            blend: None,
            write_mask: wgpu::ColorWrites::empty(),
        })];
        let build = |job: &Job<'_>| match job {
            Job::Compute(module, entry, layout, constants) => Built::Compute(ledger.own(
                device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                    label: Some(entry),
                    layout: Some(layout),
                    module,
                    entry_point: Some(entry),
                    compilation_options: wgpu::PipelineCompilationOptions {
                        constants: &constants,
                        ..Default::default()
                    },
                    cache: None,
                }),
                ResourceKind::ComputePipeline,
            )),
            Job::Hardware(label, peel) => {
                let constants = [("VSM_PEEL_PASS", *peel), samples_constant];
                Built::Render(ledger.own(
                    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                        label: Some(label),
                        layout: Some(&raster_layout),
                        vertex: wgpu::VertexState {
                            module: &module,
                            entry_point: Some("vs_vsm_cluster"),
                            compilation_options: Default::default(),
                            buffers: &[],
                        },
                        fragment: Some(wgpu::FragmentState {
                            module: &module,
                            entry_point: Some("fs_vsm_cluster"),
                            compilation_options: wgpu::PipelineCompilationOptions {
                                constants: &constants,
                                ..Default::default()
                            },
                            targets: if samples > 1 { &targets } else { &[] },
                        }),
                        primitive: wgpu::PrimitiveState {
                            cull_mode: None,
                            ..Default::default()
                        },
                        // The 64-bit max decides; the attachment only sizes the raster area.
                        depth_stencil: (samples == 1).then_some(wgpu::DepthStencilState {
                            format: AREA_FORMAT,
                            depth_write_enabled: Some(false),
                            depth_compare: Some(wgpu::CompareFunction::Always),
                            stencil: Default::default(),
                            bias: Default::default(),
                        }),
                        multisample: wgpu::MultisampleState {
                            count: samples,
                            ..Default::default()
                        },
                        multiview_mask: None,
                        cache: None,
                    }),
                    ResourceKind::RenderPipeline,
                ))
            }
        };
        let built: Vec<Built> = std::thread::scope(|scope| {
            let handles: Vec<_> = jobs.iter().map(|job| scope.spawn(|| build(job))).collect();
            handles.into_iter().map(|h| h.join().unwrap()).collect()
        });
        let mut built = built.into_iter();
        let mut compute = || match built.next() {
            Some(Built::Compute(p)) => p,
            _ => unreachable!("the jobs' order above"),
        };
        let resolve = compute();
        let mip_dispatch = compute();
        let minmip = compute();
        let queue_args = compute();
        let map = compute();
        let disk_mark = compute();
        let disk = compute();
        let disk_sigma = compute();
        let record = compute();
        let (mark, compact, clear, cull, finish, mip) = (compute(), compute(), compute(), compute(), compute(), compute());
        let software = [compute(), compute()];
        let mut render = || match built.next() {
            Some(Built::Render(p)) => p,
            _ => unreachable!("the jobs' order above"),
        };
        let hardware = [render(), render()];
        let mut compute = || match built.next() {
            Some(Built::Compute(p)) => p,
            _ => unreachable!("the jobs' order above"),
        };
        let pipelines = Pipelines {
            mark,
            compact,
            clear,
            cull,
            finish,
            mip,
            software,
            hardware,
            lookup: compute(),
            horizon: compute(),
            record,
            debug: None,
            order: None,
            resolve,
            map,
            mip_dispatch,
            minmip,
            queue_args,
            queued: None,
            disk_mark,
            disk,
            disk_sigma,
            release: compute(),
            allocate: compute(),
            clear_sparse: compute(),
            mip_sparse: compute(),
            outline: [compute(), compute()],
            fold: [compute(), compute()],
            silhouette: [compute(), compute()],
        };
        Self {
            settings: VirtualShadowSettings::default(),
            stats: VirtualShadowStats::default(),
            layouts,
            lookup_layout,
            pipelines,
            resources: None,
            retired: vec![],
            cache: Cache::default(),
            casters: None,
            retired_casters: vec![],
            levels: 0,
            reach: std::sync::Mutex::new(ReadbackRing::new(
                device,
                "N-VSM1 receiver counter readback",
                REACH_BYTES,
                3,
            )),
            edge_counts: std::sync::Mutex::new(ReadbackRing::new(
                device,
                "Disk lookup edge count readback",
                32,
                3,
            )),
            seen: None,
            eye: glam::DVec3::ZERO,
            epoch: 0,
            pool_frame: 0,
            capacity: pool_settings().0,
            key: vec![],
            page_work: true,
            history_frames: 0,
            rolling: false,
            schedule: 0,
            casters_only: false,
            requests_held: false,
            requests_key: vec![],
            horizons: None,
            debug: false,
            constants: vec![],
            built: vec![],
            module,
            lookup_defaults: schedule_defaults(&shader_source()),
            map_module,
            map_layout,
            queue_layout,
            disk_module,
            disk_layout,
            hybrid_module: None,
            surface: None,
            s4: None,
        }
    }

    /// A lookup override's compiled value (`built`), or `default`, the WGSL declaration's.
    fn built_constant(&self, name: &str, default: f64) -> f64 {
        self.built
            .iter()
            .find(|(n, _)| *n == name)
            .map_or(default, |&(_, value)| value)
    }

    /// N8m: the lookup's persistent workgroups (WGSL `VSM_PERSIST`; 0 launches one per tile),
    /// and whether they take tiles heaviest first (`VSM_ORDER`).
    fn persistent_groups(&self) -> (u32, bool) {
        let (groups, order) = self.lookup_defaults;
        let groups = self.built_constant("VSM_PERSIST", f64::from(groups)) as u32;
        let order = self.built_constant("VSM_ORDER", f64::from(u8::from(order))) != 0.0;
        (groups, groups != 0 && order)
    }

    /// The lookup targets' size (tests: the scratch's trace offset).
    #[cfg(test)]
    pub fn size(&self) -> [u32; 2] {
        self.resources.as_ref().map_or([0, 0], |r| r.size)
    }

    /// The last debug frame's scratch buffer (`debug` must have been set for it): the
    /// `scratch_trace_offset` bytes, then the trace.
    #[cfg(test)]
    pub fn debug_buffer(&self) -> Option<&wgpu::Buffer> {
        self.resources
            .as_ref()
            .filter(|r| r.debug_sized)
            .map(|r| &*r.debug)
    }

    pub fn set_settings(
        &mut self,
        settings: VirtualShadowSettings,
        last: u64,
    ) -> Result<(), Error> {
        settings.validate()?;
        if settings != self.settings {
            self.settings = settings;
            self.reset(last);
        }
        Ok(())
    }

    fn reset(&mut self, last: u64) {
        // Pages, hysteresis anchors and kept counts belong to the same history. Geometry
        // records and pipelines are independent of it and can stay warm.
        self.cache = Cache::default();
        self.key.clear();
        self.history_frames = 0;
        self.rolling = false;
        self.schedule = 0;
        self.casters_only = false;
        if let Some(surface) = &mut self.surface {
            surface.restart();
        }
        if let Some(old) = self.resources.take() {
            self.retired.push((last, old));
        }
    }

    pub fn collect(&mut self, completed: u64) {
        self.retired.retain(|(last, _)| *last > completed);
        self.retired_casters.retain(|(last, _)| *last > completed);
    }

    fn ensure_resources(
        &mut self,
        device: &PipelineDevice,
        ledger: &Ledger,
        levels: usize,
        size: [u32; 2],
        last: u64,
        sparse: bool,
        queue: &wgpu::Queue,
    ) -> Result<bool, Error> {
        let pages = if sparse && !sparse_dense_windows() {
            SPARSE_PAGES
        } else {
            self.settings.pages
        };
        let capacity = if sparse { self.capacity } else { 0 };
        if self.resources.as_ref().is_some_and(|r| {
            r.levels >= levels
                && r.pages == pages
                && r.size == size
                && r.debug_sized == self.debug
                && r.sparse == sparse
                && r.capacity == capacity
        }) {
            return Ok(false);
        }
        // Grow-only in levels, so the ladder can shift without reallocating.
        let levels = levels.max(self.resources.as_ref().map_or(0, |r| r.levels));
        let side = pages * PAGE;
        let page_words = u64::from(PAGE * PAGE);
        let map_bytes = if sparse {
            u64::from(capacity) * page_words * 8
        } else {
            u64::from(side) * u64::from(side + pitch_pad()) * levels as u64 * 8
        };
        if map_bytes > device.limits().max_storage_buffer_binding_size {
            return Err(Error::InvalidInput(
                "SoftShadows::Virtual clipmap layer exceeds the storage binding limit; use fewer pages",
            ));
        }
        if let Some(old) = self.resources.take() {
            self.retired.push((last, old));
        }
        // Fresh storage is all stale without touching the cache: its page epochs are zero,
        // and level epochs start at one.
        let area = ledger.own(
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some("N8c hardware raster area"),
                // At most 16 pages a side: wider windows draw in tiles (WGSL `vsm_area`).
                size: wgpu::Extent3d {
                    width: side.min(16 * PAGE),
                    height: side.min(16 * PAGE),
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: fraction_samples(device),
                dimension: wgpu::TextureDimension::D2,
                format: if fraction_samples(device) > 1 { FRACTION_AREA_FORMAT } else { AREA_FORMAT },
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
                view_formats: &[],
            }),
            ResourceKind::Texture,
        );
        let area_view = ledger.own(
            area.create_view(&Default::default()),
            ResourceKind::TextureView,
        );
        let pixels = |label, [width, height]: [u32; 2]| {
            let texture = ledger.own(
                device.create_texture(&wgpu::TextureDescriptor {
                    label: Some(label),
                    size: wgpu::Extent3d {
                        width,
                        height,
                        depth_or_array_layers: 1,
                    },
                    mip_level_count: 1,
                    sample_count: 1,
                    dimension: wgpu::TextureDimension::D2,
                    format: wgpu::TextureFormat::R32Uint,
                    // Tests write and read the receiver levels (test_stale_levels, test_levels).
                    usage: wgpu::TextureUsages::STORAGE_BINDING
                        | wgpu::TextureUsages::TEXTURE_BINDING
                        | if cfg!(test) {
                            wgpu::TextureUsages::COPY_SRC | wgpu::TextureUsages::COPY_DST
                        } else {
                            wgpu::TextureUsages::empty()
                        },
                    view_formats: &[],
                }),
                ResourceKind::Texture,
            );
            let view = ledger.own(
                texture.create_view(&Default::default()),
                ResourceKind::TextureView,
            );
            (texture, view)
        };
        let (level, level_view) = pixels("N8 receiver levels", size);
        let slots = levels as u64 * u64::from(pages * pages);
        let debug_bytes = scratch_trace_offset(size)
            + if self.debug {
                u64::from(size[0]) * u64::from(size[1]) * 32
            } else {
                16
            };
        let buffer = |label, size: u64, usage| {
            ledger.own(
                device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some(label),
                    size,
                    usage: usage | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                }),
                ResourceKind::Buffer,
            )
        };
        use wgpu::BufferUsages as B;
        // Sparse: the table's entries over every possible level (WGSL `vsm_section`).
        let entries = MAX_LEVELS as u64 * u64::from(pages * pages);
        let mip_bytes = if sparse {
            // In-page mips per physical page, then each table entry's page maximum.
            (u64::from(capacity) * PAGE_MIP_WORDS + entries) * 4
        } else {
            (u64::from(side) * u64::from(side) - 1) / 3 * 4 * levels as u64
        };
        let state_bytes = if sparse { 4 * entries * 4 } else { slots * 4 };
        let pool_bytes = if sparse {
            (POOL_FREE + u64::from(capacity) + entries) * 4
        } else {
            POOL_FREE * 4
        };
        // N8k planes are as large as a layer, and their errors half of one.
        let (plane_bytes, error_bytes) = if self.settings.lookup.map() {
            (map_bytes, map_bytes / 2)
        } else {
            (16, 16)
        };
        let minmip_bytes = if self.settings.lookup.map() {
            mip_bytes.max(4)
        } else {
            16
        };
        // N8n/N8o: the surface cache's queue keeps its sort counters and chunk cursor after
        // the entries (surface_cache::QUEUE_TAIL).
        let queue_bytes = if self.settings.lookup.queues() {
            16 + 8 * u64::from(size[0]) * u64::from(size[1])
                + surface_cache::QUEUE_TAIL
                    * u64::from(self.settings.lookup == VirtualLookup::Surface)
        } else {
            32
        };
        // The outline lines: two bytes per texel of the top layer, with the edges on.
        let outline_bytes = if self.settings.lookup == VirtualLookup::Disk && edges_on() {
            (map_bytes / 4).max(4)
        } else {
            4
        };
        let bytes = 2 * map_bytes
            + outline_bytes
            + plane_bytes
            + error_bytes
            + minmip_bytes
            + queue_bytes
            + mip_bytes
            + u64::from(side.min(16 * PAGE)).pow(2) * 2
            + u64::from(size[0]) * u64::from(size[1]) * 4
            + slots * 8
            + state_bytes
            + pool_bytes
            + 16
            + REACH_BYTES;
        let pool = buffer(
            "Sparse clipmap page pool",
            pool_bytes,
            B::STORAGE | B::INDIRECT | B::COPY_SRC,
        );
        let state = buffer("N8 page epochs", state_bytes, B::STORAGE);
        if sparse {
            // Every table entry empty; the free stack holds every physical page.
            queue.write_buffer(
                &state,
                2 * entries * 4,
                &vec![0xff; entries as usize * 4],
            );
            let mut words = vec![0u32; (POOL_FREE + u64::from(capacity)) as usize];
            words[..4].copy_from_slice(&[0, 1, 1, 0]);
            words[4] = capacity;
            words[10] = capacity;
            for (i, word) in words[POOL_FREE as usize..].iter_mut().enumerate() {
                *word = i as u32;
            }
            let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_ne_bytes()).collect();
            queue.write_buffer(&pool, 0, &bytes);
        }
        self.resources = Some(Resources {
            levels,
            pages,
            size,
            sparse,
            capacity,
            pool,
            // COPY_SRC: the dump (`RENDERLAB_VD_DUMP`).
            top: buffer("N8c clipmap top layer", map_bytes, B::STORAGE | B::COPY_SRC),
            peel: buffer("N8c clipmap peel layer", map_bytes, B::STORAGE),
            mips: buffer("N8c clipmap max-mips", mip_bytes.max(4), B::STORAGE),
            outline: buffer("Disk lookup outline bits", outline_bytes, B::STORAGE),
            planes: buffer("N8k clipmap texel planes", plane_bytes, B::STORAGE),
            errors: buffer("N8k clipmap planarity errors", error_bytes, B::STORAGE),
            minmips: buffer("N8k clipmap min-mips", minmip_bytes, B::STORAGE),
            mip_args: buffer(
                "N8k mip dispatch arguments",
                16 * 12,
                B::STORAGE | B::INDIRECT,
            ),
            queue: buffer("N8k hybrid queue", queue_bytes, B::STORAGE | B::COPY_SRC),
            queue_dispatch: buffer("N8k hybrid queue dispatch", 16, B::STORAGE | B::INDIRECT),
            disk_frame: buffer("N-VSM1 disk frame", DISK_FRAME_BYTES, B::UNIFORM),
            reach: buffer(
                "N-VSM1 receiver counters",
                REACH_BYTES,
                B::STORAGE | B::COPY_SRC,
            ),
            edges: buffer("Disk lookup edge pixels", 32, B::STORAGE | B::COPY_SRC),
            cover: buffer(
                "Clipmap covered samples",
                if fraction_on() { (map_bytes / 4).next_multiple_of(4) } else { 4 },
                B::STORAGE | B::COPY_SRC,
            ),
            sides: {
                let sides = buffer("Covered fraction side table", (SIDE_ANGLES * 65 * 8) as u64, B::UNIFORM | B::COPY_DST);
                queue.write_buffer(&sides, 0, &side_table());
                sides
            },
            history: buffer(
                "Disk lookup answer history",
                (u64::from(size[0]) * u64::from(size[1]) * 8).max(8),
                B::STORAGE,
            ),
            disk_clip: None,
            disk_parity: 0,
            mark_generation: 0,
            _area: area,
            area: area_view,
            _level: level,
            level_view,
            debug: buffer("N8 decision trace", debug_bytes, B::STORAGE | B::COPY_SRC),
            debug_sized: self.debug,
            frame: buffer("N8 frame", FRAME_BYTES as u64, B::UNIFORM),
            requests: buffer("N8 page requests", slots * 4, B::STORAGE),
            state,
            render: buffer("N8c pages rasterized this frame", slots * 4, B::STORAGE),
            cull_args: buffer("N8f caster cull dispatch", 16, B::STORAGE | B::INDIRECT),
            pass: buffer(
                "N8 level and mip uniforms",
                PASS_ENTRIES as u64 * PASS_STRIDE,
                B::UNIFORM,
            ),
            _allocation: ledger.allocate(AllocationKind::Shadow, bytes),
            groups: None,
        });
        self.stats.bytes = bytes;
        Ok(true)
    }
}
/// The hardware raster's area attachment.
const AREA_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Depth16Unorm;

impl Renderer {
    /// Tuning for `SoftShadows::Virtual`; a change drops cached pages and count history.
    /// Setting the same value keeps history; use `reset_virtual_shadow_cache` to restart it.
    pub fn set_virtual_shadow_settings(
        &mut self,
        settings: VirtualShadowSettings,
    ) -> Result<(), Error> {
        settings.validate()?;
        if let Some(state) = &mut self.view.virtual_shadows {
            state.set_settings(settings, self.submissions)?;
        }
        self.view.virtual_settings = settings;
        Ok(())
    }

    /// P-NSQ: this frame's rotation into each pixel's direction sequence: TR1's (RT
    /// Interactive's `temporal_reconstruction::rotation`) on reconstructed frames of the Exact
    /// and Surface lookups, else 0. Map and Hybrid keep N8k's fixed directions.
    fn virtual_rotation(&self, s: VirtualShadowSettings) -> u32 {
        let exact = matches!(s.lookup, VirtualLookup::Exact | VirtualLookup::Surface);
        self.view
            .reconstruction_frame
            .filter(|_| exact && self.view.reconstruction.rotate_directions)
            .map_or(0, super::primary_ray_gpu::temporal_reconstruction::rotation)
    }

    /// P-NSQ: after TR1 chose this frame's shadow budget (`prepare_reconstruction`), the
    /// Exact and Surface lookups evaluate it in batches of eight, like RT Interactive's rays.
    /// Frames without TR1, Map and Hybrid keep one batch. P-RELIT: they also take TR1's
    /// restart zones, where a receiver evaluates the restart count instead.
    pub(super) fn prepare_virtual_sampling(&mut self) {
        let Some((rays, restart_rays, zones, history)) = self
            .view
            .reconstruction_state
            .as_ref()
            .map(|r| {
                let p = &r.plan;
                let still = (p.unchanged, p.sun_still && !p.reset);
                (p.shadow_rays, p.restart_rays, r.zones, (p.history_frames, still))
            })
            .filter(|_| self.view.reconstruction_frame.is_some())
        else {
            return;
        };
        let (history, (unchanged, sun_still)) = history;
        let Some(state) = self.view.virtual_shadows.as_ref() else {
            return;
        };
        // U-FIXED: `VdFrame::size.w`, TR1's frames of history; the Disk lookup's height-band
        // dither waits for `VD_HBAND_AFTER` of them, so a cut's first frames show no stipple.
        // `VdFrame::reuse` (WGSL `vd_lookup`): 2 when nothing changed since the last frame, 1
        // when only the camera and moving casters did (the lookup tests their rectangles), once
        // the history has run REUSE_AFTER frames since its restart (a cut keeps the answer
        // history of the old view).
        if state.settings.lookup == VirtualLookup::Disk
            && let Some(r) = state.resources.as_ref()
        {
            let mode = match () {
                _ if !reuse_on()
                    || history < REUSE_AFTER
                    || state.stats.invalidated_levels != 0 =>
                {
                    0u32
                }
                _ if unchanged => 2,
                // Moving reuse tests every moved caster's light-space rectangle per pixel;
                // beyond 16 rectangles (e.g. dense spinning obstacles), walking is cheaper.
                _ if sun_still && state.stats.moved_rects <= 16 => 1,
                _ => 0,
            };
            // reuse.z (the history half this frame writes) stays as the frame upload set it.
            self.queue.write_buffer(&r.disk_frame, DISK_REUSE_OFFSET, &mode.to_ne_bytes());
            self.queue
                .write_buffer(&r.disk_frame, DISK_HISTORY_OFFSET, &(history as f32).to_ne_bytes());
            self.uploads.shadows += 8;
        }
        if !matches!(
            state.settings.lookup,
            VirtualLookup::Exact | VirtualLookup::Surface
        ) {
            return;
        }
        let Some(r) = state.resources.as_ref() else {
            return;
        };
        let batches = (rays / 8).max(1);
        self.queue
            .write_buffer(&r.frame, SAMPLING_OFFSET, &batches.to_ne_bytes());
        self.queue.write_buffer(&r.frame, ZONES_OFFSET, &zones);
        self.uploads.shadows += 4 + ZONES_BYTES as u64;
        // P-S4C: the occluder gather serves the frames where it beats the march. It evaluates
        // the frame's batches for every pixel, so it sits out frames whose restart zones
        // evaluate more (non-default budgets only: its frames have eight batches or more).
        let pixels = u64::from(r.size[0]) * u64::from(r.size[1]);
        let disk = self.view.shadows.settings.directional_disk_angle;
        let state = self.view.virtual_shadows.as_mut().unwrap();
        if let Some(s4) = state.s4.as_mut() {
            s4.frame = state.stats.occluder_gather_ready
                && restart_rays == 0
                && sunvis_s4::chosen(batches, pixels, disk);
            state.stats.occluder_gather_frame = s4.frame;
        }
    }

    /// Restart virtual shadows from the current scene, camera, sun and settings. The next
    /// frame rebuilds requested pages and looks up every pixel, discarding rolling counts
    /// and map hysteresis from earlier frames. In-flight resources retire normally.
    pub fn reset_virtual_shadow_cache(&mut self) {
        let submissions = self.submissions;
        for view in self.views_mut() {
            if let Some(state) = &mut view.virtual_shadows {
                state.reset(submissions);
            }
        }
    }
    pub fn virtual_shadow_stats(&self) -> VirtualShadowStats {
        self.view
            .virtual_shadows
            .as_ref()
            .map_or_else(Default::default, |s| s.stats)
    }

    /// The draw list's caster clusters, rebuilt when its meshes or placement counts change.
    fn ensure_virtual_casters(&mut self, draws: &[PreparedDraw<'_>]) -> Result<(), Error> {
        let key: Vec<(usize, usize, Vec<u64>)> = draws
            .iter()
            .map(|d| {
                (
                    Arc::as_ptr(&d.mesh.index) as usize,
                    d.instances.len(),
                    d.instances.state.non_casting().to_vec(),
                )
            })
            .collect();
        let state = self.view.virtual_shadows.as_ref().unwrap();
        if state.casters.as_ref().is_some_and(|c| c.key == key) {
            return Ok(());
        }
        if draws.iter().any(|d| d.mesh.clusters.is_none()) {
            return Err(Error::InvalidInput(
                "SoftShadows::Virtual casts from visibility-buffer clusters; upload meshes on a device with VISIBILITY_FEATURES, VISIBILITY_RASTER_FEATURES and visibility limits",
            ));
        }
        let instances = ClusterInstances::new(self, draws)?;
        let mut primitive_bits = 1u32;
        for d in draws {
            let triangles = addressed_triangles(d.mesh).clamp(1, u64::from(u32::MAX)) as u32;
            primitive_bits = primitive_bits.max(32 - triangles.leading_zeros());
        }
        let work_bytes =
            MAX_LEVELS as u64 * (ARGS_BYTES + 2 * u64::from(instances.count.max(1)) * 4);
        let work = self.ledger.own(
            self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("N8c page raster arguments and cluster lists"),
                size: work_bytes,
                usage: wgpu::BufferUsages::STORAGE
                    | wgpu::BufferUsages::INDIRECT
                    | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            }),
            ResourceKind::Buffer,
        );
        let absent = self.ledger.own(
            self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("N8c absent cluster data"),
                size: 16,
                usage: wgpu::BufferUsages::STORAGE,
                mapped_at_creation: false,
            }),
            ResourceKind::Buffer,
        );
        let state = self.view.virtual_shadows.as_ref().unwrap();
        let data = self.ledger.own(
            cluster_data_group(self, &state.layouts.data, draws, &absent),
            ResourceKind::BindGroup,
        );
        let allocation = self.ledger.allocate(AllocationKind::Shadow, work_bytes);
        let state = self.view.virtual_shadows.as_mut().unwrap();
        let generation = state.casters.as_ref().map_or(0, |c| c.generation + 1);
        if let Some(old) = state.casters.take() {
            state.retired_casters.push((self.submissions, old));
        }
        state.casters = Some(Casters {
            key,
            generation,
            instances,
            work,
            data,
            _absent: absent,
            primitive_bits,
            _allocation: allocation,
        });
        Ok(())
    }

    /// Plans this frame's levels, windows and cache invalidation, uploads them, and builds
    /// bind groups over the receiver targets. Call after the primaries are prepared.
    /// The view's virtual shadow state (its pipelines, lookups included), created on its first
    /// virtual-shadow frame or by `prepare_virtual_pipelines`.
    fn ensure_virtual_state(&mut self) {
        if self.view.virtual_shadows.is_some() {
            return;
        }
        let primary = self.view.primary.as_ref().unwrap();
        let mut state = VirtualState::new(
            &self.device,
            &self.ledger,
            primary.array_layout(),
            &self.lighting.bindings,
        );
        state.settings = self.view.virtual_settings;
        self.pipelines.created += 10;
        self.view.virtual_shadows = Some(state);
    }

    /// Prepare (`prepare_view_pipelines`): the virtual shadow state and the lookup's order
    /// pipelines a frame of this view would build, without a frame. The lookups VirtualState::new
    /// builds are the frames' own: their constants are empty outside tests.
    pub(super) fn prepare_virtual_pipelines(&mut self) {
        if !self.device.features().contains(VIRTUAL_FEATURES) || self.view.primary.is_none() {
            return;
        }
        self.ensure_virtual_state();
        let state = self.view.virtual_shadows.as_mut().unwrap();
        if state.persistent_groups().1 && state.pipelines.order.is_none() {
            state.pipelines.order = Some(order_pipelines(&self.device, &self.ledger, state));
        }
    }

    pub(super) fn prepare_virtual(
        &mut self,
        draws: &[PreparedDraw<'_>],
        camera: &Camera,
        size: wgpu::Extent3d,
    ) -> Result<(), Error> {
        if !self.device.features().contains(VIRTUAL_FEATURES) {
            return Err(Error::InvalidInput(
                "SoftShadows::Virtual requires VIRTUAL_FEATURES (64-bit storage max atomics)",
            ));
        }
        let Some(Light::Directional { travel, .. }) = self.lighting.source_lights.first().copied()
        else {
            return Err(Error::InvalidInput(
                "SoftShadows::Virtual shadows lights[0], which must be directional",
            ));
        };
        // The sun request's coverage end as a distance from the eye: its last split end (a
        // camera-forward depth) at the image corners.
        let coverage = match self.view.shadows.settings.requests.first() {
            Some(crate::ShadowRequest::Directional { split_ends }) => {
                split_ends.last().map(|&end| {
                    let tan_y = (f64::from(camera.fov_y()) * 0.5).tan();
                    let tan_x = tan_y * f64::from(size.width) / f64::from(size.height);
                    f64::from(end) * (1.0 + tan_x * tan_x + tan_y * tan_y).sqrt()
                })
            }
            _ => None,
        };
        self.ensure_virtual_state();
        self.ensure_virtual_casters(draws)?;
        let rotation = self.virtual_rotation(self.view.virtual_settings);
        // N-VSM1: the disk lookup's receiver jitter follows TR1's frames (`VdFrame::size.z`).
        let disk_jitter = self
            .view
            .reconstruction_frame
            .map_or(0.0, |frame| (frame % 4096 + 1) as f32);
        let state = self.view.virtual_shadows.as_mut().unwrap();
        let s = state.settings;
        // The Disk lookup's counters: its edge pixels (a line a frame with the edge log), and the
        // receivers whose stale level it dropped (`stale_levels`, reported once when they appear).
        for ((), words) in state.edge_counts.get_mut().unwrap().collect() {
            let word = |i: usize| u32::from_ne_bytes(words[4 * i..4 * i + 4].try_into().unwrap());
            if word(4) != 0 && state.stats.stale_levels == 0 {
                eprintln!(
                    "renderlab: the Disk lookup dropped {} receivers' levels past the clip-map ladder (stale levels; see VirtualShadowStats::stale_levels)",
                    word(4)
                );
            }
            state.stats.stale_levels += word(4);
            if let Some(path) = edge_log() {
                use std::io::Write;
                let _ = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(path)
                    .and_then(|mut f| writeln!(f, "{} {} {} {} fraction columns {} partial {} thinned {}", word(0), word(1), word(2), word(3), word(5), word(6), word(7)));
            }
        }
        // The newest mark-pass counters mapped since the last frame (the ladder's finest level
        // follows the nearest receiver when the nearest caster cannot place it).
        if let Some(((at, epoch), words)) = state.reach.get_mut().unwrap().collect().pop() {
            let word = |i: usize| u32::from_ne_bytes(words[i * 4..i * 4 + 4].try_into().unwrap());
            state.stats.nearest_receiver = (word(0) != 0).then(|| f32::from_bits(!word(0)));
            state.stats.receivers = word(1);
            state.stats.unplaced_receivers = word(2);
            state.stats.nearest_unplaced = (word(3) != 0).then(|| f32::from_bits(!word(3)));
            if epoch == state.epoch {
                state.seen = state.stats.nearest_receiver.map(|d| (f64::from(d), at));
            }
            // The pool's header words 4..11 (WGSL `vsm_pool`); zero when dense.
            let pool = |i: usize| word(i);
            state.stats.free_pages = pool(4);
            state.stats.rendered_pages = pool(5);
            state.stats.failed_pages = pool(6) + pool(7);
            state.stats.pool_pages = pool(10);
            state.stats.requested_pages = pool(11);
            // A frame whose requests nearly filled the pool and found no free page grows it to
            // a quarter over those requests (every page is rasterized again once, as after a
            // cut); fewer requests only wait a frame for unused pages to return.
            let capacity = pool(10);
            let requested = state.stats.requested_pages;
            if capacity != 0
                && capacity == state.capacity
                && state.stats.failed_pages != 0
                && u64::from(requested) * 5 > u64::from(capacity) * 4
            {
                state.capacity = (requested + requested / 4)
                    .next_multiple_of(64)
                    .max(capacity + 64)
                    .min(POOL_MAX);
            }
        }
        // N8n: the surface cache exists only while it is the lookup (wgpu keeps the table alive
        // for frames in flight).
        if s.lookup != VirtualLookup::Surface {
            state.surface = None;
        } else if state.surface.is_none() {
            state.surface = Some(SurfaceCache::new(
                &self.device,
                &self.ledger,
                &self.lighting.bindings,
            ));
        }
        // P-S4B: the gather's geometry follows the draws; whether this frame runs it waits for
        // TR1's budget (prepare_virtual_sampling).
        if s.lookup != VirtualLookup::Surface || !s.occluder_gather {
            state.s4 = None;
        } else {
            let s4 = state.s4.get_or_insert_with(|| {
                sunvis_s4::S4::new(
                    &self.device,
                    &self.ledger,
                    &state.layouts.lookup,
                    &self.lighting.bindings,
                )
            });
            s4.frame = false;
        }
        if let Some(mut s4) = self.view.virtual_shadows.as_mut().unwrap().s4.take() {
            let ready = s4.prepare(
                &self.device,
                &self.queue,
                &self.ledger,
                draws,
                |mesh| self.exact_indirect_geometry(mesh),
                -travel,
            );
            self.view.virtual_shadows.as_mut().unwrap().s4 = Some(s4);
            self.view
                .virtual_shadows
                .as_mut()
                .unwrap()
                .stats
                .occluder_gather_ready = ready;
        }
        let state = self.view.virtual_shadows.as_mut().unwrap();
        // N8e: the map keeps the sun direction it was rasterized for while the sun stays
        // within `sun_hysteresis` of it; the march and page requests then widen their cone by
        // that angle (the lookup's directions are always the current sun's).
        let kept = state.cache.toward.zip(state.cache.light).filter(|(m, _)| {
            s.sun_hysteresis > 0.0
                && m.angle_between(-travel.as_dvec3()) <= f64::from(s.sun_hysteresis)
        });
        let disk = f64::from(self.view.shadows.settings.directional_disk_angle);
        let slope = (disk + f64::from(s.sun_hysteresis)).tan() * 1.001;
        let eye = camera.view().inverse().w_axis.truncate().as_dvec3();
        let (toward, light_bits) = kept.unwrap_or((
            -travel.as_dvec3(),
            (-travel).normalize().to_array().map(f32::to_bits),
        ));
        state.cache.toward = Some(toward);
        let [u, v, l] = basis(toward);

        // Placements in traced order: draw order, then instance slot.
        let mut models = vec![];
        let mut bounds = vec![];
        let mut casts = vec![];
        for draw in draws {
            let state = &draw.instances.state;
            for (slot, &model) in state.models.iter().enumerate() {
                models.push(model.to_cols_array().map(f32::to_bits));
                bounds.push(shadow_gpu::world_bounds(draw.mesh.bounds, model)?);
                casts.push(state.casts_shadows(slot));
            }
        }
        let placements = models.len();
        let poses = crate::renderer::skinning::placement_poses(draws);
        // Light-space xy rectangle of a box, relative to the eye.
        let rect = |b: &crate::shadow_plan::Bounds| {
            let mut lo = glam::DVec2::INFINITY;
            let mut hi = glam::DVec2::NEG_INFINITY;
            for c in corners(b) {
                let p = glam::DVec2::new((c - eye).dot(u), (c - eye).dot(v));
                lo = lo.min(p);
                hi = hi.max(p);
            }
            [lo, hi]
        };
        let (mut zlo, mut zhi) = (f64::INFINITY, f64::NEG_INFINITY);
        let (mut near, mut far) = (f64::INFINITY, 0.0f64);
        // Only casters set the map's height range and the ladder's span.
        for b in bounds.iter().zip(&casts).filter(|(_, c)| **c).map(|(b, _)| b) {
            for c in corners(b) {
                let z = c.dot(l);
                zlo = zlo.min(z);
                zhi = zhi.max(z);
                far = far.max((c - eye).length());
            }
            let nearest = eye.clamp(b.min.as_dvec3(), b.max.as_dvec3());
            near = near.min((nearest - eye).length());
        }
        if !casts.contains(&true) {
            (zlo, zhi, near, far) = (0.0, 1.0, 1.0, 1.0);
        }
        let mut invalidated = [false; MAX_LEVELS];
        let cache = &mut state.cache;
        // N8n: a sun leaving the map's hysteresis retires the surface cache's cells too, as the
        // rebased map looks up every pixel again (measured: lagged cells after a sun jump).
        let sun_rebased = cache.light != Some(light_bits);
        if cache.light != Some(light_bits) {
            cache.light = Some(light_bits);
            invalidated = [true; MAX_LEVELS];
        }
        // The depth encoding spans a padded, grow-only height range.
        let heights = match cache.heights {
            Some([a, b]) if a <= zlo && b >= zhi && !invalidated[0] => [a, b],
            _ => {
                let pad = 0.01 * (zhi - zlo) + 0.001;
                invalidated = [true; MAX_LEVELS];
                [zlo - pad, zhi + pad]
            }
        };
        // N8o: the surface cache's cells hold walks against these heights and levels; a new
        // height encoding or level ladder retires them (a moved window only re-rasterizes the
        // same texels).
        let mut ladder_changed = cache.heights != Some(heights);
        cache.heights = Some(heights);
        let footprint = 2.0 * (f64::from(camera.fov_y()) * 0.5).tan() / f64::from(size.height);
        let level_of = |d: f64| {
            ((d.max(1e-6) * footprint / f64::from(s.finest_texel)).log2()
                - f64::from(s.texels_per_pixel_log2))
            .floor() as i32
        };
        // The ladder runs from the nearest caster's level to one past the farthest's. A span
        // of more than MAX_LEVELS octaves (a caster at the lens, or the eye inside a caster's
        // box, which puts `near` at the camera's near plane) instead stops at the sun request's
        // coverage end and starts one level under the nearest receiver the mark pass saw, then
        // skips octaves far out (`ladder`): the nearest receivers keep their texel, and the
        // coarsest window still reaches the coverage end.
        let mut finest = level_of(near.max(f64::from(camera.near())));
        let mut coarsest = level_of(far) + 1;
        if old_ladder() {
            coarsest = coarsest.min(finest + MAX_LEVELS as i32 - 1);
        } else if coarsest - finest + 1 > MAX_LEVELS as i32 {
            if let Some(end) = coverage {
                coarsest = coarsest.min(level_of(end) + 1);
            }
            // The nearest receiver last seen in this view, less the eye's travel since (a fast
            // approach), one level under. Before one is seen (a cut, a first frame): the box
            // level, raised so no step is over 4x. The ladder reaches the coverage end either
            // way; the finest level only trades the near texel against the far steps.
            let seen = state
                .seen
                .map(|(d, at)| (d - (eye - at).length()).max(f64::from(camera.near())));
            finest = match seen {
                Some(d) => finest.max(level_of(d) - 1),
                None => finest.max(coarsest - 2 * (MAX_LEVELS as i32 - 1)),
            }
            .min(coarsest);
        }
        state.eye = eye;
        let rungs = ladder(finest, coarsest);
        let levels = rungs.len();
        state.stats.skipped_levels = (coarsest - finest + 1).max(1) as u32 - levels as u32;
        if cache.ladder != rungs {
            cache.ladder = rungs.clone();
            invalidated = [true; MAX_LEVELS];
            ladder_changed = true;
        }
        // Moved casters invalidate the pages under their old and new light-space bounds.
        let mut rects = vec![];
        // N8f: their old and new bounds' pixel rectangles too (whole image when a corner is
        // not in front of the camera): a static camera's pixels outside them keep their receivers.
        let mut screens = vec![];
        let clip = camera.matrix(size.width, size.height).as_dmat4();
        let screen = |b: &crate::shadow_plan::Bounds| {
            let (w, h) = (f64::from(size.width), f64::from(size.height));
            let mut lo = glam::DVec2::INFINITY;
            let mut hi = glam::DVec2::NEG_INFINITY;
            for c in corners(b) {
                let p = clip * c.extend(1.0);
                if p.w <= 1e-6 {
                    return [glam::DVec2::ZERO, glam::DVec2::new(w, h)];
                }
                let q = glam::DVec2::new((p.x / p.w * 0.5 + 0.5) * w, (0.5 - p.y / p.w * 0.5) * h);
                lo = lo.min(q);
                hi = hi.max(q);
            }
            [lo - 2.0, hi + 2.0]
        };
        // N8n: placements the rectangles do not describe retire the surface cache's cells.
        let surface_flush;
        // Measurement (`RENDERLAB_VSM_LOG`): this frame's movers and their rectangles' areas.
        let count_changed = cache.models.len() != placements;
        let mut movers = 0usize;
        let mut areas = [0.0f64; 2];
        // Each rectangle's highest caster point, light-space height (VdFrame::tops).
        let mut tops: Vec<f64> = vec![];
        // The other lookups keep the whole-map invalidation for a changed placement count.
        if count_changed && s.lookup != VirtualLookup::Disk {
            invalidated = [true; MAX_LEVELS];
            surface_flush = true;
        } else {
            surface_flush = count_changed;
            // SK1: deformation invalidates caster pages even at a fixed model matrix; P-SHOW:
            // only a new pose deforms (per placement, in placement order, collected once:
            // P-NRT's O(placements^2) find). A changed placement count compares by index: an
            // index past either list is a caster appearing or leaving, and a placement that
            // moved to another index changed its model or bounds there. Placements that cast no
            // shadow before or now touch no page.
            let previous = cache.models.len();
            for p in 0..placements.max(previous) {
                let (old, new) = (p < previous, p < placements);
                let casting = (old && cache.casts[p]) || (new && casts[p]);
                let changed = !(old && new)
                    || models[p] != cache.models[p]
                    || casts[p] != cache.casts[p]
                    || bounds[p].min != cache.bounds[p].min
                    || bounds[p].max != cache.bounds[p].max
                    || crate::renderer::skinning::deformed(&cache.poses, &poses, p);
                if !casting || !changed {
                    continue;
                }
                let both = |f: &dyn Fn(&crate::shadow_plan::Bounds) -> [glam::DVec2; 2]| {
                    let sides = [old.then(|| f(&cache.bounds[p])), new.then(|| f(&bounds[p]))];
                    let mut it = sides.into_iter().flatten();
                    let first = it.next().unwrap();
                    it.fold(first, |[a, b], [c, d]| [a.min(c), b.max(d)])
                };
                rects.push(both(&rect));
                screens.push(both(&screen));
                let top = |b: &crate::shadow_plan::Bounds| corners(b).map(|c| c.dot(l)).fold(f64::MIN, f64::max);
                tops.push(match (old, new) {
                    (true, true) => top(&cache.bounds[p]).max(top(&bounds[p])),
                    (true, false) => top(&cache.bounds[p]),
                    _ => top(&bounds[p]),
                });
            }
            movers = rects.len();
            if let Some(first) = rects.first() {
                let (mut lo, mut hi) = (first[0], first[1]);
                for [a, b] in &rects {
                    areas[0] += (b.x - a.x) * (b.y - a.y);
                    lo = lo.min(*a);
                    hi = hi.max(*b);
                }
                areas[1] = (hi.x - lo.x) * (hi.y - lo.y);
            }
            if rects.len() > MAX_RECTS {
                cluster_rects(&mut rects, &mut screens, &mut tops, MAX_RECTS);
            }
        }
        cache.models = models;
        cache.casts = casts;
        cache.bounds = bounds;
        cache.poses = poses;
        // Sparse with the Disk lookup only: the other lookups read the dense layout.
        let sparse = sparse_switch() && s.lookup == VirtualLookup::Disk;
        let pages = i64::from(if sparse && !sparse_dense_windows() { SPARSE_PAGES } else { s.pages });
        let eye_light = glam::DVec2::new(eye.dot(u), eye.dot(v));
        // U-FIXED forward windows: the finest levels' windows sit ahead of the eye, in whole
        // pages toward the view's sector (`forward_sector`).
        let forward = forward_windows();
        let ahead = -camera.view().inverse().z_axis.truncate().as_dvec3();
        cache.forward = forward
            .and_then(|_| forward_sector(cache.forward, glam::DVec2::new(ahead.dot(u), ahead.dot(v))));
        let mut level_bytes = [0u8; MAX_LEVELS * 32];
        let mut levels_text = String::new();
        for (i, &rung) in rungs.iter().enumerate() {
            let texel = f64::from(s.finest_texel) * 2f64.powi(rung);
            let page = texel * f64::from(PAGE);
            let shift = match (forward, cache.forward) {
                (Some((f, n)), Some(sector)) if i < n => {
                    let a = f64::from(sector) * std::f64::consts::FRAC_PI_4;
                    let half = 0.5 * pages as f64 * f;
                    [(half * a.cos()).round() as i64, (half * a.sin()).round() as i64]
                }
                _ => [0, 0],
            };
            let centre = [eye_light.x, eye_light.y].map(|x| (x / page).floor() as i64);
            let centre = [centre[0] + shift[0], centre[1] + shift[1]];
            let origin = if sparse {
                // The page table is toroidal over absolute pages: the window follows the eye's
                // page every frame and keeps the pages it still covers (their tags). With the dense
                // windows it moves as the dense one does (a page of slack each way).
                let keep = cache.origins[i].filter(|o| {
                    sparse_dense_windows() && (0..2).all(|a| (centre[a] - (o[a] + pages / 2)).abs() <= 1)
                });
                let origin = keep.unwrap_or([centre[0] - pages / 2, centre[1] - pages / 2]);
                cache.origins[i] = Some(origin);
                if invalidated[i] {
                    cache.epochs[i] = cache.epochs[i].wrapping_add(1).max(1);
                }
                origin
            } else {
                let keep = cache.origins[i].filter(|o| {
                    !invalidated[i] && (0..2).all(|a| (centre[a] - (o[a] + pages / 2)).abs() <= 1)
                });
                let origin = keep.unwrap_or([centre[0] - pages / 2, centre[1] - pages / 2]);
                if keep.is_none() {
                    invalidated[i] = true;
                    cache.origins[i] = Some(origin);
                    cache.epochs[i] = cache.epochs[i].wrapping_add(1).max(1);
                }
                origin
            };
            let lo = glam::DVec2::new(origin[0] as f64 * page, origin[1] as f64 * page) - eye_light;
            levels_text += &format!("{} {} {}\n", lo.x, lo.y, texel);
            // The caster cut's error bound at this level (negative: original geometry).
            let caster_error = if s.caster_error_texels < 0.0 {
                -1.0
            } else {
                f64::from(s.caster_error_texels) * texel
            };
            let entry = &mut level_bytes[i * 32..i * 32 + 32];
            for (k, value) in [lo.x as f32, lo.y as f32, texel as f32, caster_error as f32]
                .iter()
                .enumerate()
            {
                entry[k * 4..k * 4 + 4].copy_from_slice(&value.to_ne_bytes());
            }
            // Sparse: the window's first absolute page (wrapping) for the toroidal table.
            let first = if sparse {
                [origin[0] as u32, origin[1] as u32]
            } else {
                [0, 0]
            };
            for (k, value) in [cache.epochs[i], rung as u32, first[0], first[1]]
                .iter()
                .enumerate()
            {
                entry[16 + k * 4..20 + k * 4].copy_from_slice(&value.to_ne_bytes());
            }
        }
        // Measurement (`RENDERLAB_VD_DUMP`): the levels of the dump's first frame.
        if let Some((dir, first, _)) = dump_spec()
            && self.frames + 1 == *first
        {
            let _ = std::fs::create_dir_all(dir);
            levels_text += &format!("eye {} {} {}\nu {} {} {}\nv {} {} {}\nl {} {} {}\n", eye.x, eye.y, eye.z, u.x, u.y, u.z, v.x, v.y, v.z, l.x, l.y, l.z);
            // The sun (toward it), its angular radius, the height encoding (height = stored
            // f32 x range + low) and the dense layout's side and level count.
            let sun = -travel.as_dvec3();
            levels_text += &format!(
                "sun {} {} {}\ndisk {}\ndepth {} {}\nlayout {} {}\n",
                sun.x,
                sun.y,
                sun.z,
                disk,
                heights[0],
                heights[1] - heights[0],
                pages * i64::from(PAGE),
                rungs.len()
            );
            let _ = std::fs::write(dir.join(format!("levels-{first}.txt")), &levels_text);
        }
        let casters = state.casters.as_ref().unwrap();
        let primitive_bits = casters.primitive_bits;
        let cluster_count = casters.instances.count;
        if 32 - (placements as u32 + 1).leading_zeros() + primitive_bits > 32 {
            return Err(Error::InvalidInput(
                "SoftShadows::Virtual packs placement and primitive into 32 bits; the scene exceeds that",
            ));
        }
        let mut frame = Vec::with_capacity(FRAME_BYTES);
        let mut f32s = |values: [f64; 4]| {
            for value in values {
                frame.extend_from_slice(&(value as f32).to_ne_bytes());
            }
        };
        f32s([u.x, u.y, u.z, 0.0]);
        f32s([v.x, v.y, v.z, 0.0]);
        f32s([l.x, l.y, l.z, 0.0]);
        f32s([eye.x, eye.y, eye.z, footprint]);
        let range = heights[1] - heights[0];
        f32s([heights[0], 1.0 / range, range, heights[1]]);
        f32s([
            f64::from(s.near),
            f64::from(s.finest_texel),
            slope,
            f64::from(s.texels_per_pixel_log2),
        ]);
        for value in [
            levels as u32,
            pages as u32,
            cluster_count,
            rects.len() as u32,
            primitive_bits,
            s.march_samples,
            s.bias_ulps,
            // N8k: bit 8, the hybrid's queue (virtual_shadow_lookup.wgsl vmap_hybrid); bit 9 the
            // sparse layout (virtual_shadow.wgsl vsm_sparse); bit 10 the peel gap (vsm_write).
            u32::from(s.ring)
                | u32::from(s.peel_own) << 1
                | s.first_block << 2
                | u32::from(s.lookup == VirtualLookup::Hybrid) << 8
                | u32::from(sparse) << 9
                | u32::from(s.lookup == VirtualLookup::Disk && peel_gap_on()) << 10,
        ] {
            frame.extend_from_slice(&value.to_ne_bytes());
        }
        frame.extend_from_slice(&level_bytes);
        for list in [&rects, &screens] {
            for i in 0..MAX_RECTS {
                let [lo, hi] = list.get(i).copied().unwrap_or([glam::DVec2::ZERO; 2]);
                for value in [lo.x, lo.y, hi.x, hi.y] {
                    frame.extend_from_slice(&(value as f32).to_ne_bytes());
                }
            }
        }
        // Ring horizons: (re)built when the draw list's geometry changes.
        // Every addressed triangle, appended LOD triangles included (LOD receivers).
        // N8k, N-VSM1: the map and disk lookups read neither, so they keep none.
        let map = !state.settings.lookup.walks();
        let coverage = state.settings.walk_records;
        let horizon_key: Vec<(usize, u32, u32, u64)> = draws
            .iter()
            .map(|d| {
                let addressed = if map {
                    0
                } else {
                    addressed_triangles(d.mesh) as u32
                };
                let recorded = match coverage {
                    _ if map => 0,
                    WalkRecords::Off => 0,
                    WalkRecords::Source => d.mesh.index_count / 3,
                    WalkRecords::All => addressed,
                };
                (
                    Arc::as_ptr(&d.mesh.index) as usize,
                    addressed,
                    recorded,
                    d.mesh.skin.as_ref().map_or(0, |s| s.revision),
                )
            })
            .collect();
        if state.horizons.as_ref().is_none_or(|h| {
            h.key.len() != horizon_key.len()
                || h.key
                    .iter()
                    .zip(&horizon_key)
                    .any(|(a, b)| (a.0, a.1, a.2) != (b.0, b.1, b.2))
        }) {
            let mut offsets = vec![];
            let mut words = 0u32;
            for &(_, triangles, _, _) in &horizon_key {
                offsets.push(words);
                words += triangles;
            }
            let store = self.ledger.own(
                self.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("N8 ring horizons"),
                    size: u64::from(words.max(1)) * 4,
                    usage: wgpu::BufferUsages::STORAGE,
                    mapped_at_creation: false,
                }),
                ResourceKind::Buffer,
            );
            let params = self.ledger.own(
                self.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("N8 ring horizon passes"),
                    size: crate::TRACED_DRAWS as u64 * HORIZON_STRIDE,
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                }),
                ResourceKind::Buffer,
            );
            let mut bytes = vec![0u8; crate::TRACED_DRAWS as usize * HORIZON_STRIDE as usize];
            for (d, (&(_, triangles, _, _), &offset)) in
                horizon_key.iter().zip(&offsets).enumerate()
            {
                let at = d * HORIZON_STRIDE as usize;
                for (k, value) in [d as u32, triangles, offset, 0].iter().enumerate() {
                    bytes[at + k * 4..at + k * 4 + 4].copy_from_slice(&value.to_ne_bytes());
                }
            }
            self.queue.write_buffer(&params, 0, &bytes);
            let group = self.ledger.own(
                self.device.create_bind_group(&wgpu::BindGroupDescriptor {
                    label: Some("N8 ring horizon pass"),
                    layout: &state.layouts.horizon,
                    entries: &[
                        wgpu::BindGroupEntry {
                            binding: 22,
                            resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                                buffer: &params,
                                offset: 0,
                                size: wgpu::BufferSize::new(16),
                            }),
                        },
                        buffer(23, &store),
                    ],
                }),
                ResourceKind::BindGroup,
            );
            if words > 1 << 25 {
                return Err(Error::InvalidInput(
                    "SoftShadows::Virtual addresses at most 2^25 triangles per draw list",
                ));
            }
            // N8g walk records, N8h layout: every batch's recorded triangles in one numbering,
            // in segments of `SEGMENT` records, each one binding of the lookup's array. Batches
            // past the array (or a device whose binding limit is below a segment) read the
            // chains instead.
            let limits = self.device.limits();
            let usable = SEGMENT_BYTES
                <= limits
                    .max_storage_buffer_binding_size
                    .min(limits.max_buffer_size);
            let capacity = if usable {
                u64::from(crate::TRACED_DRAWS) * u64::from(SEGMENT)
            } else {
                0
            };
            let mut records = vec![];
            let mut total = 0u64;
            for &(_, _, recorded, _) in &horizon_key {
                if total + u64::from(recorded) <= capacity {
                    records.push([total as u32, recorded]);
                    total += u64::from(recorded);
                } else {
                    records.push([0, 0]);
                }
            }
            // Build pieces: one batch within one segment.
            let mut pieces = vec![];
            for (d, &[first, recorded]) in records.iter().enumerate() {
                let mut done = 0;
                while done < recorded {
                    let at = first + done;
                    let count = (recorded - done).min(SEGMENT - at % SEGMENT);
                    pieces.push((at / SEGMENT, [d as u32, count, done, at % SEGMENT]));
                    done += count;
                }
            }
            let record_params = self.ledger.own(
                self.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("N8g walk record passes"),
                    size: MAX_PIECES * HORIZON_STRIDE,
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                    mapped_at_creation: false,
                }),
                ResourceKind::Buffer,
            );
            let mut bytes = vec![0u8; pieces.len().max(1) * HORIZON_STRIDE as usize];
            for (i, (_, piece)) in pieces.iter().enumerate() {
                let at = i * HORIZON_STRIDE as usize;
                for (k, value) in piece.iter().enumerate() {
                    bytes[at + k * 4..at + k * 4 + 4].copy_from_slice(&value.to_ne_bytes());
                }
            }
            self.queue.write_buffer(&record_params, 0, &bytes);
            let segments: Vec<_> = (0..total.div_ceil(u64::from(SEGMENT)))
                .map(|k| {
                    let count = (total - k * u64::from(SEGMENT)).min(u64::from(SEGMENT));
                    self.ledger.own(
                        self.device.create_buffer(&wgpu::BufferDescriptor {
                            label: Some("N8g walk records"),
                            size: count * RECORD_BYTES,
                            usage: wgpu::BufferUsages::STORAGE,
                            mapped_at_creation: false,
                        }),
                        ResourceKind::Buffer,
                    )
                })
                .collect();
            let pieces: Vec<_> = pieces
                .iter()
                .map(|&(segment, [batch, count, _, _])| {
                    let build = self.ledger.own(
                        self.device.create_bind_group(&wgpu::BindGroupDescriptor {
                            label: Some("N8g walk record pass"),
                            layout: &state.layouts.horizon,
                            entries: &[
                                wgpu::BindGroupEntry {
                                    binding: 22,
                                    resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                                        buffer: &record_params,
                                        offset: 0,
                                        size: wgpu::BufferSize::new(16),
                                    }),
                                },
                                buffer(23, &segments[segment as usize]),
                            ],
                        }),
                        ResourceKind::BindGroup,
                    );
                    (count, batch, build)
                })
                .collect();
            let absent = self.ledger.own(
                self.device.create_buffer(&wgpu::BufferDescriptor {
                    label: Some("N8g absent walk records"),
                    size: RECORD_BYTES,
                    usage: wgpu::BufferUsages::STORAGE,
                    mapped_at_creation: false,
                }),
                ResourceKind::Buffer,
            );
            let bindings: Vec<_> = segments
                .iter()
                .map(|b| b.as_entire_buffer_binding())
                .chain(std::iter::repeat(absent.as_entire_buffer_binding()))
                .take(crate::primary_ray::bound_slots(&self.device, segments.len()))
                .collect();
            let record_array = self.ledger.own(
                self.device.create_bind_group(&wgpu::BindGroupDescriptor {
                    label: Some("N8g walk records"),
                    layout: &state.layouts.records,
                    entries: &[wgpu::BindGroupEntry {
                        binding: 9,
                        resource: wgpu::BindingResource::BufferArray(&bindings),
                    }],
                }),
                ResourceKind::BindGroup,
            );
            state.horizons = Some(Horizons {
                key: horizon_key,
                offsets,
                _allocation: self.ledger.allocate(
                    AllocationKind::Shadow,
                    u64::from(words) * 4 + total * RECORD_BYTES,
                ),
                buffer: store,
                params,
                group,
                records,
                segments,
                pieces,
                record_params,
                record_array,
                _absent: absent,
                dispatch: true,
                dirty: vec![true; draws.len()],
            });
        } else if let Some(h) = &mut state.horizons {
            h.dirty = h
                .key
                .iter()
                .zip(&horizon_key)
                .map(|(a, b)| a.3 != b.3)
                .collect();
            h.dispatch = h.dirty.iter().any(|&dirty| dirty);
            h.key = horizon_key;
        }
        // Each batch's first horizon word, then (N8h) its first record and recorded triangles.
        let h = state.horizons.as_ref().unwrap();
        for b in 0..crate::TRACED_DRAWS as usize {
            let offset = h.offsets.get(b).copied().unwrap_or(0);
            frame.extend_from_slice(&offset.to_ne_bytes());
        }
        for b in 0..crate::TRACED_DRAWS as usize {
            for value in h.records.get(b).copied().unwrap_or([0, 0]) {
                frame.extend_from_slice(&value.to_ne_bytes());
            }
        }
        if let Some(path) = vsm_log() {
            let texels: Vec<String> = rungs
                .iter()
                .map(|&r| format!("{:.4}", f64::from(s.finest_texel) * 2f64.powi(r)))
                .collect();
            let line = format!(
                "{{\"placements\":{placements},\"movers\":{movers},\"count_changed\":{count_changed},\"rects\":{},\"invalidated\":{},\"levels\":{levels},\"area_sum\":{:.3},\"area_union\":{:.3},\"texels\":[{}]}}",
                rects.len(),
                invalidated[..levels].iter().filter(|&&b| b).count(),
                areas[0],
                areas[1],
                texels.join(",")
            );
            use std::io::Write;
            let _ = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .and_then(|mut f| writeln!(f, "{line}"));
        }
        state.levels = levels;
        state.stats = VirtualShadowStats {
            levels: levels as u32,
            finest_level: rungs[0],
            invalidated_levels: invalidated[..levels].iter().filter(|&&b| b).count() as u32,
            moved_rects: rects.len() as u32,
            clusters: cluster_count,
            page_work: true,
            occluder_gather_frame: false,
            ..state.stats
        };
        let created = state.ensure_resources(
            &self.device,
            &self.ledger,
            levels,
            [size.width, size.height],
            self.submissions,
            sparse,
            &self.queue,
        )?;
        let constants = state.constants.clone();
        let rebuild = constants != state.built;
        // N8k: `VMAP_` constants are the map lookup's, the others the exact lookup's (N8n: but
        // `VSC_`, the surface cache's).
        let (map_constants, exact): (Vec<_>, Vec<_>) = constants
            .iter()
            .copied()
            .filter(|(name, _)| {
                !name.starts_with(surface_cache::CONSTANTS) && !name.starts_with(DISK_CONSTANTS)
            })
            .partition(|(name, _)| name.starts_with(MAP_CONSTANTS));
        if rebuild {
            // N-VSM1: `VD_` constants are the disk lookup's.
            let disk_constants: Vec<_> = constants
                .iter()
                .copied()
                .filter(|(name, _)| name.starts_with(DISK_CONSTANTS))
                .collect();
            let disk_entry = |entry| {
                self.ledger.own(
                    self.device
                        .create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                            label: Some(entry),
                            layout: Some(&state.disk_layout),
                            module: &state.disk_module,
                            entry_point: Some(entry),
                            compilation_options: wgpu::PipelineCompilationOptions {
                                constants: &disk_constants,
                                ..Default::default()
                            },
                            cache: None,
                        }),
                    ResourceKind::ComputePipeline,
                )
            };
            state.pipelines.disk = disk_entry("vd_lookup");
            let map = |entry, layout: &wgpu::PipelineLayout| {
                self.ledger.own(
                    self.device
                        .create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                            label: Some(entry),
                            layout: Some(layout),
                            module: &state.map_module,
                            entry_point: Some(entry),
                            compilation_options: wgpu::PipelineCompilationOptions {
                                constants: &map_constants,
                                ..Default::default()
                            },
                            cache: None,
                        }),
                    ResourceKind::ComputePipeline,
                )
            };
            state.pipelines.map = map("vmap_lookup", &state.map_layout);
            state.pipelines.queue_args = map("vmap_queue_args", &state.queue_layout);
        }
        if state.debug && state.pipelines.debug.is_none() || rebuild {
            let layout = &state.lookup_layout;
            let lookup = |label, debug: bool| {
                // The hybrid's own constant exists only in its module.
                let mut constants: Vec<_> = exact
                    .iter()
                    .copied()
                    .filter(|(name, _)| !name.starts_with("VSM_QUEUED"))
                    .collect();
                constants.push(("VSM_DEBUG", f64::from(u8::from(debug))));
                self.ledger.own(
                    self.device
                        .create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                            label: Some(label),
                            layout: Some(layout),
                            module: &state.module,
                            entry_point: Some("vsm_lookup"),
                            compilation_options: wgpu::PipelineCompilationOptions {
                                constants: &constants,
                                ..Default::default()
                            },
                            cache: None,
                        }),
                    ResourceKind::ComputePipeline,
                )
            };
            let debug = state.debug.then(|| lookup("vsm_lookup debug", true));
            if rebuild {
                state.pipelines.lookup = lookup("vsm_lookup", false);
                state.built = constants.clone();
                state.pipelines.queued = None;
            }
            state.pipelines.debug = debug;
        }
        if state.persistent_groups().1 && state.pipelines.order.is_none() {
            state.pipelines.order = Some(order_pipelines(&self.device, &self.ledger, state));
        }
        // N8k hybrid: the exact lookup over the queue, with the exact lookup's constants.
        if state.settings.lookup == VirtualLookup::Hybrid && state.pipelines.queued.is_none() {
            let module = state.hybrid_module.get_or_insert_with(|| {
                self.ledger.own(
                    self.device
                        .create_engine_shader_module(wgpu::ShaderModuleDescriptor {
                            label: Some("N8k hybrid exact lookup"),
                            source: wgpu::ShaderSource::Wgsl(hybrid_source().into()),
                        }),
                    ResourceKind::ShaderModule,
                )
            });
            let mut constants = exact.clone();
            constants.push(("VSM_DEBUG", 0.0));
            state.pipelines.queued = Some(
                self.ledger.own(
                    self.device
                        .create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                            label: Some("vsm_lookup_queued"),
                            layout: Some(&state.lookup_layout),
                            module,
                            entry_point: Some("vsm_lookup_queued"),
                            compilation_options: wgpu::PipelineCompilationOptions {
                                constants: &constants,
                                ..Default::default()
                            },
                            cache: None,
                        }),
                    ResourceKind::ComputePipeline,
                ),
            );
        }
        if state.settings.lookup == VirtualLookup::Surface {
            state.surface.as_mut().unwrap().ensure_pipelines(
                &self.device,
                &self.ledger,
                &state.lookup_layout,
                &constants,
            );
            if let Some(s4) = state.s4.as_mut() {
                s4.ensure_pipeline(&self.device, &self.ledger, &constants);
            }
        }
        let casters = state.casters.as_ref().unwrap();
        // Compare the uploaded view-projection's bits on the CPU: projection jitter,
        // aspect and depth planes can change receivers without changing the view/FOV.
        let mut key: Vec<u64> = camera
            .matrix(size.width, size.height)
            .to_cols_array()
            .iter()
            .map(|v| u64::from(v.to_bits()))
            .collect();
        key.extend([
            u64::from(size.width),
            u64::from(size.height),
            casters.generation,
        ]);
        key.extend(rungs.iter().map(|&rung| rung as u64));
        key.extend(light_bits.map(u64::from));
        // The disk sets the march radius, so page requests depend on it too.
        key.push(slope.to_bits());
        // Receivers: the primary producer and its cut, so the rolling refresh never keeps
        // counts of other receivers.
        key.extend([
            self.primary_mode as u64,
            u64::from(self.lod_pixels.to_bits()),
            u64::from(self.software_extent.to_bits()),
            u64::from(self.lod_lift.to_bits()),
        ]);
        for i in 0..levels {
            let o = state.cache.origins[i].unwrap_or_default();
            key.extend([o[0] as u64, o[1] as u64, u64::from(state.cache.epochs[i])]);
        }
        // P-NSQ: a frame that rotates the directions never keeps counts of other directions
        // (TR1's lattice repeats its centre offset at k = 255 and 0, one matrix for both).
        key.push(u64::from(rotation));
        // Page requests hold (WGSL vd_mark): the same key with the camera unjittered and without
        // the frame's direction rotation. While it holds, the receivers moved by under a pixel
        // (TR1's jitter), well inside their windows' page margins, so last frame's requests and
        // receiver levels stand and the mark pass does not run (`RENDERLAB_VD_REQUESTS_HOLD=0`
        // marks every page-work frame).
        let mut held_key: Vec<u64> = camera
            .unjittered()
            .matrix(size.width, size.height)
            .to_cols_array()
            .iter()
            .map(|v| u64::from(v.to_bits()))
            .collect();
        held_key.extend_from_slice(&key[16..key.len() - 1]);
        state.requests_held = requests_hold_on()
            && s.lookup == VirtualLookup::Disk
            && !created
            && rects.is_empty()
            && held_key == state.requests_key;
        state.requests_key = held_key;
        // N8f: moved casters alone (camera, sun basis, receivers and windows kept) still roll.
        let casters_only = !created && !rects.is_empty() && key == state.key;
        state.page_work = created || !rects.is_empty() || key != state.key;
        state.stats.page_work = state.page_work;
        state.key = key;
        // N8e rolling refresh: a frame that changes nothing but the sun (inside the map's
        // hysteresis) keeps the counts of the tiles it does not look up. The renderer clears
        // `rolling` whenever another pass writes the visibility target.
        // N8n: the surface cache keeps every cell itself; its frames never roll.
        let was_rolling = state.rolling;
        let rolling = state.rolling
            && (!state.page_work || casters_only)
            && !rebuild
            && s.refresh > 1
            // N-VSM1: the disk lookup's frames differ by TR1's jitter alone; it never rolls.
            && !matches!(s.lookup, VirtualLookup::Surface | VirtualLookup::Disk);
        state.casters_only = rolling && casters_only;
        state.history_frames = if rolling {
            state.history_frames.wrapping_add(1)
        } else {
            0
        };
        state.rolling = true;
        let schedule = if rolling {
            let [a, b] = refresh_block(s.refresh);
            let [x, y] = refresh_tile(s.refresh, state.history_frames);
            a | b << 4 | x << 8 | y << 12 | 1 << 16
        } else {
            0
        };
        state.schedule = schedule;
        if s.lookup == VirtualLookup::Surface {
            // N8n: the cells' epochs. A cell depends on the sun, the casters, the receiver
            // producer and its cut; the camera only chooses which cells are asked for. A still
            // frame (N8e's rolling condition, N8f's casters-only frames included) keeps the
            // target's counts where nothing changed them.
            let still = was_rolling && (!state.page_work || casters_only) && !rebuild;
            let producer = vec![
                self.primary_mode as u64,
                u64::from(self.lod_pixels.to_bits()),
                u64::from(self.software_extent.to_bits()),
                u64::from(self.lod_lift.to_bits()),
                state.casters.as_ref().unwrap().generation,
            ];
            let sun = (-travel).normalize().to_array().map(f32::to_bits);
            state.surface.as_mut().unwrap().advance(
                &self.queue,
                sun,
                !rects.is_empty(),
                surface_flush || sun_rebased || ladder_changed,
                producer,
                still,
            );
        }
        for value in [
            s.directions,
            schedule,
            s.walk_cap,
            u32::from(state.casters_only),
        ] {
            frame.extend_from_slice(&value.to_ne_bytes());
        }
        // P-NSQ: one batch and this frame's rotation; prepare_virtual_sampling raises the batches
        // once TR1 has chosen its budget.
        let exact = matches!(s.lookup, VirtualLookup::Exact | VirtualLookup::Surface);
        let truncated = u32::from(exact && s.truncated_walks_block);
        for value in [1, rotation, truncated, s.walk_steps] {
            frame.extend_from_slice(&u32::to_ne_bytes(value));
        }
        // P-RELIT: no restart zones until prepare_virtual_sampling has TR1's.
        frame.extend_from_slice(&[0; ZONES_BYTES]);
        debug_assert_eq!(frame.len(), FRAME_BYTES);
        let state = self.view.virtual_shadows.as_mut().unwrap();
        if state.page_work {
            state.pool_frame = state.pool_frame.wrapping_add(1);
        }
        let pool_frame = state.pool_frame;
        let requests_held = state.requests_held;
        let casters = state.casters.as_ref().unwrap();
        let r = state.resources.as_mut().unwrap();
        self.queue.write_buffer(&r.frame, 0, &frame);
        if r.sparse && state.page_work {
            // The pool header's per-frame words (WGSL `vsm_pool`): an empty raster list, the
            // budget's counter, this frame's failure word, and the frame, budget and size.
            let words = |values: &[u32]| -> Vec<u8> {
                values.iter().flat_map(|w| w.to_ne_bytes()).collect()
            };
            self.queue.write_buffer(&r.pool, 0, &words(&[0, 1, 1, 0]));
            self.queue.write_buffer(&r.pool, 20, &words(&[0]));
            self.queue
                .write_buffer(&r.pool, 24 + 4 * u64::from(pool_frame & 1), &words(&[0]));
            self.queue.write_buffer(
                &r.pool,
                32,
                &words(&[pool_frame, pool_settings().1, r.capacity, 0]),
            );
        }
        if s.lookup == VirtualLookup::Disk {
            // N-VSM1 `VdFrame`: the receivers' world-to-clip matrix and the previous frame's,
            // `reuse` (zero until prepare_virtual_sampling has TR1's plan), the image size and
            // TR1's frame.
            let clip = camera.matrix(size.width, size.height).to_cols_array();
            let previous = r.disk_clip.replace(clip).unwrap_or(clip);
            r.disk_parity ^= 1;
            // The levels the mark writes carry it; the lookup chooses its own for older ones.
            if !requests_held {
                r.mark_generation = r.mark_generation.wrapping_add(1).max(1);
            }
            let mut bytes = Vec::with_capacity(DISK_FRAME_BYTES as usize);
            for value in clip.into_iter().chain(previous) {
                bytes.extend_from_slice(&value.to_ne_bytes());
            }
            for w in [0, r.mark_generation, r.disk_parity, 0] {
                bytes.extend_from_slice(&w.to_ne_bytes());
            }
            for i in 0..MAX_RECTS {
                let top = tops.get(i).map_or(0.0, |&t| t as f32);
                bytes.extend_from_slice(&top.to_ne_bytes());
            }
            for value in [size.width as f32, size.height as f32, disk_jitter, 0.0] {
                bytes.extend_from_slice(&value.to_ne_bytes());
            }
            bytes.extend_from_slice(&disk_pattern());
            debug_assert_eq!(bytes.len() as u64, DISK_FRAME_BYTES);
            self.queue.write_buffer(&r.disk_frame, 0, &bytes);
            self.uploads.shadows += DISK_FRAME_BYTES;
        }
        let mut pass = vec![0u8; PASS_ENTRIES * PASS_STRIDE as usize];
        for i in 0..PASS_ENTRIES {
            let at = i * PASS_STRIDE as usize;
            let (index, tile) = if i < PASS_TILES {
                (i, 0)
            } else {
                ((i - PASS_TILES) / 4, (i - PASS_TILES) % 4)
            };
            pass[at..at + 4].copy_from_slice(&(index as u32).to_ne_bytes());
            pass[at + 4..at + 8].copy_from_slice(&(tile as u32).to_ne_bytes());
        }
        self.queue.write_buffer(&r.pass, 0, &pass);
        self.uploads.shadows += (FRAME_BYTES + pass.len()) as u64;

        let primary = self.view.primary.as_ref().unwrap();
        let targets = primary.targets.as_ref().unwrap();
        let fresh = self.view.fresh.as_ref().unwrap().targets.as_ref().unwrap();
        let (arrays_models, _) = primary.virtual_geometry().unwrap();
        let key = [
            (*targets.hit.texture).clone(),
            (*targets.tiles.texture).clone(),
            (*fresh.world.texture).clone(),
            (*fresh.visibility.texture).clone(),
        ];
        let horizons = (*state.horizons.as_ref().unwrap().buffer).clone();
        if r.groups.as_ref().is_none_or(|g| {
            g.key != key
                || &g.models != arrays_models
                || g.horizons != horizons
                || g.casters != casters.generation
        }) {
            let view = |t: &wgpu::Texture| t.create_view(&Default::default());
            let hit = view(&targets.hit.texture);
            let tiles = view(&targets.tiles.texture);
            let group =
                |label, layout: &wgpu::BindGroupLayout, entries: &[wgpu::BindGroupEntry<'_>]| {
                    self.ledger.own(
                        self.device.create_bind_group(&wgpu::BindGroupDescriptor {
                            label: Some(label),
                            layout,
                            entries,
                        }),
                        ResourceKind::BindGroup,
                    )
                };
            let l = &state.layouts;
            let clusters = &casters.instances.clusters.value;
            let groups = Groups {
                key,
                models: arrays_models.clone(),
                horizons: horizons.clone(),
                casters: casters.generation,
                mark: group(
                    "N8 page requests",
                    &l.mark,
                    &[
                        buffer(0, &r.frame),
                        buffer(1, &r.requests),
                        texture(7, &hit),
                        texture(8, &tiles),
                        texture(9, &fresh.world.view),
                        texture(14, &r.level_view),
                        buffer(50, &r.disk_frame),
                        buffer(52, &r.reach),
                    ],
                ),
                compact: group(
                    "N8 page cache",
                    &l.compact,
                    &[
                        buffer(0, &r.frame),
                        buffer(1, &r.requests),
                        buffer(2, &r.state),
                        buffer(29, &r.render),
                        buffer(37, &r.cull_args),
                        buffer(53, &r.pool),
                    ],
                ),
                cull: group(
                    "N8c caster cut and cull",
                    &l.cull,
                    &[
                        buffer(0, &r.frame),
                        buffer(25, clusters),
                        buffer(26, &casters.instances.groups.value),
                        buffer(27, &casters.work),
                        buffer(29, &r.render),
                    ],
                ),
                raster: group(
                    "N8c page raster",
                    &l.raster,
                    &[
                        buffer(0, &r.frame),
                        buffer(25, clusters),
                        buffer(29, &r.render),
                        buffer(31, &r.top),
                        buffer(32, &r.peel),
                        buffer(33, &casters.work),
                        buffer(54, &r.pool),
                        buffer(55, &r.state),
                        buffer(65, &r.cover),
                    ],
                ),
                mip: group(
                    "N8c max-mips",
                    &l.mip,
                    &[
                        buffer(0, &r.frame),
                        buffer(16, &r.top),
                        buffer(29, &r.render),
                        buffer(36, &r.mips),
                        buffer(54, &r.pool),
                        buffer(55, &r.state),
                        buffer(57, &r.outline),
                    ],
                ),
                pass: group(
                    "N8 page raster level",
                    &l.pass,
                    &[wgpu::BindGroupEntry {
                        binding: 30,
                        resource: wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                            buffer: &r.pass,
                            offset: 0,
                            size: wgpu::BufferSize::new(16),
                        }),
                    }],
                ),
                lookup: group(
                    "N8 visibility",
                    &l.lookup,
                    &[
                        buffer(0, &r.frame),
                        texture(7, &hit),
                        texture(8, &tiles),
                        texture(9, &fresh.world.view),
                        texture(10, &fresh.normal.view),
                        texture(15, &fresh.visibility.view),
                        buffer(16, &r.top),
                        texture(18, &r.level_view),
                        buffer(19, &r.peel),
                        buffer(20, &r.debug),
                        buffer(24, &horizons),
                        buffer(35, &r.mips),
                    ],
                ),
                resolve: group(
                    "N8k texel planes",
                    &l.resolve,
                    &[
                        buffer(0, &r.frame),
                        buffer(16, &r.top),
                        buffer(19, &r.peel),
                        buffer(29, &r.render),
                        buffer(41, &r.planes),
                        buffer(43, &r.errors),
                    ],
                ),
                map: group(
                    "N8k map visibility",
                    &l.map,
                    &[
                        buffer(0, &r.frame),
                        texture(7, &hit),
                        texture(8, &tiles),
                        texture(9, &fresh.world.view),
                        texture(10, &fresh.normal.view),
                        texture(15, &fresh.visibility.view),
                        buffer(16, &r.top),
                        texture(18, &r.level_view),
                        buffer(19, &r.peel),
                        buffer(35, &r.mips),
                        buffer(40, &r.planes),
                        buffer(42, &r.errors),
                        buffer(45, &r.minmips),
                        buffer(47, &r.queue),
                    ],
                ),
                queue: group(
                    "N8k hybrid queue dispatch",
                    &l.queue,
                    &[buffer(47, &r.queue), buffer(48, &r.queue_dispatch)],
                ),
                disk: group(
                    "N-VSM1 disk visibility",
                    &l.disk,
                    &[
                        buffer(0, &r.frame),
                        texture(7, &hit),
                        texture(8, &tiles),
                        texture(9, &fresh.world.view),
                        texture(10, &fresh.normal.view),
                        texture(15, &fresh.visibility.view),
                        buffer(16, &r.top),
                        texture(18, &r.level_view),
                        buffer(19, &r.peel),
                        buffer(35, &r.mips),
                        buffer(50, &r.disk_frame),
                        buffer(55, &r.state),
                        buffer(56, &r.outline),
                        buffer(62, &r.edges),
                        buffer(63, &r.history),
                        buffer(66, &r.cover),
                        buffer(68, &r.sides),
                    ],
                ),
                queued: group(
                    "N8k hybrid exact lookup",
                    &l.lookup,
                    &[
                        buffer(0, &r.frame),
                        texture(7, &hit),
                        texture(8, &tiles),
                        texture(9, &fresh.world.view),
                        texture(10, &fresh.normal.view),
                        texture(15, &fresh.visibility.view),
                        buffer(16, &r.top),
                        texture(18, &r.level_view),
                        buffer(19, &r.peel),
                        buffer(20, &r.queue),
                        buffer(24, &horizons),
                        buffer(35, &r.mips),
                    ],
                ),
                surface: state
                    .surface
                    .as_ref()
                    .filter(|_| state.settings.lookup == VirtualLookup::Surface)
                    .map(|surface| {
                        surface.groups(
                            &self.device,
                            &self.ledger,
                            r,
                            [
                                &hit,
                                &tiles,
                                &fresh.world.view,
                                &fresh.normal.view,
                                &fresh.visibility.view,
                            ],
                        )
                    }),
                mip_dispatch: group(
                    "N8k mip dispatch arguments",
                    &l.mip_dispatch,
                    &[
                        buffer(0, &r.frame),
                        buffer(37, &r.cull_args),
                        buffer(46, &r.mip_args),
                    ],
                ),
                minmip: group(
                    "N8k min-mips",
                    &l.minmip,
                    &[
                        buffer(0, &r.frame),
                        buffer(16, &r.top),
                        buffer(29, &r.render),
                        buffer(44, &r.minmips),
                    ],
                ),
            };
            r.groups = Some(groups);
        }
        Ok(())
    }

    /// Page requests, compaction and the stale-page raster, then the 8-direction lookup
    /// into the fresh visibility target. `timestamps` brackets all of it; `mark` names its
    /// parts for the pass log (`sun_shadow.requests`, `.raster`, `.planes`, `.lookup`,
    /// `.queued`; src/pass_timeline.rs).
    pub(super) fn encode_virtual(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        timestamps: Option<wgpu::ComputePassTimestampWrites<'_>>,
        mark: &mut dyn FnMut(&mut wgpu::CommandEncoder, &'static str),
    ) {
        let state = self.view.virtual_shadows.as_ref().unwrap();
        let r = state.resources.as_ref().unwrap();
        let g = r.groups.as_ref().unwrap();
        let p = &state.pipelines;
        let [width, height] = r.size;
        let (persist, order) = state.persistent_groups();
        if state.debug {
            encoder.clear_buffer(&r.debug, 0, None);
        } else if persist != 0 {
            encoder.clear_buffer(&r.debug, 0, Some(SCRATCH_HEADER));
        }
        if state.page_work {
            mark(encoder, "sun_shadow.requests");
            self.encode_virtual_pages(encoder, timestamps.as_ref(), mark);
        }
        let primary = self.view.primary.as_ref().unwrap();
        let (_, arrays) = primary.virtual_geometry().unwrap();
        let map = state.settings.lookup.map();
        let hybrid = state.settings.lookup == VirtualLookup::Hybrid;
        let disk = state.settings.lookup == VirtualLookup::Disk;
        let disk_sigma = disk
            && primary_ray_gpu::sun_sigma::enabled()
            && self.view.reconstruction_frame.is_some()
            && state.schedule == 0
            && primary.sun_sigma.is_some()
            && primary
                .targets
                .as_ref()
                .is_some_and(|t| t.sun_sigma.is_some());
        if map && state.page_work {
            mark(encoder, "sun_shadow.planes");
            // N8k: the planes of the pages rasterized this frame, one workgroup per page slot.
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("N8k texel planes"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&p.resolve);
            pass.set_bind_group(0, &*g.resolve, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.dispatch_workgroups(state.levels as u32 * r.pages * r.pages, 1, 1);
        }
        let exact_walk = state.settings.lookup.walks();
        if let Some(h) = state.horizons.as_ref().filter(|h| h.dispatch && exact_walk) {
            mark(encoder, "sun_shadow.records");
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("N8 ring horizons"),
                timestamp_writes: None,
            });
            pass.set_pipeline(&p.horizon);
            pass.set_bind_group(1, arrays, &[]);
            for (d, &(_, triangles, _, _)) in h.key.iter().enumerate() {
                if !h.dirty[d] {
                    continue;
                }
                pass.set_bind_group(0, &*h.group, &[d as u32 * HORIZON_STRIDE as u32]);
                pass.dispatch_workgroups(triangles.div_ceil(64), 1, 1);
            }
            // N8g walk records, one pass per piece.
            pass.set_pipeline(&p.record);
            for (i, (count, batch, group)) in h.pieces.iter().enumerate() {
                if !h.dirty[*batch as usize] {
                    continue;
                }
                pass.set_bind_group(0, &**group, &[i as u32 * HORIZON_STRIDE as u32]);
                pass.dispatch_workgroups(count.div_ceil(64), 1, 1);
            }
            let _ = (&h.params, &h.record_params, &h.segments);
        }
        if let Some(surface) = state
            .surface
            .as_ref()
            .filter(|_| state.settings.lookup == VirtualLookup::Surface)
        {
            mark(encoder, "sun_shadow.lookup");
            // N8n: probe, queued walk and insert; page work (if any) began the span.
            let timestamps = timestamps.map(|t| wgpu::ComputePassTimestampWrites {
                query_set: t.query_set,
                beginning_of_pass_write_index: if state.page_work {
                    None
                } else {
                    t.beginning_of_pass_write_index
                },
                end_of_pass_write_index: t.end_of_pass_write_index,
            });
            surface.encode(
                encoder,
                timestamps,
                r,
                g.surface.as_ref().unwrap(),
                &g.queued,
                arrays,
                &state.horizons.as_ref().unwrap().record_array,
                self.lighting.bind(),
                state.s4.as_ref().and_then(|s| s.dispatch()),
            );
            return;
        }
        if hybrid {
            encoder.clear_buffer(&r.queue, 0, Some(16));
        }
        if disk {
            encoder.clear_buffer(&r.edges, 0, None);
        }
        mark(encoder, "sun_shadow.lookup");
        let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
            label: Some("N8 ring and map visibility"),
            timestamp_writes: timestamps
                .as_ref()
                .map(|t| wgpu::ComputePassTimestampWrites {
                    query_set: t.query_set,
                    beginning_of_pass_write_index: if state.page_work {
                        None
                    } else {
                        t.beginning_of_pass_write_index
                    },
                    // The hybrid's exact pass or SIGMA's final denoise pass ends the span instead.
                    end_of_pass_write_index: if hybrid || disk_sigma {
                        None
                    } else {
                        t.end_of_pass_write_index
                    },
                })
                // A pass needs one of its timestamps (page work began the span).
                .filter(|t| {
                    t.beginning_of_pass_write_index.is_some() || t.end_of_pass_write_index.is_some()
                }),
        });
        if map {
            pass.set_pipeline(&p.map);
            pass.set_bind_group(0, &*g.map, &[]);
        } else if disk {
            pass.set_pipeline(if disk_sigma { &p.disk_sigma } else { &p.disk });
            pass.set_bind_group(0, &*g.disk, &[]);
            pass.set_bind_group(1, arrays, &[]);
        } else {
            pass.set_bind_group(0, &*g.lookup, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.set_bind_group(2, &*state.horizons.as_ref().unwrap().record_array, &[]);
        }
        pass.set_bind_group(3, self.lighting.bind(), &[]);
        // One workgroup per trace tile; a rolling frame only one tile of every block, unless
        // it moved casters (N8f), which visits every tile for the pixels they reach. N8m:
        // persistent workgroups take those tiles from a queue instead, and the order passes
        // first sort them heaviest first.
        let [a, b] = if state.schedule != 0 && !state.casters_only {
            refresh_block(state.settings.refresh)
        } else {
            [1, 1]
        };
        let grid = [
            width.div_ceil(8).div_ceil(a),
            height.div_ceil(4).div_ceil(b),
        ];
        let tiles = grid[0] * grid[1];
        if map || disk {
            pass.dispatch_workgroups(grid[0], grid[1], 1);
        } else {
            // Casters-only frames keep the grid's order (vsm_lookup).
            if let (true, Some([count, place])) = (order && !state.casters_only, &p.order) {
                for pipeline in [count, place] {
                    pass.set_pipeline(pipeline);
                    pass.dispatch_workgroups(tiles.div_ceil(256), 1, 1);
                }
            }
            match (&p.debug, state.debug) {
                (Some(debug), true) => pass.set_pipeline(debug),
                _ => pass.set_pipeline(&p.lookup),
            }
            if persist != 0 {
                pass.dispatch_workgroups(persist.min(tiles), 1, 1);
            } else {
                pass.dispatch_workgroups(grid[0], grid[1], 1);
            }
        }
        drop(pass);
        if disk_sigma {
            mark(encoder, "sun_shadow.sigma");
            let sigma_end_ts = timestamps.as_ref().and_then(|t| {
                t.end_of_pass_write_index
                    .map(|idx| wgpu::ComputePassTimestampWrites {
                        query_set: t.query_set,
                        beginning_of_pass_write_index: None,
                        end_of_pass_write_index: Some(idx),
                    })
            });
            self.encode_sun_sigma_denoise(encoder, sigma_end_ts);
        }
        // The edge pixels (a line a frame with `RENDERLAB_VD_EDGE_LOG=<file>`) and the receivers
        // whose level the ladder no longer holds (`stale_levels`), every frame.
        if disk {
            state.edge_counts.lock().unwrap().record(encoder, &r.edges, 0, ());
        }
        if hybrid {
            mark(encoder, "sun_shadow.queued");
            // N8k: the exact walk over the queued receivers, 32 lanes to a workgroup (N8m: a
            // small queue spreads each receiver over several, vmap_queue_args).
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("N8k hybrid exact visibility"),
                timestamp_writes: timestamps.map(|t| wgpu::ComputePassTimestampWrites {
                    query_set: t.query_set,
                    beginning_of_pass_write_index: None,
                    end_of_pass_write_index: t.end_of_pass_write_index,
                }),
            });
            pass.set_pipeline(&p.queue_args);
            pass.set_bind_group(0, &*g.queue, &[]);
            pass.dispatch_workgroups(1, 1, 1);
            pass.set_pipeline(p.queued.as_ref().unwrap());
            pass.set_bind_group(0, &*g.queued, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.set_bind_group(2, &*state.horizons.as_ref().unwrap().record_array, &[]);
            pass.set_bind_group(3, self.lighting.bind(), &[]);
            pass.dispatch_workgroups_indirect(&r.queue_dispatch, 0);
        }
        let _ = &state.lookup_layout;
    }

    /// Tests: writes `word` (WGSL `vd_level_word`: the mark's generation over the level) into
    /// every receiver's level.
    #[cfg(test)]
    pub(super) fn test_stale_levels(&self, word: u32) {
        let r = self.view.virtual_shadows.as_ref().unwrap().resources.as_ref().unwrap();
        let [width, height] = r.size;
        let words: Vec<u8> = std::iter::repeat_n(word.to_ne_bytes(), (width * height) as usize).flatten().collect();
        self.queue.write_texture(
            r._level.as_image_copy(),
            &words,
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(4 * width),
                rows_per_image: Some(height),
            },
            r._level.size(),
        );
    }
    /// Tests: the receiver level words after the last frame, whether its page requests held, the
    /// ladder's length and the mark's generation.
    #[cfg(test)]
    pub(super) fn test_levels(&self) -> (Vec<u32>, bool, u32, u32) {
        let state = self.view.virtual_shadows.as_ref().unwrap();
        let r = state.resources.as_ref().unwrap();
        let [width, height] = r.size;
        let row = (4 * width).div_ceil(256) * 256;
        let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("receiver level readback"),
            size: u64::from(row * height),
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let mut encoder = self.device.create_command_encoder(&Default::default());
        encoder.copy_texture_to_buffer(
            r._level.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row),
                    rows_per_image: Some(height),
                },
            },
            r._level.size(),
        );
        self.queue.submit([encoder.finish()]);
        buffer.slice(..).map_async(wgpu::MapMode::Read, |_| {});
        self.device
            .poll(wgpu::PollType::Wait {
                submission_index: None,
                timeout: Some(std::time::Duration::from_secs(20)),
            })
            .unwrap();
        let data = buffer.slice(..).get_mapped_range().unwrap();
        let levels = data
            .chunks(row as usize)
            .flat_map(|line| line[..4 * width as usize].chunks(4))
            .map(|w| u32::from_ne_bytes(w.try_into().unwrap()))
            .collect();
        (levels, state.requests_held, state.levels as u32, r.mark_generation)
    }

    /// Tests: the triangles with walk records.
    #[cfg(test)]
    pub(super) fn test_walk_records(&self) -> Option<u64> {
        let h = self.view.virtual_shadows.as_ref()?.horizons.as_ref()?;
        Some(h.records.iter().map(|&[_, count]| u64::from(count)).sum())
    }

    /// Requests and compaction, then for the stale pages: clear, the per-level caster cut
    /// and cull, and the software and hardware rasters of the top layer, then the peel layer,
    /// then the rasterized pages' max-mips. Without a stale page (camera motion inside the
    /// level windows) the cull dispatches no group and the in-page mips return early.
    fn encode_virtual_pages(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        timestamps: Option<&wgpu::ComputePassTimestampWrites<'_>>,
        mark: &mut dyn FnMut(&mut wgpu::CommandEncoder, &'static str),
    ) {
        let state = self.view.virtual_shadows.as_ref().unwrap();
        let r = state.resources.as_ref().unwrap();
        let g = r.groups.as_ref().unwrap();
        let casters = state.casters.as_ref().unwrap();
        let p = &state.pipelines;
        let slots = state.levels as u64 * u64::from(r.pages * r.pages);
        let [width, height] = r.size;
        let (_, arrays) = self
            .view
            .primary
            .as_ref()
            .unwrap()
            .virtual_geometry()
            .unwrap();
        if !state.requests_held {
            encoder.clear_buffer(&r.requests, 0, Some(slots * 4));
            encoder.clear_buffer(&r.reach, 0, None);
        }
        encoder.clear_buffer(&r.render, 0, Some(slots * 4));
        encoder.clear_buffer(&casters.work, 0, Some(MAX_LEVELS as u64 * ARGS_BYTES));
        encoder.clear_buffer(&r.cull_args, 0, None);
        {
            let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: Some("N8 page requests, cache and caster cull"),
                timestamp_writes: timestamps.map(|t| wgpu::ComputePassTimestampWrites {
                    query_set: t.query_set,
                    beginning_of_pass_write_index: t.beginning_of_pass_write_index,
                    end_of_pass_write_index: None,
                }),
            });
            // N-VSM1: the disk lookup requests its own windows' pages.
            pass.set_pipeline(if state.settings.lookup == VirtualLookup::Disk {
                &p.disk_mark
            } else {
                &p.mark
            });
            pass.set_bind_group(0, &*g.mark, &[]);
            if !state.requests_held {
                pass.dispatch_workgroups(width.div_ceil(8), height.div_ceil(4), 1);
            }
            if r.sparse {
                // Stale and unused pages back to the pool, then each level's requests take
                // pages, coarsest first (the raster budget serves coarse levels first), then
                // the pages flagged this frame are cleared.
                pass.set_pipeline(&p.release);
                pass.set_bind_group(0, &*g.compact, &[]);
                pass.dispatch_workgroups(slots.div_ceil(64) as u32, 1, 1);
                pass.set_pipeline(&p.allocate);
                for level in (0..state.levels).rev() {
                    pass.set_bind_group(3, &*g.pass, &[level as u32 * PASS_STRIDE as u32]);
                    pass.dispatch_workgroups((r.pages * r.pages).div_ceil(64), 1, 1);
                }
                pass.set_pipeline(&p.clear_sparse);
                pass.set_bind_group(0, &*g.raster, &[]);
                pass.dispatch_workgroups_indirect(&r.pool, 0);
            } else {
                pass.set_pipeline(&p.compact);
                pass.set_bind_group(0, &*g.compact, &[]);
                pass.dispatch_workgroups(slots.div_ceil(64) as u32, 1, 1);
                pass.set_pipeline(&p.clear);
                pass.set_bind_group(0, &*g.raster, &[]);
                pass.dispatch_workgroups(slots as u32, 1, 1);
            }
            pass.set_pipeline(&p.cull);
            pass.set_bind_group(0, &*g.cull, &[]);
            pass.set_bind_group(1, arrays, &[]);
            // N8f: no stale page (camera motion inside the windows) dispatches no group.
            pass.dispatch_workgroups_indirect(&r.cull_args, 0);
            pass.set_pipeline(&p.finish);
            pass.dispatch_workgroups(1, 1, 1);
        }
        if state.settings.lookup == VirtualLookup::Disk {
            if r.sparse {
                // The pool's counters ride along with the receiver counters (`REACH_BYTES`).
                encoder.copy_buffer_to_buffer(&r.pool, 16, &r.reach, 16, 32);
            }
            let tag = (state.eye, state.epoch);
            state
                .reach
                .lock()
                .unwrap()
                .record(encoder, &r.reach, 0, tag);
        }
        mark(encoder, "sun_shadow.raster");
        for layer in 0..2 {
            {
                let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                    label: Some("N8c software page raster"),
                    timestamp_writes: None,
                });
                pass.set_pipeline(&p.software[layer]);
                pass.set_bind_group(0, &*g.raster, &[]);
                pass.set_bind_group(1, arrays, &[]);
                pass.set_bind_group(2, &*casters.data, &[]);
                for level in 0..state.levels {
                    pass.set_bind_group(3, &*g.pass, &[level as u32 * PASS_STRIDE as u32]);
                    pass.dispatch_workgroups_indirect(&casters.work, level as u64 * ARGS_BYTES);
                }
            }
            // The covered fraction rasterizes on the multisampled colour attachment (never
            // written), otherwise on the depth one; either only sizes the raster area.
            let multisampled = fraction_samples(&self.device) > 1;
            let color = [Some(wgpu::RenderPassColorAttachment {
                view: &r.area,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations {
                    // Measurement: `RENDERLAB_VSM_FRACTION_LOAD=1` loads instead of clearing.
                    load: if std::env::var_os("RENDERLAB_VSM_FRACTION_LOAD").is_some() {
                        wgpu::LoadOp::Load
                    } else {
                        wgpu::LoadOp::Clear(wgpu::Color::BLACK)
                    },
                    store: wgpu::StoreOp::Discard,
                },
            })];
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("N8c hardware page raster"),
                color_attachments: if multisampled { &color } else { &[] },
                depth_stencil_attachment: (!multisampled).then_some(wgpu::RenderPassDepthStencilAttachment {
                    view: &r.area,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(0.0),
                        store: wgpu::StoreOp::Discard,
                    }),
                    stencil_ops: None,
                }),
                ..Default::default()
            });
            pass.set_pipeline(&p.hardware[layer]);
            pass.set_bind_group(0, &*g.raster, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.set_bind_group(2, &*casters.data, &[]);
            // A window wider than the attachment draws once per area (WGSL `vsm_area_tiles`);
            // each draw's vertices skip the clusters the cull did not mark for its area.
            let tiles = (r.pages / r.pages.min(16)).pow(2) as usize;
            for level in 0..state.levels {
                for tile in 0..tiles {
                    let entry = PASS_TILES + 4 * level + tile;
                    pass.set_bind_group(3, &*g.pass, &[entry as u32 * PASS_STRIDE as u32]);
                    pass.draw_indirect(&casters.work, level as u64 * ARGS_BYTES + 16);
                }
            }
        }
        let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
            label: Some("N8c clipmap max-mips"),
            timestamp_writes: None,
        });
        // The covered fraction, before the mips read the top words: the silhouette texels' samples
        // from ids, folded as they are found; or, multisampled, the count of the raster's samples.
        if matches!(fraction_mode(), 1 | 3) {
            pass.set_bind_group(0, &*g.raster, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.set_bind_group(2, &*casters.data, &[]);
            pass.set_bind_group(3, &*g.pass, &[0]);
            if r.sparse {
                pass.set_pipeline(&p.silhouette[1]);
                pass.dispatch_workgroups_indirect(&r.pool, 0);
            } else {
                pass.set_pipeline(&p.silhouette[0]);
                pass.dispatch_workgroups(slots as u32, 1, 1);
            }
        }
        if fraction_mode() == 2 {
            pass.set_bind_group(0, &*g.raster, &[]);
            if r.sparse {
                pass.set_pipeline(&p.fold[1]);
                pass.dispatch_workgroups_indirect(&r.pool, 0);
            } else {
                pass.set_pipeline(&p.fold[0]);
                pass.dispatch_workgroups(slots as u32, 1, 1);
            }
        }
        // The Disk lookup's outline lines of the pages drawn this frame (edges on only).
        if state.settings.lookup == VirtualLookup::Disk && edges_on() {
            pass.set_bind_group(0, &*g.mip, &[]);
            pass.set_bind_group(1, arrays, &[]);
            pass.set_bind_group(3, &*g.pass, &[0]);
            if r.sparse {
                pass.set_pipeline(&p.outline[1]);
                pass.dispatch_workgroups_indirect(&r.pool, 0);
            } else {
                pass.set_pipeline(&p.outline[0]);
                pass.dispatch_workgroups(slots as u32, 1, 1);
            }
        }
        if r.sparse {
            // In-page mips of the pages rasterized this frame (none when no page was flagged).
            pass.set_pipeline(&p.mip_sparse);
            pass.set_bind_group(0, &*g.mip, &[]);
            pass.set_bind_group(3, &*g.pass, &[0]);
            pass.dispatch_workgroups_indirect(&r.pool, 0);
            return;
        }
        // N8k: the mips' dispatches are zero when no page was flagged (vsm_compact's cull
        // arguments), as camera motion inside the windows changes no top word.
        pass.set_pipeline(&p.mip_dispatch);
        pass.set_bind_group(0, &*g.mip_dispatch, &[]);
        pass.dispatch_workgroups(1, 1, 1);
        pass.set_pipeline(&p.mip);
        pass.set_bind_group(0, &*g.mip, &[]);
        let side = r.pages * PAGE;
        for mip in 1..=side.trailing_zeros() {
            pass.set_bind_group(3, &*g.pass, &[mip * PASS_STRIDE as u32]);
            pass.dispatch_workgroups_indirect(&r.mip_args, u64::from(mip - 1) * 12);
        }
        if state.settings.lookup.map() {
            pass.set_pipeline(&p.minmip);
            pass.set_bind_group(0, &*g.minmip, &[]);
            for mip in 1..=side.trailing_zeros() {
                pass.set_bind_group(3, &*g.pass, &[mip * PASS_STRIDE as u32]);
                pass.dispatch_workgroups_indirect(&r.mip_args, u64::from(mip - 1) * 12);
            }
        }
    }
}

/// The persistent lookup's order pair (count, then place) for `state`'s module and layout.
fn order_pipelines(device: &PipelineDevice, ledger: &Ledger, state: &VirtualState) -> [Owned<wgpu::ComputePipeline>; 2] {
    ["vsm_order_count", "vsm_order_place"].map(|entry| {
        ledger.own(
            device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                label: Some(entry),
                layout: Some(&state.lookup_layout),
                module: &state.module,
                entry_point: Some(entry),
                compilation_options: Default::default(),
                cache: None,
            }),
            ResourceKind::ComputePipeline,
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn virtual_shadow_module_validates_without_ray_queries() {
        for source in [
            shader_source(),
            records_source(),
            map_source(),
            hybrid_source(),
            surface_cache::surface_source(),
            disk_source(),
        ] {
            assert!(!source.contains("ray_query") && !source.contains("acceleration_structure"));
            let module = naga::front::wgsl::parse_str(&source)
                .unwrap_or_else(|e| panic!("{}", e.emit_to_string(&source)));
            naga::valid::Validator::new(
                naga::valid::ValidationFlags::all(),
                naga::valid::Capabilities::all(),
            )
            .validate(&module)
            .unwrap_or_else(|e| panic!("{}", e.emit_to_string(&source)));
        }
        // Verify the shader ABI rather than only duplicating Rust's size arithmetic.
        let module = naga::front::wgsl::parse_str(&shader_source()).unwrap();
        let frame = module
            .types
            .iter()
            .find(|(_, t)| t.name.as_deref() == Some("VsmFrame"))
            .unwrap()
            .1;
        let naga::TypeInner::Struct { members, span } = &frame.inner else {
            panic!("VsmFrame is not a struct")
        };
        assert_eq!(*span as usize, FRAME_BYTES);
        assert_eq!(
            members
                .iter()
                .find(|m| m.name.as_deref() == Some("nsq"))
                .unwrap()
                .offset as u64,
            SAMPLING_OFFSET
        );
        assert_eq!(
            FRAME_BYTES,
            416 + 2 * MAX_RECTS * 16 + 12 * crate::TRACED_DRAWS as usize + ZONES_BYTES
        );
        // P-NSQ: the sampling uvec4 follows N8e's; P-RELIT: TR1's zones are the last member.
        assert_eq!(SAMPLING_OFFSET, (FRAME_BYTES - ZONES_BYTES) as u64 - 16);
        let zones = members.last().unwrap();
        assert_eq!(zones.name.as_deref(), Some("zones"));
        assert_eq!(u64::from(zones.offset), ZONES_OFFSET);
        let source = shader_source();
        let n8e = source.find("    n8e:vec4<u32>,").unwrap();
        let nsq = source.find("    nsq:vec4<u32>,").unwrap();
        assert!(n8e < nsq);
        // Both modules declare the same Tr1Zones.
        let declared = |text: &str| {
            let at = text.find("struct Tr1Zones {").unwrap();
            text[at..at + text[at..].find("};").unwrap()].to_owned()
        };
        assert_eq!(
            declared(&source),
            declared(include_str!("../shaders/primary_rays.wgsl"))
        );
        // The encoder reads the lookup schedule's defaults from the shader.
        assert_eq!(schedule_defaults(&shader_source()), (4096, true));
        assert_eq!(
            schedule_defaults("override VSM_PERSIST:u32=0u;"),
            (0, false)
        );
        assert_eq!(schedule_defaults(""), (0, false));
    }
    #[test]
    fn sun_basis_is_orthonormal_and_settings_validate() {
        for toward in [
            glam::DVec3::new(0.4, 0.8, 0.3),
            glam::DVec3::Y,
            -glam::DVec3::Y,
        ] {
            let [u, v, l] = basis(toward);
            for (a, b) in [(u, v), (v, l), (u, l)] {
                assert!(a.dot(b).abs() < 1e-12);
            }
            assert!((u.cross(v) - l).length() < 1e-12);
        }
        assert!(VirtualShadowSettings::default().validate().is_ok());
        let bad = VirtualShadowSettings {
            pages: 12,
            ..Default::default()
        };
        assert!(bad.validate().is_err());
        for bad in [
            VirtualShadowSettings {
                refresh: 3,
                ..Default::default()
            },
            VirtualShadowSettings {
                directions: 0,
                ..Default::default()
            },
            VirtualShadowSettings {
                sun_hysteresis: 0.1,
                ..Default::default()
            },
        ] {
            assert!(bad.validate().is_err());
        }
    }
    /// Many movers cluster into MAX_RECTS rectangles that still cover each mover, and two
    /// groups far apart stay apart rather than becoming one rectangle over the map.
    #[test]
    fn many_movers_cluster_into_covering_rectangles() {
        use glam::DVec2;
        let mut rects = vec![];
        for i in 0..2 * MAX_RECTS as i32 {
            let at = DVec2::new(if i % 2 == 0 { 0.0 } else { 500.0 }, f64::from(i / 2));
            rects.push([at, at + DVec2::splat(0.5)]);
        }
        let original = rects.clone();
        let mut screens = rects.clone();
        let mut tops = vec![0.0; rects.len()];
        cluster_rects(&mut rects, &mut screens, &mut tops, MAX_RECTS);
        assert_eq!((rects.len(), screens.len()), (MAX_RECTS, MAX_RECTS));
        for [a, b] in &original {
            assert!(rects.iter().any(|[c, d]| c.cmple(*a).all() && d.cmpge(*b).all()));
        }
        assert!(rects.iter().all(|[c, d]| d.x - c.x < 100.0));
    }
    /// N-VSM1: the disk lookup's samples are a rook pattern inside the disk, at the marginal's
    /// quantiles, and the uploaded masks select by y rank.
    #[test]
    fn disk_pattern_is_a_rook_pattern_in_the_disk() {
        let mut ranks = DISK_Y_RANK;
        ranks.sort_unstable();
        assert!(ranks.iter().enumerate().all(|(k, &r)| usize::from(r) == k));
        let bytes = disk_pattern();
        assert_eq!(bytes.len() as u64, DISK_FRAME_BYTES - DISK_HEAD_BYTES);
        let word = |i: usize| u32::from_ne_bytes(bytes[4 * i..4 * i + 4].try_into().unwrap());
        let mask = |k: usize| u64::from(word(2 * k)) | u64::from(word(2 * k + 1)) << 32;
        assert_eq!(mask(0), u64::MAX);
        assert_eq!(mask(64), 0);
        for k in 0..64 {
            // Each rank removes exactly its own sample.
            let gone = mask(k) & !mask(k + 1);
            assert_eq!(gone.count_ones(), 1);
            assert_eq!(usize::from(DISK_Y_RANK[gone.trailing_zeros() as usize]), k);
        }
        let float = |i: usize| f32::from_ne_bytes(bytes[4 * i..4 * i + 4].try_into().unwrap());
        let mut last = -1.0;
        for s in 0..64 {
            let (x, y) = (float(132 + 2 * s), float(133 + 2 * s));
            assert!(x > last && x * x + y * y <= 1.0);
            last = x;
        }
        // The marginal's share at a quantile is the quantile's rank.
        let share = |g: f64| 0.5 + (g * (1.0 - g * g).sqrt() + g.asin()) / std::f64::consts::PI;
        assert!((share(disk_quantile(0.3)) - 0.3).abs() < 1e-12);
    }
    /// N8e: every tile of a refresh block is looked up exactly once per `refresh` frames, so
    /// no kept count is older than `refresh - 1` frames.
    #[test]
    fn rolling_refresh_visits_every_tile_once_per_cycle() {
        for refresh in [1, 2, 4, 8, 16] {
            let [a, b] = refresh_block(refresh);
            assert_eq!(a * b, refresh);
            for start in [1, 5] {
                let mut seen: Vec<[u32; 2]> = (start..start + refresh)
                    .map(|f| refresh_tile(refresh, f))
                    .collect();
                assert!(seen.iter().all(|&[x, y]| x < a && y < b));
                seen.sort_unstable();
                seen.dedup();
                assert_eq!(seen.len() as u32, refresh);
            }
        }
    }
}

/// The bench's reload of the virtual sun shadows (src/bench, feature `bench`, docs/bench.md).
/// The composed modules are checked with naga first: `VirtualState::new`'s threads push no error
/// scope, so a module that fails would fault the renderer instead of returning. Then a new state
/// is built under prepare's compile slots and only its pipelines move into the view's state, which
/// keeps its pages, buffers and bind groups (replacing the whole state left frames rebuilding
/// their dependents: the city fixture's rounds went from 0.65 s to 7.8 s).
#[cfg(feature = "bench")]
impl Renderer {
    pub(super) fn bench_reload_vsm(&mut self) -> Result<(), Error> {
        if self.view.virtual_shadows.is_none() {
            return Ok(());
        }
        for source in [shader_source(), records_source(), hybrid_source(), map_source(), disk_source()] {
            let module = naga::front::wgsl::parse_str(&source).map_err(|e| Error::Shader(e.emit_to_string(&source)))?;
            naga::valid::Validator::new(naga::valid::ValidationFlags::all(), naga::valid::Capabilities::all())
                .validate(&module)
                .map_err(|e| Error::Shader(e.emit_to_string(&source)))?;
        }
        let slots = crate::pipeline_compilation::prepare_compile_slots();
        let primary = self.view.primary.as_ref().unwrap();
        let fresh = crate::pipeline_compilation::with_compile_slots(slots, || {
            VirtualState::new(&self.device, &self.ledger, primary.array_layout(), &self.lighting.bindings)
        });
        let state = self.view.virtual_shadows.as_mut().unwrap();
        let had_order = state.pipelines.order.is_some();
        state.pipelines = fresh.pipelines;
        if had_order {
            state.pipelines.order = Some(order_pipelines(&self.device, &self.ledger, state));
        }
        Ok(())
    }
}
