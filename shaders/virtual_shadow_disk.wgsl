// N-VSM1 (docs/n-vsm1.md): `VirtualLookup::Disk`, the sun disk's visible share from the cached
// clipmap alone, with no rays, walks or per-frame sample budget. It shares virtual_shadow.wgsl's
// clipmap (top and peel layers of (triangle id, height) words, max-mips, page cache and raster)
// and replaces the page requests (vd_mark) and the lookup (vd_lookup).
//
// Method: occluder back-projection onto the light. The disk is 64 fixed sample directions, one
// bit each (the rook pattern of tools/n-vsm1/pattern.py). Every map texel near the receiver is a
// column of solid between its top surface and its underside: the peel layer when that belongs
// to the same placement (a closed mesh), otherwise the lowest neighbouring top of the same
// placement (a sheet: a sloped surface stays closed between texels, a floating card stays
// thin, and an occluder far up the light is not taken for a wall beside the receiver). A column
// part at height t above the receiver, at light-space offset q, hides the directions q/t, a
// rectangle for a square texel; a part from t0 to t1 hides the rectangles between, taken as
// their bounding rectangle. The blocked directions of all columns are OR-ed, so overlapping
// occluders never count twice and the count is exact for the 64 samples: a still frame, a
// moving frame and the first frame after a cut cost the same and carry no sampling noise.
//
// Levels: a column part at height t reaches directions inside the disk only from offsets
// within slope * t, so level L (texel s_L) serves the heights whose reach is VD_R/2 to VD_R of
// its texels (its "band"), over at most a (2 VD_R + 1)^2 window; the next level serves the
// band above over the same texel count. The receiver's level starts at the bias height. Above
// the coarsest level's band its max-mips continue the ladder (VD_MIPS of them): cells twice
// as large per band, each a slab a few cells thick under its highest centre.
//
// Near field: a surface closer to the receiver's tangent plane than VD_BIAS texels is not
// taken from the map (its heights are a texel apart, and LOD receivers lie off the source
// surface). Nothing else answers there. N-VSM1 read the visible surface along the sun's screen
// direction for it; N-VSM2 removed that: a pixel next to the receiver is far wider than the
// disk, so every rule tried either turned lit relief black (S3's flips) or added nothing
// (docs/n-vsm1.md, "The near field").
// virtual_shadow_gpu.rs prepends VD_R and owns every layout below; the
// shared structures and helpers are copies of virtual_shadow.wgsl's and must keep its layouts.

const VSM_PAGE:u32=128u;
const VSM_NONE:u32=0xffffffffu;
const VSM_MAX_LEVELS:u32=8u;
const VSM_MAX_RECTS:u32=48u;
// primary_rays.wgsl PRIMARY_TILE.
const VSM_TRACE_TILE=vec2<u32>(8u,4u);
struct VsmLevel {origin:vec4<f32>,info:vec4<u32>};
// virtual_shadow.wgsl's VsmFrame, field for field, up to the members read here.
struct VsmFrame {
    u:vec4<f32>,v:vec4<f32>,l:vec4<f32>,eye:vec4<f32>,depth:vec4<f32>,params:vec4<f32>,
    counts:vec4<u32>,misc:vec4<u32>,
    levels:array<VsmLevel,VSM_MAX_LEVELS>,
    // This frame's moved casters' light-space rectangles (old and new bounds; counts.w of them).
    rects:array<vec4<f32>,VSM_MAX_RECTS>,
};
@group(0) @binding(0) var<uniform> vsm:VsmFrame;
// clip, previous: this and the previous frame's world-to-clip matrices (the receivers' own,
// jitter included).
// reuse (virtual_shadow_gpu.rs `reuse_on`): x 2 when nothing that sets an answer changed since
// the last frame, 1 when only the camera and the moving casters did, 0 no reuse; y the mark
// generation (vd_level_word); z the history half this frame writes.
// tops: per moved rectangle (vsm.rects), its casters' highest light-space height (4 a vec4).
// size: the image size in pixels (xy); z: TR1's frame number plus one on reconstructed frames
// (the receiver jitter's sequence index), 0 otherwise; w: TR1's frames of history.
// above: per k in 0..=64 (two a vec4), the mask of the samples whose y rank is at least k.
// samples: the 64 sample positions in the unit disk (two a vec4), bit s first.
struct VdFrame {
    clip:mat4x4<f32>,previous:mat4x4<f32>,reuse:vec4<u32>,
    tops:array<vec4<f32>,VSM_MAX_RECTS/4u>,
    size:vec4<f32>,above:array<vec4<u32>,33>,samples:array<vec4<f32>,32>,
};
@group(0) @binding(50) var<uniform> vd:VdFrame;

// The dense layers' row pitch in texels: the window's side plus VSM_PITCH_PAD, so rows are not a power
// of two apart (virtual_shadow_gpu.rs `pitch_pad`). A 16 KiB row stride let the lookup's vertical
// neighbours fall into the same memory channels and cache sets, which in some placements of the
// layers made Glint's cannon and flight views 4x dearer.
const VSM_PITCH_PAD:u32=32u;
fn vsm_pitch()->u32 {return vsm.counts.y*VSM_PAGE+VSM_PITCH_PAD;}
fn vsm_light(world:vec3<f32>)->vec3<f32> {
    let rel=world-vsm.eye.xyz;
    return vec3<f32>(dot(rel,vsm.u.xyz),dot(rel,vsm.v.xyz),dot(world,vsm.l.xyz));
}
fn vsm_texel(level:u32)->f32 {return vsm.levels[level].origin.z;}
fn vsm_extent(level:u32)->f32 {return f32(vsm.counts.y*VSM_PAGE)*vsm_texel(level);}
fn vsm_word(cell:vec2<i32>,level:u32)->u32 {
    let side=vsm.counts.y*VSM_PAGE;
    return (level*side+u32(cell.y))*vsm_pitch()+u32(cell.x);
}
// virtual_shadow.wgsl's sparse layout (vsm_sparse, vsm_vpage, vsm_section, vsm_page_mip).
fn vsm_sparse()->bool {return (vsm.misc.w&0x200u)!=0u;}
fn vsm_vpage(level:u32,page:vec2<u32>)->u32 {
    let n=vsm.counts.y;let o=vsm.levels[level].info.zw;
    return (level*n+((page.y+o.y)&(n-1u)))*n+((page.x+o.x)&(n-1u));
}
fn vsm_section(k:u32)->u32 {return k*VSM_MAX_LEVELS*vsm.counts.y*vsm.counts.y;}
const VSM_PAGE_MIPS:u32=5461u;
fn vsm_page_mip(slot:u32,mip:u32,local:vec2<u32>)->u32 {
    let s=VSM_PAGE>>mip;
    return slot*VSM_PAGE_MIPS+(VSM_PAGE*VSM_PAGE-4u*s*s)/3u+local.y*s+local.x;
}
// The page state (sparse: section 2 maps table entries to physical pages).
@group(0) @binding(55) var<storage,read> vsm_pages:array<u32>;
// The physical page of window-relative page `page` of `level` (VSM_NONE: not resident).
fn vsm_resident(level:u32,page:vec2<u32>)->u32 {return vsm_pages[vsm_section(2u)+vsm_vpage(level,page)];}
// The physical pages of the 2x2 pages from vd_pa at level vd_pl, resolved once per level
// window by vd_map (vd_cache_pages), so the window's texel reads skip the dependent page-table
// load (-0.57 ms on Outpost without ray hardware); other reads look the table up.
var<private> vd_pl:u32;
var<private> vd_pa:vec2<u32>;
var<private> vd_ps:vec4<u32>;
var<private> vd_single_page:bool;
var<private> vd_single_base:u32;
var<private> vd_all_missing:bool;
var<private> vd_any_missing:bool;
fn vd_cache_pages(level:u32,a:vec2<i32>,b:vec2<i32>) {
    let n=vsm.counts.y;let pa=vec2<u32>(a)/VSM_PAGE;let pb=vec2<u32>(b)/VSM_PAGE;
    vd_pl=level;vd_pa=pa;
    // Only the pages the window spans (a 7-texel window rarely crosses a page edge); the others
    // stay VD_UNREAD, which vd_slot looks up in the table.
    let x1=pb.x>pa.x && pa.x+1u<n;let y1=pb.y>pa.y && pa.y+1u<n;
    var e=vec4<u32>(vsm_resident(level,pa),VD_UNREAD,VD_UNREAD,VD_UNREAD);
    if x1 {e.y=vsm_resident(level,pa+vec2<u32>(1u,0u));}
    if y1 {e.z=vsm_resident(level,pa+vec2<u32>(0u,1u));}
    if x1 && y1 {e.w=vsm_resident(level,pa+vec2<u32>(1u,1u));}
    vd_ps=e;
    let single=pa.x==pb.x && pa.y==pb.y;
    vd_single_page=single && e.x!=VSM_NONE;
    vd_single_base=e.x<<14u;
    vd_all_missing=single && e.x==VSM_NONE;
    vd_any_missing=e.x==VSM_NONE || (x1 && e.y==VSM_NONE) || (y1 && e.z==VSM_NONE) || (x1 && y1 && e.w==VSM_NONE);
}
// Whether every page spanned by window texels a..b (inclusive, inside [0, side)) is resident.
fn vd_window_resident(level:u32,a:vec2<i32>,b:vec2<i32>)->bool {
    let pa=vec2<u32>(a)/VSM_PAGE;let pb=vec2<u32>(b)/VSM_PAGE;
    if vsm_resident(level,pa)==VSM_NONE {return false;}
    if pb.x>pa.x && vsm_resident(level,pa+vec2<u32>(1u,0u))==VSM_NONE {return false;}
    if pb.y>pa.y && vsm_resident(level,pa+vec2<u32>(0u,1u))==VSM_NONE {return false;}
    if pb.x>pa.x && pb.y>pa.y && vsm_resident(level,pa+vec2<u32>(1u,1u))==VSM_NONE {return false;}
    return true;
}
const VD_UNREAD:u32=0xfffffffeu;
// The word of texel `cell` (inside the window) of `level`: VSM_NONE where its page is missing
// (sparse only), which reads as an empty texel.
fn vsm_index(cell:vec2<i32>,level:u32)->u32 {
    if !vsm_sparse() {return vsm_word(cell,level);}
    if vd_single_page && level==vd_pl {
        return vd_single_base|((u32(cell.y)&127u)<<7u)|(u32(cell.x)&127u);
    }
    let c=vec2<u32>(cell);
    let slot=vd_slot(level,c/VSM_PAGE);
    if slot==VSM_NONE {return VSM_NONE;}
    return (slot<<14u)|((c.y&127u)<<7u)|(c.x&127u);
}
// The normalized top height of mip `mip` (1..7) over the cell holding texel `cell`; a missing
// page is the highest (conservative).
// The physical page of window-relative `page` of `level`: from vd_cache_pages' 2x2 when it
// holds it, else from the table.
fn vd_slot(level:u32,page:vec2<u32>)->u32 {
    let d=page-vd_pa;
    if level==vd_pl && all(d<vec2<u32>(2u)) {
        let e=select(select(vd_ps.x,vd_ps.y,d.x==1u),select(vd_ps.z,vd_ps.w,d.x==1u),d.y==1u);
        if e!=VD_UNREAD {return e;}
    }
    return vsm_resident(level,page);
}
fn vsm_mip_at(level:u32,mip:u32,cell:vec2<u32>)->f32 {
    let slot=vd_slot(level,cell/VSM_PAGE);
    if slot==VSM_NONE {return 1.0;}
    return vsm_mips[vsm_page_mip(slot,mip,(cell%VSM_PAGE)>>vec2<u32>(mip))];
}
// The widened disk slope the pages are requested for (disk plus sun hysteresis).
fn vd_slope()->f32 {return max(vsm.params.z,1e-4);}
// Max-mip bands above the coarsest level's: their windows reach VD_R << VD_MIPS of its texels,
// within the page around the receiver's.
const VD_MIPS:u32=5u;

// Level dither: with TR1 jittering (vd.size.z > 0), a receiver within VD_BAND of a level change
// takes the coarser level with a probability rising across the band, per pixel and frame, and
// TR1 averages the two levels where the 2x step was a line. The band is that fraction of an
// octave below a footprint boundary, and that fraction of the half window inside a window edge.
// Changes from level i to i + 1 for i below VD_BAND_FROM keep the plain choice; 0 turns it off.
// Off by default (rl1, 2026-11-13): the far-tail seam is the occluder height-band step in
// vd_map, not a receiver level change, so this left it unchanged while adding short dashed
// edges where a band crossed a shadow edge. Screens: RENDERLAB_VD=VD_BAND=0.125.
override VD_BAND:f32=0.0;
override VD_BAND_FROM:u32=0u;

// ---- Page requests ----
@group(0) @binding(1) var<storage,read_write> vsm_requests:array<u32>;
@group(0) @binding(7) var vsm_hit:texture_2d<u32>;
@group(0) @binding(8) var vsm_tiles:texture_2d<u32>;
@group(0) @binding(9) var vsm_world:texture_2d<f32>;
@group(0) @binding(14) var vsm_level_out:texture_storage_2d<r32uint,write>;
// The receivers the mark pass saw (virtual_shadow_gpu.rs reads it back a frame or two late):
// 0, the nearest one's distance from the eye as !bits (0: none); 1, their count; 2, those no
// level's window holds (shaded without the map); 3, the nearest of those as !bits.
@group(0) @binding(52) var<storage,read_write> vsm_reach:array<atomic<u32>,4>;
var<workgroup> vd_reach:array<atomic<u32>,4>;
// The ladder's index for absolute level k: the coarsest level not coarser than k (0 when every
// level is). The ladder is consecutive except far out, where a span of more than
// VSM_MAX_LEVELS octaves skips some (info.y holds each level's absolute level).
fn vd_first(k:f32)->u32 {
    var first=0u;
    for(var i=1u;i<vsm.counts.x;i+=1u) {
        if f32(bitcast<i32>(vsm.levels[i].info.y))<=k {first=i;}
    }
    return first;
}
// Whether the change from level i to the next may dither.
fn vd_dithers(i:u32)->bool {return i>=VD_BAND_FROM && i+1u<vsm.counts.x;}
// The finest level at about params.w texels per pixel whose window holds the receiver's
// lookup window; coarser levels are the fallback near window edges. `jitter` in [0, 1) moves
// the receivers in a level change's band to the coarser side (0: the plain choice).
fn vd_select(world:vec3<f32>,jitter:f32)->u32 {
    let p=vsm_light(world);
    let footprint=length(world-vsm.eye.xyz)*vsm.eye.w;
    let x=log2(max(footprint,1e-9)/vsm.params.y)-vsm.params.w;
    var first=vd_first(floor(x));
    if vd_dithers(first) {first=vd_first(floor(x+VD_BAND*jitter));}
    let half=0.5*f32(vsm.counts.y*VSM_PAGE);
    for(var i=first;i<vsm.counts.x;i+=1u) {
        var r=(f32(VD_R)+2.0)*vsm_texel(i);
        if vd_dithers(i) {r+=VD_BAND*jitter*half*vsm_texel(i);}
        let lo=vsm.levels[i].origin.xy;let hi=lo+vec2<f32>(vsm_extent(i));
        if all(p.xy-vec2<f32>(r)>=lo) && all(p.xy+vec2<f32>(r)<hi) {return i;}
    }
    return VSM_NONE;
}
// The level dither's jitter in [0, 1): interleaved gradient noise, stepped by the golden ratio
// each TR1 frame. 0 without TR1 (vd.size.z == 0) or with VD_BAND == 0.
fn vd_band_jitter(id:vec2<u32>)->f32 {
    if VD_BAND<=0.0 || vd.size.z<=0.0 {return 0.0;}
    let ign=fract(52.9829189*fract(dot(vec2<f32>(id),vec2<f32>(0.06711056,0.00583715))));
    return fract(ign+0.61803398875*vd.size.z);
}
// Each receiver requests, from its level up, the pages its lookup window can touch: the reach
// of the highest caster or VD_R texels, whichever is smaller, plus two texels. It stops at the
// level whose band holds the highest caster. The coarsest level also serves the max-mip bands:
// whole cells of the mip whose band holds the highest caster. A dithered receiver requests
// from its plain level, so both sides of its band stay cached.
@compute @workgroup_size(8,4) fn vd_mark(@builtin(global_invocation_id) id:vec3<u32>,@builtin(workgroup_id) group:vec3<u32>,@builtin(local_invocation_index) li:u32) {
    let size=textureDimensions(vsm_world);
    // A workgroup is one trace tile; an uncovered one never had hit records written.
    if textureLoad(vsm_tiles,group.xy,0).x==0u {return;}
    let inside=all(id.xy<size);
    var level=VSM_NONE;
    if inside && textureLoad(vsm_hit,vec2<i32>(id.xy),0).x!=0u {
        let world=textureLoad(vsm_world,vec2<i32>(id.xy),0).xyz;
        let plain=vd_select(world,0.0);
        level=vd_select(world,vd_band_jitter(id.xy));
        let distance=~bitcast<u32>(length(world-vsm.eye.xyz));
        atomicMax(&vd_reach[0],distance);
        atomicAdd(&vd_reach[1],1u);
        if level==VSM_NONE {atomicAdd(&vd_reach[2],1u);atomicMax(&vd_reach[3],distance);}
        if plain!=VSM_NONE {
            let p=vsm_light(world);
            let pages=vsm.counts.y;
            let reach=vd_slope()*max(vsm.depth.w-p.z,0.0);
            // The lookup's height-band dither may take a band's top from the next coarser level.
            let keep=1.0-select(0.0,VD_HBAND,vd_hband_on());
            for(var l=plain;l<vsm.counts.x;l+=1u) {
                let texel=vsm_texel(l);
                var r=min(reach,f32(VD_R)*texel)+2.0*texel;
                if l+1u==vsm.counts.x {
                    var cell=texel;
                    for(var m=0u;m<VD_MIPS && f32(VD_R)*cell*keep<reach;m+=1u) {cell*=2.0;}
                    r=max(r,(f32(VD_R)+1.0)*cell);
                }
                let page=f32(VSM_PAGE)*texel;
                let lo=vsm.levels[l].origin.xy;
                let a=vec2<u32>(clamp(floor((p.xy-vec2<f32>(r)-lo)/page),vec2<f32>(0.0),vec2<f32>(f32(pages-1u))));
                let b=vec2<u32>(clamp(floor((p.xy+vec2<f32>(r)-lo)/page),vec2<f32>(0.0),vec2<f32>(f32(pages-1u))));
                for(var y=a.y;y<=b.y;y+=1u) {
                    for(var x=a.x;x<=b.x;x+=1u) {
                        // Benign race: every writer stores the same value.
                        vsm_requests[vsm_vpage(l,vec2<u32>(x,y))]=1u;
                    }
                }
                if l>=level && f32(VD_R)*texel*keep>=reach {break;}
            }
        }
    }
    // The lookup reads this level: one rounding of vd_select for both passes.
    if inside {textureStore(vsm_level_out,vec2<i32>(id.xy),vec4<u32>(vd_level_word(level)));}
    workgroupBarrier();
    if li==0u {
        let nearest=atomicLoad(&vd_reach[0]);
        if nearest!=0u {atomicMax(&vsm_reach[0],nearest);}
        let seen=atomicLoad(&vd_reach[1]);
        if seen!=0u {atomicAdd(&vsm_reach[1],seen);}
        let none=atomicLoad(&vd_reach[2]);
        if none!=0u {atomicAdd(&vsm_reach[2],none);atomicMax(&vsm_reach[3],atomicLoad(&vd_reach[3]));}
    }
}
// A receiver's level as the mark stores it: the mark's generation (vd.reuse.y, one more on every
// frame whose page requests do not hold) over the level, 255 for none. While the requests hold
// the mark does not run, so a trace tile it did not cover at the last one (sky the jitter now
// covers, or a view cut to under a shorter ladder) holds another generation's word; the lookup
// chooses those levels itself (vd_level_at).
fn vd_level_word(level:u32)->u32 {return (vd.reuse.y<<8u)|min(level,255u);}
fn vd_level_at(word:u32,world:vec3<f32>,id:vec2<u32>)->u32 {
    if (word>>8u)!=(vd.reuse.y&0xffffffu) {return vd_select(world,vd_band_jitter(id));}
    return select(word&255u,VSM_NONE,(word&255u)==255u);
}

// ---- Lookup ----
@group(0) @binding(10) var vsm_normal:texture_2d<f32>;
@group(0) @binding(15) var vsm_output:texture_storage_2d<r32uint,write>;
// The 64-bit maps as (id, normalized height bits) words; empty texels are zero.
@group(0) @binding(16) var<storage,read> vsm_top_words:array<vec2<u32>>;
@group(0) @binding(18) var vsm_level_in:texture_2d<u32>;
@group(0) @binding(19) var<storage,read> vsm_peel_words:array<vec2<u32>>;
@group(0) @binding(35) var<storage,read> vsm_mips:array<f32>;
struct LightingUniform {eye:vec3<f32>,count:u32,environment:vec3<f32>,exposure:f32,map:vec4<f32>};
struct Light {position_range:vec4<f32>,travel_outer:vec4<f32>,rgb_inner:vec4<f32>,kind:vec4<u32>, source:vec4<f32>};
struct ShadowView {world_to_clip:mat4x4<f32>,coverage_bias:vec4<f32>,camera_depth:vec4<f32>,texel:vec4<f32>};
@group(3) @binding(0) var<uniform> lighting:LightingUniform;
@group(3) @binding(1) var<storage,read> lights:array<Light>;
@group(3) @binding(5) var<storage,read> shadow_views:array<ShadowView>;

// Screen constants (variant screens set them; the defaults are the shipped lookup).
// A map surface blocks only when it is this many texels of the receiver's level above the
// receiver's tangent plane (measured along the normal).
override VD_BIAS:f32=1.0;
// The peel layer bounds a column from below where it is the top's own placement.
override VD_PEEL:bool=true;
// The least thickness of a column, in texels of its level (see vd_map). The peel layer skips the
// surfaces this close under the top (virtual_shadow.wgsl VSM_PEEL_GAP, kept equal).
override VD_THICK:f32=4.0;
// On reconstructed frames each receiver reads the map from a point of its tangent plane up to
// this many texels of its level away (per axis, a new point every frame), so TR1 integrates a
// texel-wide box over the map: where a texel spans several pixels, a hard shadow edge becomes a
// ramp one texel wide instead of a staircase. 0: off, as with the covered fraction
// (virtual_shadow_gpu.rs `fraction_on`), which draws that ramp from the map itself.
override VD_JITTER:f32=0.5;
// A texel's peel surface of another placement is a second occluder under the top one (two
// sheets, or a sheet over a solid); false: only the top surface's column.
override VD_PEEL2:bool=true;
// The bands above the coarsest level read one of its texels per max-mip cell (the cell is that
// texel, as a coarser level rasterized at its centres would hold); false: the cell is its
// highest texel, which widens every occluder by up to a cell.
override VD_MIP_POINT:bool=true;
// Height-band dither: each level's band (and each max-mip band above the coarsest level) hands
// its top VD_HBAND fraction to the next coarser one with a probability rising across it, per
// pixel and TR1 frame, so TR1 averages the two texel sizes where an occluder's height above the
// receiver crosses a band: the 2x step that slid along long far shadows. Only while TR1
// jitters (vd.size.z > 0) and has VD_HBAND_AFTER frames of history (vd.size.w): a cut's first
// frames keep the plain bands, since the dither shows as stipple until TR1 averages it. 0: off.
// Off by default for now (2026-11-14): on Glint's flight view the dither widens a dotted line of
// light (empty map texels along a caster's shared triangle edge) into beads. Screens and the
// later flip: RENDERLAB_VD=VD_HBAND=0.25.
override VD_HBAND:f32=0.0;
override VD_HBAND_AFTER:f32=2.0;
fn vd_hband_on()->bool {return VD_HBAND>0.0 && vd.size.z>0.0 && vd.size.w>=VD_HBAND_AFTER;}
// Screens: 1 writes lit before any work (dispatch and page work only), 2 after the receiver's
// setup, 3 skips the map windows.
override VD_SKIP:u32=0u;

// The top of level `level`'s band: the height whose reach is VD_R of its texels. The reach is
// the receiver's own (vd_px.slope: this frame's disk, not the widened one), so a band's texel
// stays a third to a sixth of the penumbra it resolves however small the sun is.
fn vd_band(level:u32)->f32 {return f32(VD_R)*vsm_texel(level)/vd_px.slope;}
fn vsm_height(word:vec2<u32>)->f32 {return fma(bitcast<f32>(word.y),vsm.depth.z,vsm.depth.x);}
// virtual_shadow.wgsl's max-mip layout.
fn vsm_mip_base(level:u32,mip:u32)->u32 {
    let side=vsm.counts.y*VSM_PAGE;
    let s=side>>(mip-1u);
    return level*((side*side-1u)/3u)+(side*side-s*s)/3u;
}
// The highest top-layer centre in cells a..b (inclusive, at most 16 apart) of `level`, in
// metres; over a little more than those cells, as the max-mip cells holding them.
fn vd_mip_max(level:u32,a:vec2<i32>,b:vec2<i32>)->f32 {
    let side=vsm.counts.y*VSM_PAGE;
    let span=u32(max(b.x-a.x,b.y-a.y))+1u;
    let mip=max(32u-countLeadingZeros(span-1u),1u);
    if vsm_sparse() {
        var h=0.0;
        if mip<=7u {
            // The four cells holding the corners (cells of mip <= 7 lie inside one page).
            let ua=vec2<u32>(a);let ub=vec2<u32>(b);
            if vd_single_page && level==vd_pl {
                let s=VSM_PAGE>>mip;
                let base=(vd_single_base>>14u)*VSM_PAGE_MIPS+(VSM_PAGE*VSM_PAGE-4u*s*s)/3u;
                let la=(ua&vec2<u32>(127u))>>vec2<u32>(mip);
                let lb=(ub&vec2<u32>(127u))>>vec2<u32>(mip);
                h=max(max(vsm_mips[base+la.y*s+la.x],vsm_mips[base+la.y*s+lb.x]),max(vsm_mips[base+lb.y*s+la.x],vsm_mips[base+lb.y*s+lb.x]));
            } else {
                h=max(max(vsm_mip_at(level,mip,ua),vsm_mip_at(level,mip,vec2<u32>(ub.x,ua.y))),max(vsm_mip_at(level,mip,vec2<u32>(ua.x,ub.y)),vsm_mip_at(level,mip,ub)));
            }
        } else {
            // Above page size: the page maxima (after the pool's mips) of the pages spanned.
            let pa=vec2<u32>(a)/VSM_PAGE;let pb=min(vec2<u32>(b)/VSM_PAGE,pa+vec2<u32>(3u));
            let after=arrayLength(&vsm_mips)-VSM_MAX_LEVELS*vsm.counts.y*vsm.counts.y;
            for(var y=pa.y;y<=pb.y;y+=1u) {
                for(var x=pa.x;x<=pb.x;x+=1u) {
                    let p=vec2<u32>(x,y);
                    if vsm_resident(level,p)==VSM_NONE {h=1.0;} else {h=max(h,vsm_mips[after+vsm_vpage(level,p)]);}
                }
            }
        }
        return fma(h,vsm.depth.z,vsm.depth.x);
    }
    let ia=vec2<u32>(a)>>vec2<u32>(mip);let ib=vec2<u32>(b)>>vec2<u32>(mip);
    let s=side>>mip;let base=vsm_mip_base(level,mip);
    let h=max(max(vsm_mips[base+ia.y*s+ia.x],vsm_mips[base+ia.y*s+ib.x]),max(vsm_mips[base+ib.y*s+ia.x],vsm_mips[base+ib.y*s+ib.x]));
    return fma(h,vsm.depth.z,vsm.depth.x);
}

// ---- The disk as a 64-bit mask ----
// 64 sample directions in the unit disk (g: disk radii from its centre), bit s in x for s < 32
// and in y above. The samples are a rook pattern: sample s has the s-th smallest g.x, and its
// g.y rank is a permutation (vd.above). Both coordinates sit at the 64 quantiles of the disk's
// marginal distribution, so the samples on one side of an axis-aligned line are a rank, and an
// axis-aligned occluder edge crossing the disk passes one sample at a time.
// The share of the disk's area with a coordinate below g: exact (x*sqrt(1-x^2)+asin(x))/pi + 0.5
// rewritten via (1-|x|)^(3/2) * P(1-|x|), max error 1.7e-6 (< 0.00011 of a 64-sample bin, 0/200k bin flips).
fn vd_share(g:f32)->f32 {
    let x=clamp(g,-1.0,1.0);
    let t=1.0-abs(x);
    let q=fma(fma(fma(fma(-0.000988685,t,-0.000922507),t,-0.008306107),t,-0.089990333),t,0.600209375);
    let tail=t*sqrt(t)*q;
    return select(tail,1.0-tail,x>=0.0);
}
// Bits k..63.
fn vd_from(k:u32)->vec2<u32> {
    if k>=64u {return vec2<u32>(0u);}
    if k>=32u {return vec2<u32>(0u,0xffffffffu<<(k-32u));}
    return vec2<u32>(0xffffffffu<<k,0xffffffffu);
}
// The samples whose y rank is at least k.
fn vd_above_rank(k:u32)->vec2<u32> {
    let e=vd.above[k>>1u];
    return select(e.xy,e.zw,(k&1u)!=0u);
}
// The samples inside the rectangle g0..g1.
fn vd_rect(g0:vec2<f32>,g1:vec2<f32>)->vec2<u32> {
    if any(g1<=vec2<f32>(-1.0)) || any(g0>=vec2<f32>(1.0)) || any(g1<g0) {return vec2<u32>(0u);}
    // Sample r sits at quantile (r + 0.5) / 64: those below g0, and those up to g1.
    let first=vec2<u32>(clamp(ceil(64.0*vec2<f32>(vd_share(g0.x),vd_share(g0.y))-vec2<f32>(0.5)),vec2<f32>(0.0),vec2<f32>(64.0)));
    let end=vec2<u32>(clamp(floor(64.0*vec2<f32>(vd_share(g1.x),vd_share(g1.y))+vec2<f32>(0.5)),vec2<f32>(0.0),vec2<f32>(64.0)));
    if any(end<=first) {return vec2<u32>(0u);}
    return vd_from(first.x)&~vd_from(end.x)&vd_above_rank(first.y)&~vd_above_rank(end.y);
}

fn vd_hash(input:u32)->u32 {
    var x=input;x=(x^(x>>16u))*0x7feb352du;x=(x^(x>>15u))*0x846ca68bu;return x^(x>>16u);
}
// Per-pixel state, set once by vd_prepare.
struct VdPixel {
    valid:bool,thin:bool,level:u32,
    // A coarser level stands in while the receiver's page arrives (vd_prepare).
    stand_in:bool,
    // The receiver's world point and its ray origin.
    world:vec3<f32>,origin:vec3<f32>,
    // Light space: the origin, the receiver's point, and the unit normal of the viewed side.
    p:vec3<f32>,point:vec3<f32>,normal:vec3<f32>,
    // The disk in direction space (light xy per unit of height): its centre and radius, and
    // the largest slope of its directions from the map's axis.
    centre:vec2<f32>,radius:f32,slope:f32,
    // Each band's top as a fraction of its plain top (VD_HBAND's dither; 1: plain).
    band:f32,
    // The receiver jitter's offset this frame in [-1, 1) per axis (0 without it).
    jitter:vec2<f32>,
};
var<private> vd_px:VdPixel;
// The blocked directions so far.
var<private> vd_mask:vec2<u32>;
// An edge pixel walks every column: the triangles replace some of those that filled it.
fn vd_full()->bool {return all(vd_mask==vec2<u32>(0xffffffffu)) && !vd_edge;}

fn vd_prepare(id:vec2<u32>) {
    vd_px.valid=false;
    vd_px.stand_in=false;
    let p=vec2<i32>(id);
    let record=textureLoad(vsm_hit,p,0);
    let normal=textureLoad(vsm_normal,p,0);
    let light=lights[0];
    if record.x==0u || normal.w==0.0 || light.kind.z==0u {return;}
    let world=textureLoad(vsm_world,p,0);
    // fresh_estimate's cascade coverage, as the other lookups.
    let depth=dot(shadow_views[light.kind.y].camera_depth,vec4<f32>(world.xyz,1.0));
    var layer=VSM_NONE;
    for(var i=0u;i<light.kind.z;i+=1u) {
        let coverage=shadow_views[light.kind.y+i].coverage_bias;
        if depth>=coverage.x && depth<=coverage.y {layer=light.kind.y+i;break;}
    }
    if layer==VSM_NONE {return;}
    let l=-light.travel_outer.xyz;
    vd_px.valid=true;
    vd_px.band=1.0;
    if vd_hband_on() {
        // Interleaved gradient noise stepped by the golden ratio each TR1 frame.
        let ign=fract(52.9829189*fract(dot(vec2<f32>(id),vec2<f32>(0.06711056,0.00583715))));
        vd_px.band=1.0-VD_HBAND*fract(ign+0.61803398875*vd.size.z);
    }
    vd_px.thin=normal.w<0.0;
    vd_px.jitter=vec2<f32>(0.0);
    vd_px.level=vd_level_at(textureLoad(vsm_level_in,p,0).x,world.xyz,id);
    // A level past the ladder's end is no level (the band walk counts down from the last level
    // to this one; a longer ladder's level once walked it for ever). Counted (word 4,
    // virtual_shadow_gpu.rs `stale_levels`): with the generations above it never happens.
    if vd_px.level!=VSM_NONE && vd_px.level>=vsm.counts.x {
        vd_px.level=VSM_NONE;
        atomicAdd(&vd_edge_count[4],1u);
    }
    vd_px.world=world.xyz;
    // shadow_origin (scene.wgsl): opaque receivers stay on the viewed side; thin ones move
    // toward the light.
    let toward=select(lighting.eye-world.xyz,l,vd_px.thin);
    let n=select(-normal.xyz,normal.xyz,dot(normal.xyz,toward)>=0.0);
    vd_px.origin=fma(n,vec3<f32>(world.w),world.xyz);
    vd_px.p=vsm_light(vd_px.origin);
    vd_px.point=vsm_light(world.xyz);
    // Sparse: while any page touched by the receiver's lookup window (including VD_JITTER) is
    // still arriving (per-frame raster budget after a cut/jump, or a full pool), step up to the
    // first coarser level whose full lookup window is resident so page borders never leak light.
    if vsm_sparse() && vd_px.level!=VSM_NONE {
        let side=i32(vsm.counts.y*VSM_PAGE);
        let pad=f32(VD_R)+1.0+VD_JITTER;
        var l=vd_px.level;
        loop {
            if l>=vsm.counts.x {l=VSM_NONE;break;}
            let x=(vd_px.p.xy-vsm.levels[l].origin.xy)/vsm_texel(l);
            let a=vec2<i32>(floor(x-vec2<f32>(pad)));
            let b=vec2<i32>(floor(x+vec2<f32>(pad)));
            if all(a>=vec2<i32>(0)) && all(b<vec2<i32>(side)) && vd_window_resident(l,a,b) {break;}
            l+=1u;
        }
        vd_px.stand_in=l!=vd_px.level;
        vd_px.level=l;
    }
    vd_px.normal=vec3<f32>(dot(n,vsm.u.xyz),dot(n,vsm.v.xyz),dot(n,vsm.l.xyz));
    // The current sun in the map's basis: the map keeps its basis through small sun turns.
    let s=vec3<f32>(dot(l,vsm.u.xyz),dot(l,vsm.v.xyz),dot(l,vsm.l.xyz));
    vd_px.centre=s.xy/max(s.z,1e-3);
    vd_px.radius=max(shadow_views[layer].texel.z,1e-5);
    vd_px.slope=vd_px.radius+length(vd_px.centre);
    // The jitter moves the receiver within its tangent plane, so the plane tests stay exact. A
    // plane steeper than 5:1 in light space would move it far along the surface: no jitter.
    let nl=vd_px.normal;
    if VD_JITTER>0.0 && vd.size.z>0.0 && vd_px.level!=VSM_NONE && nl.z>0.2 {
        let seed=vd_hash(id.x+id.y*u32(vd.size.x));
        let shift=vec2<f32>(f32(seed>>8u),f32(vd_hash(seed^0xa511e9b3u)>>8u))*(1.0/16777216.0);
        let r=fract(vec2<f32>(vd.size.z)*vec2<f32>(0.7548776662466927,0.5698402909980532)+shift);
        vd_px.jitter=(r-vec2<f32>(0.5))*2.0;
        let j=vd_px.jitter*VD_JITTER*vsm_texel(vd_px.level);
        let slide=vec3<f32>(j,-dot(nl.xy,j)/nl.z);
        vd_px.p+=slide;
        vd_px.point+=slide;
    }
}

// A direction (d,1) leaves an opaque receiver's surface only above its tangent plane. Blocks
// the samples below it; false when none is above.
fn vd_facing()->bool {
    let n=vd_px.normal;
    // n . (centre + radius g, 1) > 0, as dot(a, g) + c > 0.
    let a=n.xy*vd_px.radius;
    let c=n.z+dot(n.xy,vd_px.centre);
    let reach=length(a);
    if c>=reach {return true;}
    if c<=-reach {return false;}
    // Terminator receivers only: each sample against the plane.
    for(var i=0u;i<32u;i+=1u) {
        let s=vd.samples[i];
        let low=vec2<f32>(dot(a,s.xy),dot(a,s.zw))+vec2<f32>(c)<=vec2<f32>(0.0);
        let bits=u32(low.x)|(u32(low.y)<<1u);
        if i<16u {vd_mask.x|=bits<<(2u*i);} else {vd_mask.y|=bits<<(2u*i-32u);}
    }
    return !vd_full();
}

// Blocks the directions hidden by a column part: a square of half side `half` centred `c`
// (light xy, metres) from the origin, solid from height `lo` to `hi` above it (metres).
fn vd_column(c:vec2<f32>,half:f32,lo_in:f32,hi:f32) {
    vd_mask|=vd_column_mask(c,half,lo_in,hi);
}
fn vd_column_mask(c:vec2<f32>,half:f32,lo_in:f32,hi:f32)->vec2<u32> {
    // Below this height its nearest point is outside the cone of the disk.
    let near=max(abs(c)-vec2<f32>(half),vec2<f32>(0.0));
    let lo=max(lo_in,length(near)/vd_px.slope);
    if lo>=hi {return vec2<u32>(0u);}
    // The square at height t covers directions (c -+ half) / t: the bounding rectangle over
    // lo..hi takes each side at the height where it lies farthest out.
    let u=vec2<f32>(1.0/hi,1.0/lo);
    let a=c-vec2<f32>(half);let b=c+vec2<f32>(half);
    let lower=a*select(vec2<f32>(u.y),vec2<f32>(u.x),a>=vec2<f32>(0.0));
    let upper=b*select(vec2<f32>(u.x),vec2<f32>(u.y),b>=vec2<f32>(0.0));
    return vd_rect((lower-vd_px.centre)/vd_px.radius,(upper-vd_px.centre)/vd_px.radius);
}

// ---- Straight occluder outlines (U-CLIPMAP edges) ----
// The map holds whichever triangle covers each texel centre, so a column's square overshoots
// or falls short of an occluder's outline by up to half a texel: a staircase one texel high.
// When a page is drawn, each outline texel (an in-page neighbour empty or of another placement)
// stores its triangle's outward edge as a line (virtual_shadow.wgsl vsm_outline_line). Where a
// column would add samples without covering the whole disk (a pixel near a shadow edge), an
// outline texel's column is widened by half a texel and clipped by that line at its height: a
// straight line from the receiver through a straight edge is a straight line across the disk
// samples. Switched with the page pass by virtual_shadow_gpu.rs `edges_on` (RENDERLAB_VD
// VD_EDGES), which also sets this default.
override VD_EDGES:bool=false;

// ---- Exact hard edges (src/virtual_shadow_gpu.rs `hard_edges_on`) ----
// A texel column's outline is a square, so a hard contact shadow (a tarp on the sand, a crate's
// foot) shows the texels as stairs. Before its walk, a pixel reads the 2x2 texels of its own
// level whose centres surround its cone's point: a mix of texels that occlude it with a narrow
// cone (above its tangent plane, under the height where the cone is VD_EDGE_HARD texels wide)
// and texels that do not marks an edge. (A lit point beyond an outline has the open neighbour
// toward it among the 2x2; the four squares hold the point half a texel in, so a cone one texel
// wide stays inside them.) There the walk keeps every column but those 2x2 under two texels over
// the highest occluding one (`vd_ray_reach`), and each of their stored triangles blocks exactly
// the disk samples inside the cone it spans from the receiver (`vd_triangle_mask`): the frame's
// drawn triangles, skinned ones as posed, the whole disk at once.
override VD_HARD_EDGES:bool=true;
override VD_EDGE_HARD:f32=1.0;
// Measurement (`RENDERLAB_VD=VD_EDGE_SHOW=true`): edge pixels drawn fully shadowed.
override VD_EDGE_SHOW:bool=false;
// This frame's edge pixels, reused answers, pixels near a moved caster (vd_near_mover) and
// walked pixels (`RENDERLAB_VD_EDGE_LOG`); the last three only with
// `RENDERLAB_VD=VD_COUNTS=true` (measurement).
override VD_COUNTS:bool=false;
@group(0) @binding(62) var<storage,read_write> vd_edge_count:array<atomic<u32>,8>;
var<private> vd_ray_reach:f32;
var<private> vd_far:vec2<u32>;
var<private> vd_edge_cell:vec2<i32>;
var<private> vd_edge:bool;
// The frame's drawn geometry (group 1, as the page raster reads it).
struct VdVec4s {data:array<vec4<f32>>};
struct VdU32s {data:array<u32>};
@group(1) @binding(0) var<storage,read> models:array<mat4x4<f32>>;
@group(1) @binding(2) var<storage,read> primary_vertices:binding_array<VdVec4s,PRIMARY_BATCHES>;
@group(1) @binding(3) var<storage,read> primary_indices:binding_array<VdU32s,PRIMARY_BATCHES>;
@group(1) @binding(5) var<storage,read> primary_placements:array<u32>;
// A map word's triangle, light space relative to the receiver's origin.
fn vd_corner(placement:u32,batch:u32,index:u32)->vec3<f32> {
    let v=primary_vertices[batch].data[primary_indices[batch].data[index]*3u].xyz;
    return vsm_light((models[placement]*vec4<f32>(v,1.0)).xyz)-vd_px.p;
}
// The disk samples whose ray from the receiver meets triangle `primitive` of `placement`: inside
// the cone of its three corners, one plane through the origin per edge (vd_plane).
fn vd_triangle_mask(placement:u32,batch:u32,primitive:u32)->vec2<u32> {
    let base=primitive*3u;
    let a=vd_corner(placement,batch,base);
    let b=vd_corner(placement,batch,base+1u);
    let c=vd_corner(placement,batch,base+2u);
    let volume=dot(cross(a,b),c);
    if abs(volume)<=1e-20 {return vec2<u32>(0u);}
    let side=sign(volume);
    return vd_plane(cross(a,b),side)&vd_plane(cross(b,c),side)&vd_plane(cross(c,a),side);
}
// What a texel holds near the receiver: 0 open (no surface above the receiver's tangent plane
// under `cut`), 1 an occluder with a narrow cone (word `id` at height `t` above the receiver), 2
// unknown (only a high closed mesh, whose underside hides what lies below it). Under a high top
// of another surface (a pole over a tarp) the peel layer tells: the tarp's outline under the
// pole's shadow is an edge like any other.
struct VdNear {state:u32,id:u32,t:f32};
fn vd_near(i:u32,c:vec2<f32>,margin:f32,cut:f32)->VdNear {
    let top=vsm_top_words[i];
    if top.x==0u {return VdNear(0u,0u,0.0);}
    // The covered fraction: a partly covered texel reads as the map holds it without the
    // fraction, by its centre (an outline's outer row, promoted to the caster, would otherwise
    // close every 2x2 across the outline and lose its pixels' exact edges).
    if VD_FRACTION && VD_FR_NEAR && !VD_SIDE_LINE && (top.y&7u)!=0u && (vd_cover_word(i)&0x8000u)==0u {return VdNear(0u,0u,0.0);}
    let height=vsm_height(top);
    let t=height-vd_px.p.z;
    // The walk's own rule (vd_texel): above the receiver's tangent plane and its bias.
    if t<=0.0 || !vd_above(vec3<f32>(c,height),margin) {return VdNear(0u,0u,0.0);}
    if t<cut {return VdNear(1u,top.x,t);}
    let peel=vsm_peel_words[i];
    if !VD_PEEL2 || peel.x==0u || peel.x>>vsm.misc.x==top.x>>vsm.misc.x {return VdNear(2u,0u,0.0);}
    let under=vsm_height(peel);
    let t2=under-vd_px.p.z;
    if t2<=0.0 || !vd_above(vec3<f32>(c,under),margin) {return VdNear(0u,0u,0.0);}
    if t2<cut {return VdNear(1u,peel.x,t2);}
    return VdNear(2u,0u,0.0);
}
// Whether the 2x2 texels of the receiver's level around its cone's point mix occluders with a
// narrow cone and open texels; sets vd_edge, vd_edge_cell (the 2x2's first) and vd_ray_reach.
fn vd_edge_test(margin:f32) {
    vd_edge=false;
    vd_ray_reach=-1.0;
    let level=vd_px.level;
    let texel=vsm_texel(level);
    let cut=VD_EDGE_HARD*texel/vd_px.radius;
    let origin=vsm.levels[level].origin.xy;
    let side=i32(vsm.counts.y*VSM_PAGE);
    let at=vec2<i32>(floor((vd_px.p.xy-origin)/texel-vec2<f32>(0.5)));
    if any(at<vec2<i32>(0)) || any(at+vec2<i32>(1)>=vec2<i32>(side)) {return;}
    if vsm_sparse() {vd_cache_pages(level,at,at+vec2<i32>(1));}
    var occluding=0u;var open=0u;var top=0.0;
    for(var k=0u;k<4u;k+=1u) {
        let cell=at+vec2<i32>(i32(k&1u),i32(k>>1u));
        let i=vsm_index(cell,level);
        if i==VSM_NONE {return;}
        let near=vd_near(i,origin+(vec2<f32>(cell)+vec2<f32>(0.5))*texel,margin,cut);
        if near.state==1u {occluding+=1u;top=max(top,near.t);}
        else if near.state==0u {open+=1u;}
    }
    if occluding==0u || open==0u {return;}
    vd_edge=true;
    vd_edge_cell=at;
    vd_ray_reach=top+2.0*texel;
}
// A triangle's neighbour across edge `e` (the index buffer's adjacency suffix,
// receiver_adjacency.rs; virtual_shadow.wgsl vsm_neighbour), or VSM_NONE.
fn vd_neighbour(batch:u32,primitive:u32,e:u32)->u32 {
    let info=primary_placements[arrayLength(&primary_placements)-1u-batch];
    if (info&0x40000000u)==0u {return VSM_NONE;}
    return primary_indices[batch].data[((info&0x3fffffffu)+primitive)*3u+e];
}
// A map word's triangle and its edge neighbours: an outline's thin triangles may hold no texel
// centre, but one of their neighbours does.
fn vd_word_mask(id:u32)->vec2<u32> {
    let bits=vsm.misc.x;
    let placement=(id>>bits)-1u;
    let batch=primary_placements[placement]&0x1fffffffu;
    let primitive=id&((1u<<bits)-1u);
    var m=vd_triangle_mask(placement,batch,primitive);
    for(var e=0u;e<3u;e+=1u) {
        let n=vd_neighbour(batch,primitive,e);
        if n!=VSM_NONE {m|=vd_triangle_mask(placement,batch,n);}
    }
    return m;
}
// The edge pixel's 2x2 occluders: their triangles' exact masks (a run of one triangle once),
// for exactly the columns vd_replaced takes from the walk: a top under the reach, and another
// placement's peel surface under it.
fn vd_edge_triangles(margin:f32)->vec2<u32> {
    let level=vd_px.level;
    let texel=vsm_texel(level);
    let origin=vsm.levels[level].origin.xy;
    let bits=vsm.misc.x;
    if vsm_sparse() {vd_cache_pages(level,vd_edge_cell,vd_edge_cell+vec2<i32>(1));}
    var m=vec2<u32>(0u);
    var last=0u;var before=0u;
    for(var k=0u;k<8u;k+=1u) {
        let cell=vd_edge_cell+vec2<i32>(i32(k&1u),i32((k>>1u)&1u));
        let i=vsm_index(cell,level);
        if i==VSM_NONE {continue;}
        let top=vsm_top_words[i];
        if top.x==0u {continue;}
        var word=top;
        if k>=4u {
            word=vsm_peel_words[i];
            if !VD_PEEL2 || word.x==0u || word.x>>bits==top.x>>bits {continue;}
        }
        if word.x==last || word.x==before {continue;}
        let height=vsm_height(word);
        let c=origin+(vec2<f32>(cell)+vec2<f32>(0.5))*texel;
        if height-vd_px.p.z>=vd_ray_reach || !vd_above(vec3<f32>(c,height),margin) {continue;}
        m|=vd_word_mask(word.x);
        before=last;last=word.x;
    }
    return m;
}
// A column the triangles replace: one of the edge pixel's 2x2 at its level, under the reach.
fn vd_replaced(cell:vec2<i32>,level:u32,stride:i32,top:f32)->bool {
    let d=cell-vd_edge_cell;
    return stride==1 && level==vd_px.level && all(d>=vec2<i32>(0)) && all(d<=vec2<i32>(1)) && top<=vd_ray_reach;
}
// 16 bits a texel, two a word (word = the top word's index / 2): see vsm_outline_line.
@group(0) @binding(56) var<storage,read> vsm_outline:array<u32>;
// The samples whose direction (d, 1) lies on the side `s` of the plane through the receiver's
// origin with normal `np` (light space): a straight line through the disk.
fn vd_plane(np:vec3<f32>,s:f32)->vec2<u32> {
    // s (np.xy . (centre + radius g) + np.z) >= 0, as dot(n, g) >= k.
    let n=np.xy*vd_px.radius*s;
    let k=-(dot(np.xy,vd_px.centre)+np.z)*s;
    var m=vec2<u32>(0u);
    for(var i=0u;i<32u;i+=1u) {
        let g=vd.samples[i];
        let keep=vec2<f32>(dot(n,g.xy),dot(n,g.zw))>=vec2<f32>(k);
        let bits=u32(keep.x)|(u32(keep.y)<<1u);
        if i<16u {m.x|=bits<<(2u*i);} else {m.y|=bits<<(2u*i-32u);}
    }
    return m;
}
// Whether a surface point (light space) is far enough above the receiver's tangent plane to
// be an occluder: `margin` metres along the normal. A thin receiver's normal is its light-facing
// one (vd_prepare), so a tilted sheet does not shadow itself.
fn vd_above(q:vec3<f32>,margin:f32)->bool {
    return dot(vd_px.normal,q-vd_px.point)>margin;
}

// The columns of one map texel, `cell` of `level`, standing for a square of side `size` centred
// `c` (light xy): a level's own texel, or the one texel read for a max-mip cell `stride` texels
// wide. `lo`..`hi` is the band of heights being served, `margin` the near-field bias.
// Every band reads its columns from the receiver's own point: moving a coarse band's read point
// by part of its texel (the former band jitter) carried it off occluders thinner than that texel
// on some frames, which TR1 averaged into lit streaks inside their shadows.
fn vd_texel(cell:vec2<i32>,level:u32,stride:i32,c:vec2<f32>,size:f32,lo_in:f32,hi:f32,margin:f32) {
    let i=vsm_index(cell,level);
    if i==VSM_NONE {return;}
    let top=vsm_top_words[i];
    if top.x==0u {return;}
    let p=vd_px.p;
    let height=vsm_height(top);
    let t=height-p.z;
    let lo=lo_in;
    // The peel surface is under the top one: below the band or the bias when the top is.
    if t<=lo {return;}
    // A column part reaches the disk's cone only above its nearest point's distance / slope,
    // so a top under that (and the peel under it) adds nothing: skip its other loads. With
    // VD_EDGES an outline column reaches half a texel further (its line clip).
    // An outline column within a texel of a narrow cone marks the pixel an edge (the rays then
    // decide it), whether or not this column reaches the cone itself.
    let chi=min(t,hi);
    let reach=select(0.5,1.0,VD_EDGES&&stride==1)*size;
    let near=max(abs(c-p.xy)-vec2<f32>(reach),vec2<f32>(0.0));
    let cone_lo=length(near)/vd_px.slope;
    if cone_lo>=chi {return;}
    if !vd_above(vec3<f32>(c,height),margin) {return;}
    let min_lo=max(max(lo,cone_lo),1e-6*size);
    var bottom=t-VD_THICK*size;
    let side=i32(vsm.counts.y*VSM_PAGE);
    let bits=vsm.misc.x;
    // The underside. A closed volume gives it: the peel layer, when it belongs to the top's own
    // placement OR is a back-facing interior surface (e.g. an interior ceiling/wall placement
    // behind an exterior roof/wall placement, encoded in bit 0 of the peel height word). Floating
    // sheets over front-facing ground keep `(peel.y & 1u) == 0u`, so they stay thin. Otherwise
    // the top is a sheet (a card, a terrain): it is as thick as its step to its lowest neighbour
    // of the same placement, which closes a sloped surface between texels and leaves a floating
    // sheet thin. Either way a column is at least VD_THICK texels thick, so the columns of a thin
    // or oblique surface overlap in height where thinner ones would leave slits of light. Defer
    // loading the peel word when the minimum thickness already reaches min_lo: umbra columns that
    // fill the disk then skip the peel read.
    var peel=vec2<u32>(0u);
    var peel_loaded=false;
    var own=false;
    if bottom>min_lo || VD_EDGES {
        if VD_PEEL {
            peel=vsm_peel_words[i];
            peel_loaded=true;
            own=peel.x!=0u && (peel.x>>bits==top.x>>bits || (peel.y&1u)!=0u);
        }
        if own {
            // For a cross-placement back-facing underside, keep the VD_THICK skirt that the
            // separate peel column would otherwise draw below `peel` so sloped undersides stay
            // watertight as well as sealing the solid volume between `top` and `peel`.
            bottom=min(bottom,vsm_height(peel)-p.z-select(0.0,VD_THICK*size,peel.x>>bits!=top.x>>bits));
        }
        if bottom>min_lo || VD_EDGES {
            let fast_nb=(!vsm_sparse() || (vd_single_page && level==vd_pl)) && stride==1 && all(cell>vec2<i32>(0)) && all(cell<vec2<i32>(side-1));
            if fast_nb {
                let row_step=select(vsm_pitch(),VSM_PAGE,vsm_sparse());
                let n0=vsm_top_words[i-1u];
                if n0.x!=0u && n0.x>>bits==top.x>>bits {bottom=min(bottom,vsm_height(n0)-p.z);}
                if bottom>min_lo || VD_EDGES {
                    let n1=vsm_top_words[i+1u];
                    if n1.x!=0u && n1.x>>bits==top.x>>bits {bottom=min(bottom,vsm_height(n1)-p.z);}
                }
                if bottom>min_lo || VD_EDGES {
                    let n2=vsm_top_words[i-row_step];
                    if n2.x!=0u && n2.x>>bits==top.x>>bits {bottom=min(bottom,vsm_height(n2)-p.z);}
                }
                if bottom>min_lo || VD_EDGES {
                    let n3=vsm_top_words[i+row_step];
                    if n3.x!=0u && n3.x>>bits==top.x>>bits {bottom=min(bottom,vsm_height(n3)-p.z);}
                }
            } else {
                for(var k=0u;k<4u;k+=1u) {
                    let n=cell+stride*vec2<i32>(select(select(0,1,k==1u),-1,k==0u),select(select(0,1,k==3u),-1,k==2u));
                    if any(n<vec2<i32>(0)) || any(n>=vec2<i32>(side)) {continue;}
                    let j=vsm_index(n,level);
                    if j==VSM_NONE {continue;}
                    let other=vsm_top_words[j];
                    if other.x!=0u && other.x>>bits==top.x>>bits {
                        bottom=min(bottom,vsm_height(other)-p.z);
                        if bottom<=min_lo && !VD_EDGES {break;}
                    }
                }
            }
        }
    }
    let clo=max(max(bottom,lo),1e-6*size);
    var m=vd_column_mask(c-p.xy,0.5*size,clo,chi);
    // The covered fraction: a level's own texel (not a max-mip cell) whose near layer covers k
    // eighths of its samples (the top word's low bits, vsm_fold) blocks only the directions through
    // the k/8 of its square on its covered side (vd_half).
    if VD_FRACTION && stride==1 {
        let k=top.y&7u;
        // Measurement (VD_COUNTS, the edge log's words 5-7): columns of a level's own texel read,
        // the partly covered ones, and those the fraction thins (a non-empty mask).
        if VD_COUNTS {
            atomicAdd(&vd_edge_count[5],1u);
            if k!=0u {atomicAdd(&vd_edge_count[6],1u);if any(m!=vec2<u32>(0u)) {atomicAdd(&vd_edge_count[7],1u);}}
        }
        if k!=0u {
            if VD_SIDE_LINE {m=vd_half(m,i,c-p.xy,size,clo,chi);} else {
                // The fraction is coverage filtered over the texel: right where the sun's cone
                // at the column's top is a texel wide or more, wrong under that (a contact: one
                // grey a texel, stairs; and between neighbouring texels' shares, seams of light
                // inside a contact shadow). Under one texel the texel is binary as without the
                // fraction (covered where its centre is; the exact hard edges decide outlines),
                // blended to the rank shares by two (Glint's rail: 3.7 texels).
                var wide=smoothstep(VD_FR_NARROW,VD_FR_WIDE_AT,2.0*vd_px.radius*chi/size);
                if VD_FR_WIDE>=0.0 {wide=VD_FR_WIDE;}
                m=vd_side(m,i,k,wide);
            }
        }
    }
    // Straight outlines: only a column that adds samples without covering the disk reads its
    // texel's line (one word), and only an outline texel's is clipped.
    if VD_EDGES && stride==1 && any((m&~vd_mask)!=vec2<u32>(0u)) && any(m!=vec2<u32>(0xffffffffu)) {
        let w=(vsm_outline[i>>1u]>>((i&1u)*16u))&0xffffu;
        if (w&0x8000u)!=0u {
            let angle=f32(w&127u)*(6.28318531/128.0)-3.14159265;
            let n=vec2<f32>(cos(angle),sin(angle));
            // The centre's signed distance from the edge (outward positive), metres.
            let rho=(f32((w>>7u)&31u)/16.0-1.0)*size;
            // Inside the edge where n . (x - c) + rho <= 0, at the texel's height t.
            m=vd_column_mask(c-p.xy,size,clo,chi)&vd_plane(vec3<f32>(n*t,dot(n,p.xy-c)+rho),-1.0);
        }
    }
    vd_mask|=m;
    // On an edge pixel the columns the triangles do not replace keep their bits.
    if vd_edge && !vd_replaced(cell,level,stride,chi) {vd_far|=m;}
    // Another placement's surface under the top one: a second sheet, or the solid a sheet lies
    // over. Its own underside is unknown: the least thickness.
    if VD_PEEL2 && !vd_full() {
        if !peel_loaded && VD_PEEL {
            peel=vsm_peel_words[i];
            own=peel.x!=0u && (peel.x>>bits==top.x>>bits || (peel.y&1u)!=0u);
        }
        if peel.x!=0u && !own {
            let under=vsm_height(peel);
            let t2=under-p.z;
            if t2>lo && vd_above(vec3<f32>(c,under),margin) {
                var bot2=t2-VD_THICK*size;
                if bot2>min_lo {
                    let p_own=peel.x>>bits;
                    for(var k=0u;k<4u;k+=1u) {
                        let n=cell+stride*vec2<i32>(select(select(0,1,k==1u),-1,k==0u),select(select(0,1,k==3u),-1,k==2u));
                        if any(n<vec2<i32>(0)) || any(n>=vec2<i32>(side)) {continue;}
                        let j=vsm_index(n,level);
                        if j==VSM_NONE {continue;}
                        let nt=vsm_top_words[j];
                        if nt.x!=0u && nt.x>>bits==p_own {
                            bot2=min(bot2,vsm_height(nt)-p.z);
                        } else {
                            let np=vsm_peel_words[j];
                            if np.x!=0u && np.x>>bits==p_own {bot2=min(bot2,vsm_height(np)-p.z);}
                        }
                        if bot2<=min_lo {break;}
                    }
                }
                let m2=vd_column_mask(c-p.xy,0.5*size,max(max(bot2,lo),1e-6*size),min(t2,hi));
                vd_mask|=m2;
                if vd_edge && !vd_replaced(cell,level,stride,min(t2,hi)) {vd_far|=m2;}
            }
        }
    }
}

// Off (`RENDERLAB_VD=VD_RING=false`): every band whose max-mip clears its floor reads its whole
// window (the same answers, more reads).
override VD_RING:bool=true;
// ---- Covered fraction (`RENDERLAB_VSM_FRACTION=1`, virtual_shadow.wgsl vsm_cover) ----
override VD_FRACTION:bool=false;
// Measurement: VD_FR_NEAR=false keeps the exact edges' reading of a partly covered texel by its top
// (vd_near); VD_FR_WIDE in 0..1 forces the regime blend (vd_side), negative computes it.
override VD_FR_NEAR:bool=true;
override VD_FR_WIDE:f32=-1.0;
// The regime blend's ends, the sun cone's width at the column's top in texels (vd_side): from
// 0.5 to 1, Showcase's lantern shadow showed seams of light between rank shares.
override VD_FR_NARROW:f32=1.0;
override VD_FR_WIDE_AT:f32=2.0;
// The covered side (VD_FRACTION): a texel whose near layer covers k of its samples (vd_cover, the
// page raster's sample bits) has its covered part on the side of those samples' centroid, n
// (its angle replaces the bits, vsm_cover_side): the same every frame, and nested between
// neighbouring texels of one edge (no texture of per-texel subsets).
@group(0) @binding(66) var<storage,read> vd_cover:array<u32>;
// Texel i's line (virtual_shadow.wgsl vsm_cover_line): the angle of n into the covered part in
// 256 steps (bits 0-7), its offset s from the centre over -0.75..0.75 texels in 127 (bits 8-14),
// whether its centre is covered (bit 15).
fn vd_cover_word(i:u32)->u32 {return (vd_cover[i>>1u]>>((i&1u)*16u))&0xffffu;}
// Per angle a of n (VD_SIDE_ANGLES of them) and rank r in 0..=64: the mask of the r sample
// directions furthest along n (two u32s each; virtual_shadow_gpu.rs `side_table`).
const VD_SIDE_ANGLES:u32=32u;
@group(0) @binding(68) var<uniform> vd_sides:array<vec4<u32>,1040>;
fn vd_side_mask(a:u32,r:u32)->vec2<u32> {
    let i=a*65u+r;
    let v=vd_sides[i>>1u];
    return select(v.xy,v.zw,(i&1u)==1u);
}
// The covered part as a half-plane of the texel's square (the default): beyond the line the
// page pass stored (vsm_cover_line: the covering triangle's outline edge where one crosses the
// texel, else the covered samples' side placed by their count). The column's directions m (a
// texel of side `size` centred `c` from the receiver, from height `lo` to `hi`) keep those
// through that part at some height. A narrow cone (a contact shadow) then sees the
// line where it crosses the texel, not k/8 of every direction. Parked behind
// `RENDERLAB_VSM_FRACTION=line` (virtual_shadow_gpu.rs `fraction_mode`); the rank shares
// (vd_side) are the covered fraction.
override VD_SIDE_LINE:bool=false;
fn vd_half(m:vec2<u32>,i:u32,c:vec2<f32>,size:f32,lo:f32,hi:f32)->vec2<u32> {
    let w=vd_cover_word(i);
    let a=f32(w&255u)*(6.28318531/256.0);
    let n=vec2<f32>(cos(a),sin(a));
    let s=f32((w>>8u)&127u)*(1.5/127.0)-0.75;
    // The part is n . x >= q (metres, from the receiver). Of the column's directions m, each keeps
    // its bit when its ray meets the square and the part at one height in lo..hi: the column's
    // union over heights clipped by the part's union over heights would also keep rays that meet
    // the square at one height and the part's side only at another, a texel-periodic overreach.
    let q=dot(c,n)+s*size;
    return vec2<u32>(vd_half_word(m.x,0u,c,0.5*size,lo,hi,n,q),vd_half_word(m.y,32u,c,0.5*size,lo,hi,n,q));
}
// The bits of one mask word (samples `base`..base+31) whose ray meets the clipped column.
fn vd_half_word(word:u32,base:u32,c:vec2<f32>,half:f32,lo:f32,hi:f32,n:vec2<f32>,q:f32)->u32 {
    var bits=word;var out=0u;
    while bits!=0u {
        let b=firstTrailingBit(bits);
        bits&=bits-1u;
        let pair=vd.samples[(base+b)>>1u];
        let d=vd_px.centre+vd_px.radius*select(pair.xy,pair.zw,(b&1u)==1u);
        // The heights where the ray (t d) is over the square, axis by axis, then on the part's side.
        var t0=lo;var t1=hi;
        for(var j=0u;j<2u;j+=1u) {
            let dj=select(d.x,d.y,j==1u);let cj=select(c.x,c.y,j==1u);
            if abs(dj)<1e-12 {
                if abs(cj)>half {t1=-1.0;}
            } else {
                let a=(cj-half)/dj;let e=(cj+half)/dj;
                t0=max(t0,min(a,e));t1=min(t1,max(a,e));
            }
        }
        let dn=dot(d,n);
        if abs(dn)<1e-12 {
            if q>0.0 {t1=-1.0;}
        } else if dn>0.0 {t0=max(t0,q/dn);} else {t1=min(t1,q/dn);}
        if t0<=t1 {out|=1u<<b;}
    }
    return out;
}
// Of the directions in m (a column of texel i whose near layer covers k eighths), the k/8 through
// its covered side, blended by `wide` (0..1) from the binary texel: all of m where its centre is
// covered (the map's answer without the fraction), none where not.
fn vd_side(m:vec2<u32>,i:u32,k:u32,wide:f32)->vec2<u32> {
    let c=countOneBits(m.x)+countOneBits(m.y);
    let centre=(vd_cover_word(i)&0x8000u)!=0u;
    let t=u32(round(mix(f32(select(0u,c,centre)),f32(k*c)/8.0,wide)));
    if t==0u {return vec2<u32>(0u);}
    if t>=c {return m;}
    // The side's angle, found once from the covered samples at the page raster (vsm_fold).
    let a=(((vd_cover_word(i)&255u)+4u)/8u)%VD_SIDE_ANGLES;
    // The smallest rank whose directions in m number t (the masks are nested).
    var lo=0u;var hi=64u;
    while lo<hi {
        let mid=(lo+hi)/2u;
        let kept=m&vd_side_mask(a,mid);
        if countOneBits(kept.x)+countOneBits(kept.y)>=t {hi=mid;} else {lo=mid+1u;}
    }
    return m&vd_side_mask(a,lo);
}
// Highest caster height above p.z reachable by the receiver's cone; `fine_clear` is true when
// the receiver's own level around its 2x2 is already known to hold no surface above p.z.
struct VdCeiling {height:f32,fine_clear:bool};
fn vd_ceiling()->VdCeiling {
    let p=vd_px.p;
    let slope=vd_px.slope;
    let side=i32(vsm.counts.y*VSM_PAGE);
    let last=vsm.counts.x-1u;
    var ceiling=max(vsm.depth.w-p.z,0.0);
    var fine_clear=ceiling<=0.0;
    for(var i=0u;i<2u;i+=1u) {
        if ceiling<=0.0 && fine_clear {break;}
        var l=vd_px.level;
        while l<last && vd_band(l)<ceiling {l+=1u;}
        let texel=vsm_texel(l);
        let x=(p.xy-vsm.levels[l].origin.xy)/texel;
        let r=min(slope*ceiling/texel,f32(select(VD_R,VD_R<<VD_MIPS,l==last)))+1.0;
        let a=vec2<i32>(floor(x-vec2<f32>(r)));let b=vec2<i32>(floor(x+vec2<f32>(r)));
        if any(a<vec2<i32>(0)) || any(b>=vec2<i32>(side)) {break;}
        if vsm_sparse() {vd_cache_pages(l,a,b);}
        let h=vd_mip_max(l,a,b)-p.z;
        if l==vd_px.level && h<=0.0 {fine_clear=true;}
        ceiling=clamp(h,0.0,ceiling);
    }
    return VdCeiling(ceiling,fine_clear);
}
// The map's columns: each level's band of heights, the highest band first (vd_map).
fn vd_map(ceiling:f32) {
    if ceiling<=0.0 {return;}
    let p=vd_px.p;
    let slope=vd_px.slope;
    let side=i32(vsm.counts.y*VSM_PAGE);
    let last=vsm.counts.x-1u;
    // The bias is the receiver's: a coarser level's texel centres lie on the source surface as
    // exactly as its own level's, and a bias growing with the level would free the occluders of
    // a grazing receiver's whole visible sliver of the disk.
    let margin=VD_BIAS*vsm_texel(vd_px.level);
    // Bands from the highest down: a pixel whose disk fills at a high occluder's band (umbra)
    // never walks the fine bands below it. The mask is an OR, so the order changes no count.
    let texel_last=vsm_texel(last);
    let origin_last=vsm.levels[last].origin.xy;
    for(var k=0u;k<VD_MIPS;k+=1u) {
        let mip=VD_MIPS-k;
        let cell=texel_last*f32(1u<<mip);
        let lo=f32(VD_R)*0.5*cell/slope*vd_px.band;
        if lo>=ceiling {continue;}
        let hi=select(f32(VD_R)*cell/slope*vd_px.band,3.4e38,mip==VD_MIPS);
        let s=side>>mip;
        let ps=p.xy;
        let x=(ps-origin_last)/cell;
        let r=min(slope*min(ceiling,hi)/cell,f32(VD_R));
        let a=max(vec2<i32>(floor(x-vec2<f32>(r))),vec2<i32>(0));
        let b=min(vec2<i32>(floor(x+vec2<f32>(r))),vec2<i32>(s-1));
        let base=vsm_mip_base(last,mip);
        let step=i32(1u<<mip);
        if all(a<=b) && vsm_sparse() {
            vd_cache_pages(last,a*step,min((b+vec2<i32>(1))*step-vec2<i32>(1),vec2<i32>(side-1)));
        }
        for(var y=a.y;y<=b.y;y+=1) {
            for(var cx=a.x;cx<=b.x;cx+=1) {
                var stored=0.0;
                if vsm_sparse() {stored=vsm_mip_at(last,mip,vec2<u32>(vec2<i32>(cx,y)<<vec2<u32>(mip)));}
                else {stored=vsm_mips[base+u32(y*s+cx)];}
                let height=fma(stored,vsm.depth.z,vsm.depth.x);
                let t=height-p.z;
                if t<=lo {continue;}
                if VD_MIP_POINT {
                    // Use the true mip-cell centre `(cx + 0.5) * cell` (not `(at + 0.5) * texel_last`,
                    // which sits +0.5 fine texels off centre and leaves a half-texel slit along every
                    // mip-cell edge where `a = floor(x - r)` begins).
                    let c=origin_last+(vec2<f32>(f32(cx),f32(y))+vec2<f32>(0.5))*cell;
                    if t*slope<=length(max(abs(c-ps)-vec2<f32>(0.5*cell),vec2<f32>(0.0))) {continue;}
                    var at=vec2<i32>(cx,y)*step+vec2<i32>(step/2);
                    // Because `t > lo` came from the cell's max-mip, at a band boundary or wall
                    // edge the default centre sample `at` can sit on the lower side (`<= lo`) while
                    // another sub-texel of this mip cell holds the occluder above `lo`. Probe the
                    // cell's 4 quadrant centres only in that rare miss case so no band seam opens.
                    let i0=vsm_index(at,last);
                    let w0=select(vec2<u32>(0u),vsm_top_words[i0],i0!=VSM_NONE);
                    if w0.x==0u || vsm_height(w0)-p.z<=lo {
                        let qstep=max(step/2,1);
                        let qoff=step/4;
                        var best_t=lo;
                        var found=false;
                        for(var qk=0u;qk<4u;qk+=1u) {
                            let cand=vec2<i32>(cx,y)*step+vec2<i32>(qoff+i32(qk&1u)*qstep,qoff+i32(qk>>1u)*qstep);
                            let ci=vsm_index(cand,last);
                            if ci==VSM_NONE {continue;}
                            let cw=vsm_top_words[ci];
                            if cw.x==0u {continue;}
                            let ct=vsm_height(cw)-p.z;
                            if ct>best_t {best_t=ct;at=cand;found=true;}
                        }
                        if !found {
                            // A fine texel inside this mip cell cleared `lo` (proven by max-mip `t > lo`)
                            // but fell between quadrant probes at step >= 4: fall back to the cell's
                            // max-mip column so thin roof/wall corners never open vertical light bars.
                            if vd_above(vec3<f32>(c,height),margin) {
                                let m=vd_column_mask(c-ps,0.5*cell,max(max(lo,t-VD_THICK*cell),1e-6*texel_last),min(t,hi));
                                vd_mask|=m;
                                if vd_edge {vd_far|=m;}
                            }
                            continue;
                        }
                    }
                    vd_texel(at,last,step,c,cell,lo,hi,margin);
                    continue;
                }
                let c=origin_last+(vec2<f32>(f32(cx),f32(y))+vec2<f32>(0.5))*cell;
                if !vd_above(vec3<f32>(c,height),margin) {continue;}
                let m=vd_column_mask(c-ps,0.5*cell,max(max(lo,t-VD_THICK*cell),1e-6*texel_last),min(t,hi));
                vd_mask|=m;
                if vd_edge {vd_far|=m;}
            }
        }
        if vd_full() {return;}
    }
    // At most the ladder's length, whatever the receiver's level (vd_prepare keeps it inside).
    for(var k=0u;k<=min(last-vd_px.level,last);k+=1u) {
        let band_level=last-k;
        var lo=0.0;
        if band_level>vd_px.level {lo=vd_band(band_level-1u)*vd_px.band;}
        if lo>=ceiling {continue;}
        let hi=vd_band(band_level)*vd_px.band;
        var level=band_level;
        var texel=vsm_texel(level);
        var origin=vsm.levels[level].origin.xy;
        var x=(p.xy-origin)/texel;
        var r=min(slope*min(ceiling,hi)/texel,f32(VD_R));
        var a=max(vec2<i32>(floor(x-vec2<f32>(r))),vec2<i32>(0));
        var b=min(vec2<i32>(floor(x+vec2<f32>(r))),vec2<i32>(side-1));
        var skip=any(b<a);
        // The window's pages (plus 1-texel neighbour border for vd_texel's sheet underside):
        // if any page inside the lookup window [a..b] is still arriving on sparse, fall this
        // height band back to the first coarser resident level so page borders never leak light.
        if !skip && vsm_sparse() {
            if !vd_window_resident(level,a,b) {
                vd_px.stand_in=true;
                var fb=level+1u;
                var found=false;
                while fb<=last {
                    let ft=vsm_texel(fb);
                    let fo=vsm.levels[fb].origin.xy;
                    let fx=(p.xy-fo)/ft;
                    let fr=min(slope*min(ceiling,hi)/ft,f32(VD_R));
                    let fa=max(vec2<i32>(floor(fx-vec2<f32>(fr))),vec2<i32>(0));
                    let fb_hi=min(vec2<i32>(floor(fx+vec2<f32>(fr))),vec2<i32>(side-1));
                    if all(fa<=fb_hi) && vd_window_resident(fb,fa,fb_hi) {
                        level=fb;texel=ft;origin=fo;x=fx;a=fa;b=fb_hi;found=true;break;
                    }
                    fb+=1u;
                }
                if !found {skip=true;}
            }
            if !skip {
                vd_cache_pages(level,max(a-vec2<i32>(1),vec2<i32>(0)),min(b+vec2<i32>(1),vec2<i32>(side-1)));
                if vd_all_missing {skip=true;}
            }
        }
        // Every texel but the 2x2 whose centres surround the cone's point is half a texel or
        // more from it, so it reaches the cone only above half a texel / slope (vd_texel's cone
        // test): where the window's max-mip stays under that, only the 2x2 are read. That is the
        // receiver's own band (lo 0) on almost every pixel: its ground, tilted in light space,
        // keeps the plain mip test from ever skipping it.
        var ring=true;
        if !skip && (b.x-a.x)*(b.y-a.y)>=4 {
            let top=vd_mip_max(level,a,b)-p.z;
            skip=top<=lo;
            ring=!VD_RING || top>max(lo,select(0.5,0.0,VD_EDGES)*texel/slope);
        }
        if !skip {
            var c0=a;var c1=b;
            if !ring {
                let at=vec2<i32>(floor(x-vec2<f32>(0.5)));
                c0=max(at,a);c1=min(at+vec2<i32>(1),b);
            }
            for(var y=c0.y;y<=c1.y;y+=1) {
                for(var cx=c0.x;cx<=c1.x;cx+=1) {
                    vd_texel(vec2<i32>(cx,y),level,1,origin+(vec2<f32>(f32(cx),f32(y))+vec2<f32>(0.5))*texel,texel,lo,hi,margin);
                }
                if vd_full() {return;}
            }
        }
    }
}

fn vd_pixel(id:vec2<u32>)->u32 {
    if VD_SKIP==1u {return 256u;}
    vd_prepare(id);
    if !vd_px.valid || VD_SKIP==2u {return 256u;}
    vd_mask=vec2<u32>(0u);
    vd_edge=false;
    vd_far=vec2<u32>(0u);
    if !vd_px.thin && !vd_facing() {return 0u;}
    // The samples under the receiver's tangent plane (vd_facing): an edge pixel keeps them.
    let facing=vd_mask;
    if vd_px.level!=VSM_NONE && VD_SKIP!=3u {
        vd_pl=VSM_NONE;
        vd_single_page=false;
        vd_all_missing=false;
        let ceil_info=vd_ceiling();
        if ceil_info.height>0.0 || !ceil_info.fine_clear {
            let margin=VD_BIAS*vsm_texel(vd_px.level);
            if VD_HARD_EDGES && !ceil_info.fine_clear {vd_edge_test(margin);}
            vd_map(ceil_info.height);
            if vd_edge {
                atomicAdd(&vd_edge_count[0],1u);
                if VD_EDGE_SHOW {return 0u;}
                vd_mask=facing|vd_far|vd_edge_triangles(margin);
            }
        }
    }
    // 64 samples to the 0..256 count the shading programs read.
    return 4u*(64u-countOneBits(vd_mask.x)-countOneBits(vd_mask.y));
}
// ---- Answer reuse (virtual_shadow_gpu.rs `reuse_on`) ----
// The sun's answer at a world point does not depend on the camera. Per pixel and frame the
// history holds the answer (bits 0..8), how many walks in a row gave that same fully lit or
// fully shadowed answer (bits 9..15; 0 for a partial one or a coarser level's stand-in while a
// page arrives) and the point's clip w (bits 16..31, f16), in two halves ping-ponged by frame.
// A pixel whose point was on screen last frame at the same depth, out of every moved caster's
// reach (vd_near_mover), whose own and 3x3 neighbours' answers there are one class settled over
// VD_REUSE_WALKS walks, keeps it without a walk: only penumbrae, edges, disocclusions, the
// moving casters' shadows and classes the receiver jitter still moves walk. While the camera
// moves every trace tile still walks one frame in VD_REUSE_REFRESH, so an answer that should change
// is found within that many frames; on frames where nothing changed none need to.
override VD_REUSE_WALKS:u32=4u;
override VD_REUSE_REFRESH:u32=16u;
@group(0) @binding(63) var<storage,read_write> vd_history:array<u32>;
// Whether a moved caster (vsm.rects) can have changed point `world`'s answer: a column part at
// height t reaches it only from within slope * t, and a band's columns and their jitter add up
// to that again; t is at most the rectangle's top over the point, and a rectangle whose top is
// under the point neither shadows it nor holds it. Each mover's own rectangle, so movers far
// apart keep the receivers between them reusable; a point on a mover (its surface moved under
// a still camera) always walks.
fn vd_near_mover(world:vec3<f32>,id:vec2<u32>)->bool {
    if vsm.counts.w==0u {return false;}
    let p=vsm_light(world);
    let level=vd_level_at(textureLoad(vsm_level_in,vec2<i32>(id),0).x,world,id);
    let pad=select(2.0*vsm_texel(min(level,vsm.counts.x-1u)),0.0,level==VSM_NONE);
    for(var i=0u;i<vsm.counts.w;i+=1u) {
        let top=vd.tops[i>>2u][i&3u];
        if p.z>top+pad {continue;}
        let grow=vec2<f32>(2.0*vd_slope()*max(top-p.z,0.0)+pad);
        let r=vsm.rects[i];
        if all(p.xy>=r.xy-grow) && all(p.xy<=r.zw+grow) {return true;}
    }
    return false;
}
fn vd_walks(h:u32)->u32 {return (h>>9u)&127u;}
fn vd_depth(h:u32)->f32 {return unpack2x16float(h>>16u).x;}
// The settled class of the 3x3 around `at` in the previous half, or VSM_NONE.
fn vd_settled(at:vec2<u32>,size:vec2<u32>,base:u32)->u32 {
    let answer=vd_history[base+at.y*size.x+at.x]&0x1ffu;
    let lo=vec2<u32>(max(vec2<i32>(at)-vec2<i32>(1),vec2<i32>(0)));
    let hi=min(at+vec2<u32>(1u),size-vec2<u32>(1u));
    for(var y=lo.y;y<=hi.y;y+=1u) {
        for(var x=lo.x;x<=hi.x;x+=1u) {
            let h=vd_history[base+y*size.x+x];
            if (h&0x1ffu)!=answer || vd_walks(h)<VD_REUSE_WALKS {return VSM_NONE;}
        }
    }
    return answer;
}
@compute @workgroup_size(8,4) fn vd_lookup(@builtin(workgroup_id) group:vec3<u32>,@builtin(local_invocation_id) local:vec3<u32>) {
    let size=textureDimensions(vsm_world);
    let id=group.xy*VSM_TRACE_TILE+local.xy;
    if any(id>=size) || textureLoad(vsm_tiles,group.xy,0).x==0u {return;}
    let pixels=size.x*size.y;
    let write=vd.reuse.z*pixels+id.y*size.x+id.x;
    let read=(1u-vd.reuse.z)*pixels;
    let hit=textureLoad(vsm_hit,vec2<i32>(id),0).x!=0u;
    let world=textureLoad(vsm_world,vec2<i32>(id),0).xyz;
    let depth=(vd.clip*vec4<f32>(world,1.0)).w;
    let depth_bits=pack2x16float(vec2<f32>(select(0.0,depth,hit),0.0))<<16u;
    // The point's history last frame: its pixel then, when on screen at the same depth.
    var before=0u;
    var at=vec2<u32>(VSM_NONE);
    if vd.reuse.x!=0u && hit {
        if vd.reuse.x==2u {at=id;}
        else {
            let c=vd.previous*vec4<f32>(world,1.0);
            if c.w>0.0 {
                let f=(c.xy/c.w*vec2<f32>(0.5,-0.5)+vec2<f32>(0.5))*vec2<f32>(size);
                if all(f>=vec2<f32>(0.0)) && all(f<vec2<f32>(size)) {
                    let q=vec2<u32>(f);
                    let h=vd_history[read+q.y*size.x+q.x];
                    if abs(vd_depth(h)-c.w)<=0.02*c.w {at=q;}
                }
            }
            if at.x!=VSM_NONE && vd_near_mover(world,id) {at=vec2<u32>(VSM_NONE);if VD_COUNTS {atomicAdd(&vd_edge_count[2],1u);}}
        }
        if at.x!=VSM_NONE {
            before=vd_history[read+at.y*size.x+at.x];
            // Per trace tile (one wave): a wave runs as long as its slowest pixel, so a refresh
            // spread over the pixels of every tile would keep every wave walking.
            let refresh=vd.reuse.x==1u && (vd_hash(group.x+group.y*0x10000u)+u32(vd.size.z))%VD_REUSE_REFRESH==0u;
            let kept=select(vd_settled(at,size,read),VSM_NONE,refresh);
            if kept!=VSM_NONE {
                textureStore(vsm_output,vec2<i32>(id),vec4<u32>(kept));
                if VD_COUNTS {atomicAdd(&vd_edge_count[1],1u);}
                vd_history[write]=depth_bits|(before&0xffffu);
                return;
            }
        }
    }
    let answer=vd_pixel(id);
    textureStore(vsm_output,vec2<i32>(id),vec4<u32>(answer));
    if VD_COUNTS {atomicAdd(&vd_edge_count[3],1u);}
    // A walk extends the settled count of the same class; a coarser level standing in for an
    // arriving page never settles.
    var walks=0u;
    if (answer==0u || answer==256u) && !vd_px.stand_in {
        walks=select(1u,min(vd_walks(before)+1u,127u),(before&0x1ffu)==answer && vd_walks(before)!=0u);
    }
    vd_history[write]=depth_bits|(walks<<9u)|answer;
}

// ---- Slice 4: 1-SPP SIGMA 1D Clipmap Ray March (vd_sigma_lookup) ----
// Replaces the 2D (2*VD_R+1)^2 = 225-texel disk mask sweep with a 1D 2D-DDA ray walk along
// 1 spatiotemporal blue-noise sun disk direction (4 stratified on cuts) through the cached
// clipmap levels and max-mips, outputting pack2x16float(vec2(vis, pen_world)) into vsm_output
// for the shared SIGMA denoiser (shaders/sun_sigma.wgsl).
const VD_SIGMA_SKIP:u32=0xffffffffu;

fn vd_sigma_disk_sample(pixel:vec2<u32>,frame:u32,sample_idx:u32,sample_count:u32)->vec2<f32> {
    let fp=vec2<f32>(pixel);
    let ign=fract(52.9829189*fract(dot(fp,vec2<f32>(0.06711056,0.00583715))));
    let h=vd_hash(pixel.x^(pixel.y*1664525u)^0x9e3779b9u);
    let j2=f32(h>>8u)*(1.0/16777216.0);
    let idx=f32(frame&1023u)*f32(sample_count)+f32(sample_idx);
    let u=fract(vec2<f32>(ign,j2)+idx*vec2<f32>(0.7548776662466927,0.5698402909980532));
    let r_u=select(u.x,(f32(sample_idx)+u.x)/f32(sample_count),sample_count>1u);
    let r=sqrt(max(r_u,0.0));
    let phi=6.283185307179586*u.y;
    return vec2<f32>(r*cos(phi),r*sin(phi));
}

fn vd_sigma_test_texel(cell:vec2<i32>,level:u32,texel:f32,origin:vec2<f32>,t_enter:f32,t_exit:f32,margin:f32)->f32 {
    let i=vsm_index(cell,level);
    if i==VSM_NONE {return -1.0;}
    let top=vsm_top_words[i];
    if top.x==0u {return -1.0;}
    let height=vsm_height(top);
    let t_top=height-vd_px.p.z;
    if t_top<=t_enter {return -1.0;}
    let c=origin+(vec2<f32>(cell)+vec2<f32>(0.5))*texel;
    if !vd_above(vec3<f32>(c,height),margin) {return -1.0;}
    let bits=vsm.misc.x;
    var t_bot=t_top-VD_THICK*texel;
    var peel=vec2<u32>(0u);
    var peel_loaded=false;
    if t_exit<t_bot {
        peel=vsm_peel_words[i];
        peel_loaded=true;
        if VD_PEEL && peel.x!=0u && (peel.x>>bits==top.x>>bits || (peel.y&1u)!=0u) {
            t_bot=min(t_bot,vsm_height(peel)-vd_px.p.z);
        } else {
            let side=i32(vsm.counts.y*VSM_PAGE);
            let placement=top.x>>bits;
            for(var k=0u;k<4u;k+=1u) {
                let off=vec2<i32>(select(select(0,1,k==0u),-1,k==1u),select(select(0,1,k==2u),-1,k==3u));
                let nc=cell+off;
                if any(nc<vec2<i32>(0)) || any(nc>=vec2<i32>(side)) {continue;}
                let ni=vsm_index(nc,level);
                if ni==VSM_NONE {continue;}
                let nw=vsm_top_words[ni];
                if nw.x!=0u && nw.x>>bits==placement {
                    t_bot=min(t_bot,vsm_height(nw)-vd_px.p.z-0.5*texel);
                }
            }
        }
    }
    if t_exit>=t_bot && t_enter<=t_top {
        return max(clamp(0.5*(max(t_enter,t_bot)+min(t_exit,t_top)),t_enter,t_top),1e-4);
    }
    if VD_PEEL2 {
        if !peel_loaded {peel=vsm_peel_words[i];}
        if peel.x!=0u && peel.x>>bits!=top.x>>bits && (peel.y&1u)==0u {
            let h2=vsm_height(peel);
            let t2=h2-vd_px.p.z;
            if t2>t_enter && t_exit>=t2-VD_THICK*texel && vd_above(vec3<f32>(c,h2),margin) {
                return max(min(t2,t_exit),1e-4);
            }
        }
    }
    return -1.0;
}

fn vd_sigma_trace_ray(d_xy:vec2<f32>,ceiling:f32,margin:f32)->f32 {
    if !vd_px.thin && dot(vd_px.normal,vec3<f32>(d_xy,1.0))<=0.0 {return 0.0;}
    let p=vd_px.p;
    let side=i32(vsm.counts.y*VSM_PAGE);
    let last=vsm.counts.x-1u;

    for(var band_level=vd_px.level;band_level<=last;band_level+=1u) {
        let lo=select(0.0,vd_band(band_level-1u),band_level>vd_px.level);
        if lo>=ceiling {break;}
        let hi=min(ceiling,vd_band(band_level));
        if hi<=lo {continue;}

        var level=band_level;
        var texel=vsm_texel(level);
        var origin=vsm.levels[level].origin.xy;
        var q0=(p.xy+d_xy*lo-origin)/texel;
        var q1=(p.xy+d_xy*hi-origin)/texel;
        var seg_lo=max(min(vec2<i32>(floor(q0)),vec2<i32>(floor(q1))),vec2<i32>(0));
        var seg_hi=min(max(vec2<i32>(floor(q0)),vec2<i32>(floor(q1))),vec2<i32>(side-1));
        var skip=any(seg_hi<seg_lo);

        if !skip && vsm_sparse() {
            vd_cache_pages(level,max(seg_lo-vec2<i32>(1),vec2<i32>(0)),min(seg_hi+vec2<i32>(1),vec2<i32>(side-1)));
            if vd_any_missing {
                var fb=level+1u;
                var found=false;
                while fb<=last {
                    let ft=vsm_texel(fb);
                    let fo=vsm.levels[fb].origin.xy;
                    let fq0=(p.xy+d_xy*lo-fo)/ft;
                    let fq1=(p.xy+d_xy*hi-fo)/ft;
                    let flo=max(min(vec2<i32>(floor(fq0)),vec2<i32>(floor(fq1))),vec2<i32>(0));
                    let fhi=min(max(vec2<i32>(floor(fq0)),vec2<i32>(floor(fq1))),vec2<i32>(side-1));
                    if all(flo<=fhi) {
                        vd_cache_pages(fb,max(flo-vec2<i32>(1),vec2<i32>(0)),min(fhi+vec2<i32>(1),vec2<i32>(side-1)));
                        if !vd_any_missing {
                            level=fb;texel=ft;origin=fo;q0=fq0;q1=fq1;seg_lo=flo;seg_hi=fhi;found=true;break;
                        }
                    }
                    fb+=1u;
                }
                if !found {skip=true;}
            }
        }
        if !skip && (seg_hi.x-seg_lo.x)+(seg_hi.y-seg_lo.y)>=2 {
            if vd_mip_max(level,seg_lo,seg_hi)-p.z<=lo {skip=true;}
        }
        if skip {continue;}

        var cell=vec2<i32>(floor(q0));
        let end_cell=vec2<i32>(floor(q1));
        let dir_t=d_xy/texel;
        let step_i=vec2<i32>(select(-1,1,dir_t.x>=0.0),select(-1,1,dir_t.y>=0.0));
        let inv_d=vec2<f32>(
            select(1e30,1.0/abs(dir_t.x),abs(dir_t.x)>1e-8),
            select(1e30,1.0/abs(dir_t.y),abs(dir_t.y)>1e-8),
        );
        let next_b=vec2<f32>(
            select(f32(cell.x),f32(cell.x+1),dir_t.x>=0.0),
            select(f32(cell.y),f32(cell.y+1),dir_t.y>=0.0),
        );
        var t_next=vec2<f32>(
            select(1e30,lo+abs(next_b.x-q0.x)*inv_d.x,abs(dir_t.x)>1e-8),
            select(1e30,lo+abs(next_b.y-q0.y)*inv_d.y,abs(dir_t.y)>1e-8),
        );
        var t_cur=lo;
        for(var step_n=0u;step_n<18u;step_n+=1u) {
            let t_exit=min(min(t_next.x,t_next.y),hi);
            if all(cell>=vec2<i32>(0)) && all(cell<vec2<i32>(side)) {
                let hit_t=vd_sigma_test_texel(cell,level,texel,origin,t_cur,t_exit,margin);
                if hit_t>=0.0 {return hit_t;}
            }
            if all(cell==end_cell) || t_exit>=hi {break;}
            t_cur=t_exit;
            if t_next.x<=t_next.y {
                cell.x+=step_i.x;
                t_next.x+=inv_d.x;
            } else {
                cell.y+=step_i.y;
                t_next.y+=inv_d.y;
            }
        }
    }

    // Far occluders above the coarsest level's band: march 1D DDA over max-mip bands.
    let texel_last=vsm_texel(last);
    let origin_last=vsm.levels[last].origin.xy;
    for(var mip=1u;mip<=VD_MIPS;mip+=1u) {
        let cell_size=texel_last*f32(1u<<mip);
        let lo=f32(VD_R)*0.5*cell_size/vd_px.slope;
        if lo>=ceiling {break;}
        let hi=select(min(ceiling,f32(VD_R)*cell_size/vd_px.slope),ceiling,mip==VD_MIPS);
        if hi<=lo {continue;}
        let s=side>>mip;
        let step=i32(1u<<mip);
        let q0=(p.xy+d_xy*lo-origin_last)/cell_size;
        let q1=(p.xy+d_xy*hi-origin_last)/cell_size;
        let a=max(min(vec2<i32>(floor(q0)),vec2<i32>(floor(q1))),vec2<i32>(0));
        let b=min(max(vec2<i32>(floor(q0)),vec2<i32>(floor(q1))),vec2<i32>(s-1));
        if any(b<a) {continue;}
        if vsm_sparse() {
            vd_cache_pages(last,a*step,min((b+vec2<i32>(1))*step-vec2<i32>(1),vec2<i32>(side-1)));
        }
        let base=vsm_mip_base(last,mip);
        var cell=vec2<i32>(floor(q0));
        let end_cell=vec2<i32>(floor(q1));
        let dir_t=d_xy/cell_size;
        let step_i=vec2<i32>(select(-1,1,dir_t.x>=0.0),select(-1,1,dir_t.y>=0.0));
        let inv_d=vec2<f32>(
            select(1e30,1.0/abs(dir_t.x),abs(dir_t.x)>1e-8),
            select(1e30,1.0/abs(dir_t.y),abs(dir_t.y)>1e-8),
        );
        let next_b=vec2<f32>(
            select(f32(cell.x),f32(cell.x+1),dir_t.x>=0.0),
            select(f32(cell.y),f32(cell.y+1),dir_t.y>=0.0),
        );
        var t_next=vec2<f32>(
            select(1e30,lo+abs(next_b.x-q0.x)*inv_d.x,abs(dir_t.x)>1e-8),
            select(1e30,lo+abs(next_b.y-q0.y)*inv_d.y,abs(dir_t.y)>1e-8),
        );
        var t_cur=lo;
        for(var step_n=0u;step_n<16u;step_n+=1u) {
            let t_exit=min(min(t_next.x,t_next.y),hi);
            if all(cell>=vec2<i32>(0)) && all(cell<vec2<i32>(s)) {
                var stored=0.0;
                if vsm_sparse() {stored=vsm_mip_at(last,mip,vec2<u32>(cell<<vec2<u32>(mip)));}
                else {stored=vsm_mips[base+u32(cell.y*s+cell.x)];}
                let h_mip=fma(stored,vsm.depth.z,vsm.depth.x);
                let t_mip=h_mip-p.z;
                if t_mip>t_cur {
                    let at=cell*step+vec2<i32>(step/2);
                    let hit_fine=vd_sigma_test_texel(at,last,texel_last,origin_last,t_cur,t_exit,margin);
                    if hit_fine>=0.0 {return hit_fine;}
                    let c=origin_last+(vec2<f32>(cell)+vec2<f32>(0.5))*cell_size;
                    if t_exit>=t_mip-VD_THICK*cell_size && vd_above(vec3<f32>(c,h_mip),margin) {
                        return max(clamp(0.5*(max(t_cur,t_mip-VD_THICK*cell_size)+min(t_exit,t_mip)),t_cur,t_mip),1e-4);
                    }
                }
            }
            if all(cell==end_cell) || t_exit>=hi {break;}
            t_cur=t_exit;
            if t_next.x<=t_next.y {
                cell.x+=step_i.x;
                t_next.x+=inv_d.x;
            } else {
                cell.y+=step_i.y;
                t_next.y+=inv_d.y;
            }
        }
    }
    return -1.0;
}

@compute @workgroup_size(8,4) fn vd_sigma_lookup(@builtin(workgroup_id) group:vec3<u32>,@builtin(local_invocation_id) local:vec3<u32>) {
    let size=textureDimensions(vsm_world);
    let id=group.xy*VSM_TRACE_TILE+local.xy;
    if any(id>=size) {return;}
    let p=vec2<i32>(id);
    if textureLoad(vsm_tiles,group.xy,0).x==0u {
        textureStore(vsm_output,p,vec4<u32>(VD_SIGMA_SKIP));
        return;
    }
    let rec=textureLoad(vsm_hit,p,0);
    let nrm=textureLoad(vsm_normal,p,0);
    if rec.x==0u || nrm.w==0.0 {
        textureStore(vsm_output,p,vec4<u32>(VD_SIGMA_SKIP));
        return;
    }
    vd_prepare(id);
    if !vd_px.valid || vd_px.level==VSM_NONE {
        textureStore(vsm_output,p,vec4<u32>(pack2x16float(vec2<f32>(1.0,-1.0))));
        return;
    }
    if !vd_px.thin {
        let n=vd_px.normal;
        let c=n.z+dot(n.xy,vd_px.centre);
        let reach=length(n.xy)*vd_px.radius;
        if c<=-reach {
            textureStore(vsm_output,p,vec4<u32>(pack2x16float(vec2<f32>(0.0,0.0))));
            return;
        }
    }
    vd_pl=VSM_NONE;
    vd_single_page=false;
    vd_all_missing=false;
    let ceil_info=vd_ceiling();
    if ceil_info.height<=0.0 && ceil_info.fine_clear {
        textureStore(vsm_output,p,vec4<u32>(pack2x16float(vec2<f32>(1.0,-1.0))));
        return;
    }
    let margin=VD_BIAS*vsm_texel(vd_px.level);
    let frame=u32(vd.size.z);
    let sample_count=select(1u,4u,vd.size.w<1.0);
    var vis_sum=0.0;
    var min_hit_t=1e30;
    var any_hit=false;
    for(var s=0u;s<sample_count;s+=1u) {
        let g=vd_sigma_disk_sample(id,frame,s,sample_count);
        let d_xy=vd_px.centre+g*vd_px.radius;
        let hit_t=vd_sigma_trace_ray(d_xy,ceil_info.height,margin);
        if hit_t>=0.0 {
            min_hit_t=min(min_hit_t,hit_t);
            any_hit=true;
        } else {
            vis_sum+=1.0;
        }
    }
    let vis=vis_sum/f32(sample_count);
    let pen_world=select(-1.0,min(min_hit_t*vd_px.radius,60000.0),any_hit);
    textureStore(vsm_output,p,vec4<u32>(pack2x16float(vec2<f32>(vis,pen_world))));
}
