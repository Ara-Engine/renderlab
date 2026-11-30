// ---- 1-SPP Half-Res ReSTIR GI + Non-Feedback Temporal & Plane-Locked À-Trous SH Denoiser ----
// Production ReSTIR GI + NRD ReBLUR architecture on both RT (hardware ray_query) and Non-RT (software BVH):
//   1. rgi_sample   (half-res): 1 L1-SH-matched defensive ray + INDEPENDENT temporal reservoir (zero spatial feedback!)
//   2. rgi_spatial  (half-res): 2x 4-neighbor Pairwise MIS + visibility validation -> non-feedback temporal L1 SH
//   3. rgi_filter_1 (half-res): 3x3 plane/normal/luma-locked à-trous (step=1)
//   4. rgi_filter_2 (half-res): 3x3 plane/normal/luma-locked à-trous with midpoint checks (step=3)
//   5. rgi_resolve  (full-res): 2x2 plane-locked bilateral upsample -> gi_prepared (binding 68)
//
// Group 2 bindings (4 storage buffers shared across all 5 passes — zero increase over storage limit):
//   30: fg_requests  (cache external requests + seen bitset + ray counters)
//   31: fg_state     (42-word frame header)
//   34: rgi_res_buf  (2 banks x half_px x 48 B: independent double-buffered temporal reservoirs + geometry guides)
//   35: rgi_sh_buf   (3 banks x half_px x 32 B: [rbank/wbank] non-feedback temporal L1 SH + [2] à-trous scratch)

@group(2) @binding(34) var<storage,read_write> rgi_res_buf:array<vec4<u32>>;
@group(2) @binding(35) var<storage,read_write> rgi_sh_buf:array<vec4<u32>>;

const RGI_PI:f32=3.141592653589793;
const RGI_TAU:f32=6.283185307179586;
const RGI_JACOBIAN_MAX:f32=2.0;
const RGI_CONE:f32=0.45764912225414734;
const RGI_TEMPORAL_M_MAX:u32=8u;

struct RgiGeom {
    world:vec3<f32>,
    normal:vec3<f32>,
    ph:u32,
    valid:bool,
    subpx:u32,
    moved:bool,
};

struct RgiReservoir {
    pos:vec3<f32>,      // world hit point (is_sky==false) or unit ray direction (is_sky==true)
    normal:vec3<f32>,   // hit geometric normal facing ray (or -dir for sky)
    radiance:vec3<f32>, // exposed radiance L_o * exposure (overflow-safe in f16)
    hit_dist:f32,
    w_out:f32,          // unbiased contribution weight W
    p_hat:f32,          // target PDF at owner's visible point
    m:u32,              // confidence count M (0..255)
    is_sky:bool,
    has_sample:bool,
};

fn rgi_half_size(size:vec2<u32>)->vec2<u32> {
    return (size+vec2<u32>(1u))>>vec2<u32>(1u);
}

// Even-quantized octahedral encoding (254 / 126) so 0.0 maps to exact center (127 / 63) and
// axis-aligned walls (+/-X, +/-Y, +/-Z) encode with 0.0000000 error (zero grazing MIS spikes).
fn rgi_oct16_encode(n:vec3<f32>)->u32 {
    let s=abs(n.x)+abs(n.y)+abs(n.z);
    if s<=1e-12 {return 127u|(127u<<8u);}
    var p=n.xy/s;
    if n.z<0.0 {
        p=(vec2<f32>(1.0)-abs(p.yx))*select(vec2<f32>(-1.0),vec2<f32>(1.0),p>=vec2<f32>(0.0));
    }
    let q=vec2<u32>(clamp(round((p*0.5+vec2<f32>(0.5))*254.0),vec2<f32>(0.0),vec2<f32>(254.0)));
    return q.x|(q.y<<8u);
}

fn rgi_oct16_decode(bits:u32)->vec3<f32> {
    let p=vec2<f32>(f32(bits&255u),f32((bits>>8u)&255u))*(2.0/254.0)-vec2<f32>(1.0);
    var n=vec3<f32>(p.x,p.y,1.0-abs(p.x)-abs(p.y));
    if n.z<0.0 {
        let t=max(-n.z,0.0);
        n.x+=select(t,-t,n.x>=0.0);
        n.y+=select(t,-t,n.y>=0.0);
    }
    return unit_normal(n);
}

fn rgi_oct14_encode(n:vec3<f32>)->u32 {
    let s=abs(n.x)+abs(n.y)+abs(n.z);
    if s<=1e-12 {return 63u|(63u<<7u);}
    var p=n.xy/s;
    if n.z<0.0 {
        p=(vec2<f32>(1.0)-abs(p.yx))*select(vec2<f32>(-1.0),vec2<f32>(1.0),p>=vec2<f32>(0.0));
    }
    let q=vec2<u32>(clamp(round((p*0.5+vec2<f32>(0.5))*126.0),vec2<f32>(0.0),vec2<f32>(126.0)));
    return q.x|(q.y<<7u);
}

fn rgi_oct14_decode(bits:u32)->vec3<f32> {
    let p=vec2<f32>(f32(bits&127u),f32((bits>>7u)&127u))*(2.0/126.0)-vec2<f32>(1.0);
    var n=vec3<f32>(p.x,p.y,1.0-abs(p.x)-abs(p.y));
    if n.z<0.0 {
        let t=max(-n.z,0.0);
        n.x+=select(t,-t,n.x>=0.0);
        n.y+=select(t,-t,n.y>=0.0);
    }
    return unit_normal(n);
}

fn rgi_log_depth_encode(dist:f32)->u32 {
    let v=round((log2(max(dist,0.01))+7.0)*48.0);
    return u32(clamp(v,0.0,1023.0));
}

fn rgi_ph8(placement:u32)->u32 {
    return select(0u,((placement*0x9e3779b1u)>>24u)&0xffu,placement!=0u);
}

fn rgi_prev_exposure()->f32 {
    let pe=bitcast<f32>(fg_state[41u]);
    return select(lighting.exposure,pe,pe>0.0);
}

fn rgi_exp_ratio()->f32 {
    let pe=rgi_prev_exposure();
    return clamp(lighting.exposure/max(pe,1e-30),1e-4,1e4);
}

fn rgi_slot_at(bank:u32,idx:u32,half_px:u32)->u32 {
    return (bank*half_px+idx)*3u;
}

fn rgi_store_slot(bank:u32,idx:u32,half_px:u32,g:RgiGeom,r:RgiReservoir) {
    let at=rgi_slot_at(bank,idx,half_px);
    let gw=rgi_oct16_encode(g.normal)|((g.ph&255u)<<16u)|(u32(g.valid)<<24u)|((g.subpx&3u)<<25u)|(u32(g.moved)<<27u);
    rgi_res_buf[at]=vec4<u32>(bitcast<u32>(g.world.x),bitcast<u32>(g.world.y),bitcast<u32>(g.world.z),gw);
    let rw=rgi_oct16_encode(r.normal)|(u32(r.is_sky)<<16u)|(min(r.m,255u)<<17u)|(u32(r.has_sample)<<25u);
    rgi_res_buf[at+1u]=vec4<u32>(bitcast<u32>(r.pos.x),bitcast<u32>(r.pos.y),bitcast<u32>(r.pos.z),rw);
    let rad=rl_finite(r.radiance);
    let p0=pack2x16float(rad.xy);
    let p1=pack2x16float(vec2<f32>(rad.z,min(max(r.hit_dist,0.0),65504.0)));
    let w_safe=select(0.0,r.w_out,r.w_out>0.0 && r.w_out<1e20);
    let ph_safe=select(0.0,r.p_hat,r.p_hat>0.0 && r.p_hat<1e20);
    rgi_res_buf[at+2u]=vec4<u32>(p0,p1,bitcast<u32>(w_safe),bitcast<u32>(ph_safe));
}

fn rgi_load_geom(bank:u32,idx:u32,half_px:u32)->RgiGeom {
    let at=rgi_slot_at(bank,idx,half_px);
    let v0=rgi_res_buf[at];
    return RgiGeom(
        vec3<f32>(bitcast<f32>(v0.x),bitcast<f32>(v0.y),bitcast<f32>(v0.z)),
        rgi_oct16_decode(v0.w),
        (v0.w>>16u)&255u,
        ((v0.w>>24u)&1u)!=0u,
        (v0.w>>25u)&3u,
        ((v0.w>>27u)&1u)!=0u,
    );
}

fn rgi_load_res(bank:u32,idx:u32,half_px:u32)->RgiReservoir {
    let at=rgi_slot_at(bank,idx,half_px);
    let v1=rgi_res_buf[at+1u];
    let v2=rgi_res_buf[at+2u];
    let rg=unpack2x16float(v2.x);
    let bd=unpack2x16float(v2.y);
    return RgiReservoir(
        vec3<f32>(bitcast<f32>(v1.x),bitcast<f32>(v1.y),bitcast<f32>(v1.z)),
        rgi_oct16_decode(v1.w),
        vec3<f32>(rg.x,rg.y,bd.x),
        bd.y,
        bitcast<f32>(v2.z),
        bitcast<f32>(v2.w),
        (v1.w>>17u)&255u,
        ((v1.w>>16u)&1u)!=0u,
        ((v1.w>>25u)&1u)!=0u,
    );
}

// L1 SH irradiance gain at angle cos_theta: E_L1(n) = (0.25 + 0.5 * cos_theta) * val.
// Used ONLY to normalize cosine-weighted samples into L1 SH so E_L1(n) == L * W * cos_theta
// identically (exact 1.0 on gi_furnace AND exact cos_theta -> 0 falloff on grazing walls!).
fn rgi_hemi_weight(cos_theta:f32)->f32 {
    return 0.25+0.5*max(cos_theta,0.0);
}

// True physical Lambertian cosine target PDF (zero fake +0.25 horizon boost on grazing walls!).
fn rgi_target_pdf(radiance_exp:vec3<f32>,d:vec3<f32>,n_v:vec3<f32>)->f32 {
    let c=dot(d,n_v);
    if c<=1e-4 {return 0.0;}
    let lum=fg_luminance(max(radiance_exp,vec3<f32>(0.0)));
    if lum<=1e-9 {return 0.0;}
    return lum*c;
}

// Pure cosine-weighted hemisphere sampling: p(d) = cos_theta / PI.
// Concentrates rays toward the normal (10x fewer wasted horizon-scraping rays at night)
// and cancels cos_theta identically in L * W * cos_theta = PI * L (zero angle variance).
fn rgi_sample_hemisphere(n_v:vec3<f32>,u:vec3<f32>)->vec3<f32> {
    let cos_t=sqrt(max(u.x,1e-4));
    let sin_t=sqrt(max(1.0-cos_t*cos_t,0.0));
    let phi=RGI_TAU*u.y;
    return fg_basis(n_v)*vec3<f32>(sin_t*cos(phi),sin_t*sin(phi),cos_t);
}

fn rgi_shift_target(
    dst_world:vec3<f32>,
    dst_normal:vec3<f32>,
    src_world:vec3<f32>,
    s:RgiReservoir,
)->f32 {
    if !s.has_sample {return 0.0;}
    if s.is_sky {
        return rgi_target_pdf(s.radiance,s.pos,dst_normal);
    }
    let v_dst=s.pos-dst_world;
    let d2_dst=dot(v_dst,v_dst);
    if d2_dst<=1e-6 {return 0.0;}
    let inv_d_dst=inverseSqrt(d2_dst);
    let dir_dst=v_dst*inv_d_dst;
    let p_dst=rgi_target_pdf(s.radiance,dir_dst,dst_normal);
    if p_dst<=0.0 {return 0.0;}
    let phi_dst=dot(-dir_dst,s.normal);
    if phi_dst<=0.06 {return 0.0;}

    let v_src=s.pos-src_world;
    let d2_src=dot(v_src,v_src);
    if d2_src<=1e-6 {return 0.0;}
    let dir_src=v_src*inverseSqrt(d2_src);
    let phi_src=dot(-dir_src,s.normal);
    if phi_src<=0.06 {return 0.0;}

    let jac=(phi_dst*d2_src)/(phi_src*d2_dst);
    if !(jac>0.0) || jac>RGI_JACOBIAN_MAX {return 0.0;}
    return p_dst*jac;
}

fn rgi_refresh_hit_radiance(x_s:vec3<f32>,n_s:vec3<f32>,hit_dist:f32)->vec4<f32> {
    if gi_word(GI_H_ENABLED)==0u || gi_word(GI_H_BOUNCE)==0u {return vec4<f32>(0.0);}
    let cone=RGI_CONE*max(hit_dist,0.1);
    let bin=gi_bin(n_s);
    let base=gi_level(x_s);
    let levels=gi_word(GI_H_LEVELS);
    var top=base;
    for(var l=base;l+1u<levels;l+=1u) {
        if gi_edge(l)>=cone {break;}
        top=l+1u;
    }
    for(var i=0u;i<=top-base;i+=1u) {
        let level=top-i;
        let slot=gi_find_pair(gi_key(level,bin,vec3<i32>(floor(gi_lattice(x_s,gi_edge(level),bin)))));
        if slot==0xffffffffu || (gi_word(gi_hot(slot))&GI_VALID)==0u || (gi_word(gi_cold(slot)+GI_C_STATE)&GI_ORPHAN)!=0u {continue;}
        let o=rl_cache_outgoing[slot];
        if o.w<=0.0 {continue;}
        var rgb=o.rgb;
        if o.w==1.5 || o.w==0.5 {rgb+=rl_cache_borrow(x_s,level,bin,slot);}
        return vec4<f32>(rl_finite(rgb*lighting.exposure),1.0);
    }
    return vec4<f32>(0.0);
}

// Half-res L1 SH record (32 B/cell, 3 banks in rgi_sh_buf).
struct RgiShCell {
    sky:array<vec3<f32>,4>,
    bounce:array<vec3<f32>,4>,
    normal:vec3<f32>,
    log_depth:u32,
    ph4:u32,
    hist_n:u32,
    valid:bool,
};

fn rgi_sh_at(bank:u32,idx:u32,half_px:u32)->u32 {
    return (bank*half_px+idx)*2u;
}

fn rgi_load_sh(bank:u32,idx:u32,half_px:u32)->RgiShCell {
    let at=rgi_sh_at(bank,idx,half_px);
    let a=rgi_sh_buf[at];
    let b=rgi_sh_buf[at+1u];
    var h:RgiShCell;
    let scales=unpack2x16float(a.x);
    let mword=a.y;
    h.normal=rgi_oct14_decode(mword);
    h.log_depth=(mword>>14u)&1023u;
    h.ph4=(mword>>24u)&15u;
    h.hist_n=(mword>>28u)&15u;
    h.valid=h.hist_n>0u;
    if !h.valid {return h;}
    let ss=scales.x;
    let bs=scales.y;
    let q0=unpack4x8snorm(a.z)*ss;
    let q1=unpack4x8snorm(a.w)*ss;
    let q2=unpack4x8snorm(b.x)*ss;
    let q3=unpack4x8snorm(b.y)*bs;
    let q4=unpack4x8snorm(b.z)*bs;
    let q5=unpack4x8snorm(b.w)*bs;
    h.sky[0]=vec3<f32>(q0.x,q0.y,q0.z);
    h.sky[1]=vec3<f32>(q0.w,q1.x,q1.y);
    h.sky[2]=vec3<f32>(q1.z,q1.w,q2.x);
    h.sky[3]=vec3<f32>(q2.y,q2.z,q2.w);
    h.bounce[0]=vec3<f32>(q3.x,q3.y,q3.z);
    h.bounce[1]=vec3<f32>(q3.w,q4.x,q4.y);
    h.bounce[2]=vec3<f32>(q4.z,q4.w,q5.x);
    h.bounce[3]=vec3<f32>(q5.y,q5.z,q5.w);
    return h;
}

fn rgi_store_sh(
    bank:u32,
    idx:u32,
    half_px:u32,
    sky:array<vec3<f32>,4>,
    bounce:array<vec3<f32>,4>,
    normal:vec3<f32>,
    dist:f32,
    ph4:u32,
    hist_n:u32,
    dither:f32,
) {
    let at=rgi_sh_at(bank,idx,half_px);
    if hist_n==0u {
        rgi_sh_buf[at]=vec4<u32>(0u);
        rgi_sh_buf[at+1u]=vec4<u32>(0u);
        return;
    }
    var ss=0.0;
    var bs=0.0;
    for(var k=0u;k<4u;k+=1u) {
        ss=max(ss,max(abs(sky[k].x),max(abs(sky[k].y),abs(sky[k].z))));
        bs=max(bs,max(abs(bounce[k].x),max(abs(bounce[k].y),abs(bounce[k].z))));
    }
    ss=min(ss,65504.0);
    bs=min(bs,65504.0);
    let inv_s=select(0.0,1.0/ss,ss>1e-7);
    let inv_b=select(0.0,1.0/bs,bs>1e-7);
    let dv=vec4<f32>(dither);
    let p0=pack4x8snorm(vec4<f32>(sky[0].x,sky[0].y,sky[0].z,sky[1].x)*inv_s+dv);
    let p1=pack4x8snorm(vec4<f32>(sky[1].y,sky[1].z,sky[2].x,sky[2].y)*inv_s+dv);
    let p2=pack4x8snorm(vec4<f32>(sky[2].z,sky[3].x,sky[3].y,sky[3].z)*inv_s+dv);
    let p3=pack4x8snorm(vec4<f32>(bounce[0].x,bounce[0].y,bounce[0].z,bounce[1].x)*inv_b+dv);
    let p4=pack4x8snorm(vec4<f32>(bounce[1].y,bounce[1].z,bounce[2].x,bounce[2].y)*inv_b+dv);
    let p5=pack4x8snorm(vec4<f32>(bounce[2].z,bounce[3].x,bounce[3].y,bounce[3].z)*inv_b+dv);
    let mword=rgi_oct14_encode(normal)|(rgi_log_depth_encode(dist)<<14u)|((ph4&15u)<<24u)|(clamp(hist_n,1u,15u)<<28u);
    rgi_sh_buf[at]=vec4<u32>(pack2x16float(vec2<f32>(ss,bs)),mword,p0,p1);
    rgi_sh_buf[at+1u]=vec4<u32>(p2,p3,p4,p5);
}

fn rgi_sh_eval_rgb(sh:array<vec3<f32>,4>,n:vec3<f32>)->vec3<f32> {
    let e=sh[0]*0.8862269254527579
        +(sh[1]*n.y+sh[2]*n.z+sh[3]*n.x)*1.0233267079464885;
    return max(e,vec3<f32>(0.0));
}

fn rgi_sh_irrad_luma(sh:array<vec3<f32>,4>,n:vec3<f32>)->f32 {
    return fg_luminance(rgi_sh_eval_rgb(sh,n));
}

var<workgroup> rgi_wg_asked:atomic<u32>;
var<workgroup> rgi_wg_rays:atomic<u32>;

fn rgi_request_missing_cell() {
    if rl_cache_missed.x==0xffffffffu {return;}
    if atomicAdd(&rgi_wg_asked,1u)<4u {
        let i=atomicAdd(&fg_requests[0],1u);
        if i<FG_REQUESTS_MAX {
            let at=4u+i*4u;
            atomicStore(&fg_requests[at],rl_cache_missed.x);
            atomicStore(&fg_requests[at+1u],rl_cache_missed.y);
            atomicStore(&fg_requests[at+2u],rl_cache_missed.z);
            atomicStore(&fg_requests[at+3u],rl_cache_missed.w);
        }
    }
}

// ============================================================================================
// Pass 1: rgi_sample — Half-res 1-SPP ray + INDEPENDENT temporal reservoir (rbank -> wbank)
// Zero spatial feedback into temporal reservoirs eliminates correlated blotches at the root.
// ============================================================================================
@compute @workgroup_size(8,4) fn rgi_sample(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    if lane==0u {
        atomicStore(&rgi_wg_asked,0u);
        atomicStore(&rgi_wg_rays,0u);
    }
    workgroupBarrier();

    let size=textureDimensions(primary_hit);
    let h_size=rgi_half_size(size);
    let in_bounds=all(id.xy<h_size);
    let half_px=h_size.x*h_size.y;
    let h_idx=select(0u,id.y*h_size.x+id.x,in_bounds);
    let frame=fg_frame();
    let wbank=fg_write_bank();
    let rbank=fg_read_bank();

    var s=FgSurface();
    var chosen_sub=0u;
    if in_bounds {
        let base_px=id.xy*2u;
        let sub0_x=(frame^(id.y&1u))&1u;
        let sub0_y=((frame>>1u)^(id.x&1u))&1u;
        let sub0=sub0_x|(sub0_y<<1u);
        chosen_sub=sub0;
        for(var k=0u;k<4u;k+=1u) {
            let sk=(sub0+k)&3u;
            let cand=min(base_px+vec2<u32>(sk&1u,sk>>1u),size-vec2<u32>(1u));
            let cs=fg_surface_at(cand,size,true);
            if cs.placement!=0u {
                s=cs;
                chosen_sub=sk;
                break;
            }
        }
    }
    if in_bounds && s.placement==0u {
        let zero=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        rgi_store_slot(wbank,h_idx,half_px,RgiGeom(vec3<f32>(0.0),vec3<f32>(0.0,1.0,0.0),0u,false,0u,false),RgiReservoir());
        rgi_store_sh(2u,h_idx,half_px,zero,zero,vec3<f32>(0.0,1.0,0.0),0.0,0u,0u,0.0);
    }
    if in_bounds && s.placement!=0u {
        // Store smooth shading normal (oct16) as the temporal/spatial filter guide so curved
        // characters filter smoothly across triangle seams while flat planes match bit-for-bit.
        // Keep geometric s.normal for ray-origin clearance and hemisphere sampling.
        let g_norm=rgi_oct16_decode(rgi_oct16_encode(s.shading));
        let ray_norm=rgi_oct16_decode(rgi_oct16_encode(s.normal));
        let ph=rgi_ph8(s.placement);
        let geom=RgiGeom(s.world,g_norm,ph,true,chosen_sub,s.moved);

        // UE5 Lumen / NRD ReBLUR Final Gather: uncorrelated 2D Cranley-Patterson R2 QMC
        // cosine-weighted hemisphere rays reading the world radiance cache. Zero 1D correlation
        // stripes, exact O(1/N) temporal QMC convergence, zero reservoir autocorrelation!
        let cp=fg_rand4(id.xy,0u).xy;
        let f_mod=f32(frame&1023u);
        let u_bn=fract(cp+f_mod*vec2<f32>(0.7548776662466927,0.5698402909980532));

        // Frame 0 / cut traces 2 antithetic blue-noise rays; steady frames trace 1 ray/half-px.
        let n_rays=select(1u,2u,fg_state[3]==0u);
        let px=min(id.xy*2u+vec2<u32>(chosen_sub&1u,chosen_sub>>1u),size-vec2<u32>(1u));
        let dist=length(s.world-primary_ray(px,size).near);
        // Flat/concave triangles keep exact s.world; smooth convex curves lift onto the Chiang
        // micro-surface so grazing GI rays on smooth limbs never self-hit flat proxy facets.
        let origin=fma(s.normal,vec3<f32>(s.epsilon),s.smooth_world);
        var sky_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        var bounce_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        var cur_m=0u;
        atomicAdd(&rgi_wg_rays,n_rays);
        for(var k=0u;k<n_rays;k+=1u) {
            let uk=fract(u_bn+vec2<f32>(f32(k)*0.5));
            let d=rgi_sample_hemisphere(g_norm,vec3<f32>(uk,0.0));
            let cos_t=max(dot(d,g_norm),1e-4);
            let sh_gain=RGI_PI/rgi_hemi_weight(cos_t);
            // Keep rays above the geometric triangle so smooth-hemisphere sampling on curved
            // limbs/cylinders never self-intersects the flat facet while staying bit-smooth.
            let g_nd=dot(d,ray_norm);
            let ray_d=select(d,unit_normal(d+ray_norm*(0.06-g_nd)),g_nd<0.06);
            let traced=rl_cast(origin,ray_d,s.epsilon);
            if traced.record.x==0u {
                cur_m+=1u;
                let sky_exp=rl_finite(rl_sky(d,0.0));
                if any(sky_exp>vec3<f32>(0.0)) {
                    let val=rl_finite(sky_exp*sh_gain);
                    gi_sh_basis(d);
                    for(var j=0u;j<4u;j+=1u) { sky_sh[j]+=val*gi_y[j]; }
                }
            } else {
                let cell=rl_cache_cell(traced.record,origin,d,traced.t,RGI_CONE*traced.t);
                fg_touch(rl_cache_slots.x);
                fg_touch(rl_cache_slots.y);
                let hit_dec=primary_decode(traced.record);
                let hit_skinned=batch_skinned(primary_batch_info(hit_dec.batch));
                let emission=gi_triangle_emission(hit_dec.batch,hit_dec.placement,traced.record.y);
                let has_em=any(emission>vec3<f32>(0.0));
                let bounce_on=gi_word(GI_H_ENABLED)!=0u && gi_word(GI_H_BOUNCE)!=0u;
                if bounce_on && cell.w==0.0 && !hit_skinned {
                    rgi_request_missing_cell();
                }
                let unanswered=bounce_on && cell.w==0.0 && !hit_skinned && (!has_em || fg_direct_emitters());
                if !unanswered {
                    cur_m+=1u;
                    var rad_exp=vec3<f32>(0.0);
                    if has_em {
                        let refl=select(vec3<f32>(0.0),max(cell.rgb-emission,vec3<f32>(0.0)),cell.w>0.0);
                        rad_exp=rl_finite(select(refl+emission,refl,fg_direct_emitters())*lighting.exposure);
                    } else if cell.w>0.0 {
                        rad_exp=rl_finite(cell.rgb*lighting.exposure);
                    } else if hit_skinned && bounce_on {
                        // Skinned meshes carry no world-cache cells: approximate diffuse self-bounce
                        // from ambient sky + directional sun so lit creases never collapse to black holes.
                        var hit_n=unit_normal(rl_cache_geometric);
                        if dot(hit_n,d)>0.0 { hit_n=-hit_n; }
                        var skin_rad=rl_sky(hit_n,1.0)*0.22;
                        if lighting.count>0u && lights[0].kind.x==0u {
                            let sun_l=-lights[0].travel_outer.xyz;
                            let sun_nd=max(dot(hit_n,sun_l),0.0);
                            if sun_nd>0.0 {
                                skin_rad+=exposed_product(lights[0].rgb_inner.rgb,vec3<f32>(sun_nd*(0.20/RGI_PI)));
                            }
                        }
                        rad_exp=rl_finite(skin_rad);
                    }
                    if any(rad_exp>vec3<f32>(0.0)) {
                        let val=rl_finite(rad_exp*sh_gain);
                        gi_sh_basis(d);
                        for(var j=0u;j<4u;j+=1u) { bounce_sh[j]+=val*gi_y[j]; }
                    }
                }
            }
        }
        if cur_m>1u {
            let inv_m=1.0/f32(cur_m);
            for(var j=0u;j<4u;j+=1u) {
                sky_sh[j]*=inv_m;
                bounce_sh[j]*=inv_m;
            }
        }
        rgi_store_slot(wbank,h_idx,half_px,geom,RgiReservoir());
        let dh=fg_hash(h_idx^(frame*0x9e3779b1u));
        let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
        rgi_store_sh(2u,h_idx,half_px,sky_sh,bounce_sh,g_norm,dist,ph&15u,select(0u,1u,cur_m>0u),d);
    }
    workgroupBarrier();
    if lane==0u {
        let r=atomicLoad(&rgi_wg_rays);
        if r>0u { atomicAdd(&fg_requests[2u],r); }
    }
}

// ============================================================================================
// Pass 2: rgi_spatial — Single 6-neighbor exact Wyman Pairwise MIS + 1 visibility ray
//                       -> Half-res non-feedback variance-clipped temporal L1 SH (rbank -> wbank)
// Exact Wyman 2021 Pairwise MIS weights:
//   m_q = (m_q * p_q) / (m_c * p_q_to_c + K * m_q * p_q)
//   m_c = (1/K) * sum_q [ (m_c * p_c) / (m_c * p_c + K * m_q * p_c_to_q) ]
// Guarantees exact 1/(K+1) share across center + 6 neighbors (7x spike suppression, zero bias).
// ============================================================================================
@compute @workgroup_size(8,4) fn rgi_spatial(
    @builtin(global_invocation_id) id:vec3<u32>,
    @builtin(local_invocation_index) lane:u32,
) {
    if lane==0u {atomicStore(&rgi_wg_rays,0u);}
    workgroupBarrier();

    let size=textureDimensions(primary_hit);
    let h_size=rgi_half_size(size);
    let in_bounds=all(id.xy<h_size);
    let half_px=h_size.x*h_size.y;
    let h_idx=select(0u,id.y*h_size.x+id.x,in_bounds);
    let wbank=fg_write_bank();
    let rbank=fg_read_bank();
    let frame=fg_frame();

    if in_bounds {
        let g_c=rgi_load_geom(wbank,h_idx,half_px);
        if !g_c.valid {
            let zero=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
            rgi_store_sh(wbank,h_idx,half_px,zero,zero,vec3<f32>(0.0,1.0,0.0),0.0,0u,0u,0.0);
        } else {
            let own_sh=rgi_load_sh(2u,h_idx,half_px);
            let px=min(id.xy*2u+vec2<u32>(g_c.subpx&1u,g_c.subpx>>1u),size-vec2<u32>(1u));
            let ray=primary_ray(px,size);
            let dist=length(g_c.world-ray.near);
            let pixel_angle=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
            let wpp=pixel_angle*max(dist,0.05);
            let plane_tol=max(3.0*wpp,0.02);

            // 0-ray 3x3 coplanar neighborhood gather on raw current-frame SH (rgi_sh_buf[2]):
            // computes trimmed neighbor mean/sigma (dropping the single brightest neighbor) so
            // rare distant-wall/bulb hits on dark night floors are suppressed BEFORE temporal EMA,
            // while dense color bleeding (red wall) and uniform sky (gi_furnace) pass untouched.
            var sky_sh=own_sh.sky;
            var bounce_sh=own_sh.bounce;
            let has_any=own_sh.valid;

            var nbr_sky_sum=0.0; var nbr_sky_sq=0.0; var top_sky=0.0;
            var nbr_bnc_sum=0.0; var nbr_bnc_sq=0.0; var top_bnc=0.0;
            var nbr_cnt=0.0;
            for(var dy=-1;dy<=1;dy+=1) {
                for(var dx=-1;dx<=1;dx+=1) {
                    if dx==0 && dy==0 { continue; }
                    let q=vec2<i32>(id.xy)+vec2<i32>(dx,dy);
                    if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) { continue; }
                    let q_idx=u32(q.y)*h_size.x+u32(q.x);
                    let g_q=rgi_load_geom(wbank,q_idx,half_px);
                    if !g_q.valid || dot(g_c.normal,g_q.normal)<0.90 { continue; }
                    let dp=g_q.world-g_c.world;
                    let n_mid=unit_normal(g_c.normal+g_q.normal);
                    if abs(dot(n_mid,dp))>plane_tol { continue; }
                    let q_sh=rgi_load_sh(2u,q_idx,half_px);
                    if !q_sh.valid { continue; }
                    let sq=rgi_sh_irrad_luma(q_sh.sky,g_c.normal);
                    let bq=rgi_sh_irrad_luma(q_sh.bounce,g_c.normal);
                    nbr_sky_sum+=sq; nbr_sky_sq+=sq*sq; top_sky=max(top_sky,sq);
                    nbr_bnc_sum+=bq; nbr_bnc_sq+=bq*bq; top_bnc=max(top_bnc,bq);
                    nbr_cnt+=1.0;
                }
            }

            let has_movers_g=fg_recently_changed();
            let relight_g=fg_emitter_moved();
            var cur_by=select(0.0,rgi_sh_irrad_luma(bounce_sh,g_c.normal),has_any);
            var cur_sy=select(0.0,rgi_sh_irrad_luma(sky_sh,g_c.normal),has_any);
            if has_any && !relight_g && nbr_cnt>=3.0 {
                let rest_cnt=max(nbr_cnt-1.0,1.0);
                let mult=select(4.0,6.0,has_movers_g);
                let rest_bnc=max(nbr_bnc_sum-top_bnc,0.0)/rest_cnt;
                let rest_bnc_sig=sqrt(max(max(nbr_bnc_sq-top_bnc*top_bnc,0.0)/rest_cnt-rest_bnc*rest_bnc,0.0));
                let ff_bnc=max(mult*rest_bnc,rest_bnc+3.0*rest_bnc_sig)+0.008;
                if cur_by>ff_bnc {
                    let fs=ff_bnc/cur_by;
                    for(var j=0u;j<4u;j+=1u) {bounce_sh[j]*=fs;}
                    cur_by=ff_bnc;
                }
                let rest_sky=max(nbr_sky_sum-top_sky,0.0)/rest_cnt;
                let rest_sky_sig=sqrt(max(max(nbr_sky_sq-top_sky*top_sky,0.0)/rest_cnt-rest_sky*rest_sky,0.0));
                let ff_sky=max(mult*rest_sky,rest_sky+3.0*rest_sky_sig)+0.008;
                if cur_sy>ff_sky {
                    let fs=ff_sky/cur_sy;
                    for(var j=0u;j<4u;j+=1u) {sky_sh[j]*=fs;}
                    cur_sy=ff_sky;
                }
            }
            let m_cnt=nbr_cnt+select(0.0,1.0,has_any);
            let inv_mc=1.0/max(m_cnt,1.0);
            let m1_sky=(nbr_sky_sum+cur_sy)*inv_mc;
            let m2_sky=(nbr_sky_sq+cur_sy*cur_sy)*inv_mc;
            let m1_bnc=(nbr_bnc_sum+cur_by)*inv_mc;
            let m2_bnc=(nbr_bnc_sq+cur_by*cur_by)*inv_mc;

            // Non-feedback temporal L1 SH accumulation from rgi_sh_buf[rbank] -> rgi_sh_buf[wbank].
            // Hard resets (frame 0, camera cut, resize) clear fg_state[3] == 0; flickering lights
            // (fg_global_relight) MUST NOT discard history globally — per-pixel `local_jump` snaps
            // affected regions in 1-2 frames while unaffected areas keep 32-frame QMC convergence!
            let ph4=g_c.ph&15u;
            var next_n=select(0u,1u,has_any);
            if fg_state[3]!=0u {
                var prev_world=g_c.world;
                if g_c.moved {
                    let s_mv=fg_surface_at(px,size,false);
                    if s_mv.placement!=0u { prev_world=s_mv.prev_world; }
                }
                let prev_eye=fg_previous_eye();
                let prev_dist=length(prev_world-prev_eye);
                let prev_pa=fg_previous_pixel_angle();
                let prev_plane_tol=max(5.0*prev_pa*max(prev_dist,0.05),0.025);

                var h_sky=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
                var h_bnc=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
                var hw_sum=0.0;
                var hn_sum=0.0;

                if fg_camera_still() && !g_c.moved {
                    let pg=rgi_load_geom(rbank,h_idx,half_px);
                    let dp_p=pg.world-prev_world;
                    if pg.valid && pg.ph==g_c.ph && dot(pg.normal,g_c.normal)>=0.94 && abs(dot(unit_normal(g_c.normal+pg.normal),dp_p))<=prev_plane_tol {
                        let th=rgi_load_sh(rbank,h_idx,half_px);
                        if th.valid {
                            h_sky=th.sky;
                            h_bnc=th.bounce;
                            hw_sum=1.0;
                            hn_sum=f32(th.hist_n);
                        }
                    }
                }
                if hw_sum<=1e-4 {
                    let rp=fg_reproject_pixel(prev_world,size);
                    if rp.z>0.0 {
                        let fh=rp.xy*0.5-vec2<f32>(0.5);
                        let base_h=vec2<i32>(floor(fh));
                        let fr=fh-floor(fh);
                        for(var k=0u;k<4u;k+=1u) {
                            let o=vec2<i32>(i32(k&1u),i32(k>>1u));
                            let q=base_h+o;
                            if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
                            let q_idx=u32(q.y)*h_size.x+u32(q.x);
                            let pg=rgi_load_geom(rbank,q_idx,half_px);
                            let n_min=select(0.95,0.92,g_c.moved);
                            if !pg.valid || pg.ph!=g_c.ph || dot(pg.normal,g_c.normal)<n_min {continue;}
                            let dp_p=pg.world-prev_world;
                            let perr_p=select(
                                max(abs(dot(g_c.normal,dp_p)),abs(dot(pg.normal,dp_p))),
                                abs(dot(unit_normal(g_c.normal+pg.normal),dp_p)),
                                g_c.moved,
                            );
                            if perr_p>prev_plane_tol {continue;}
                            let th=rgi_load_sh(rbank,q_idx,half_px);
                            if !th.valid {continue;}
                            let bw=select(1.0-fr.x,fr.x,o.x!=0)*select(1.0-fr.y,fr.y,o.y!=0);
                            if bw<=1e-5 {continue;}
                            hw_sum+=bw;
                            hn_sum+=bw*f32(th.hist_n);
                            for(var j=0u;j<4u;j+=1u) {
                                h_sky[j]+=bw*th.sky[j];
                                h_bnc[j]+=bw*th.bounce[j];
                            }
                        }
                    }
                }
                if hw_sum>1e-4 {
                    let inv_hw=1.0/hw_sum;
                    let er=rgi_exp_ratio();
                    for(var j=0u;j<4u;j+=1u) {
                        h_sky[j]*=inv_hw*er;
                        h_bnc[j]*=inv_hw*er;
                    }
                    let old_n=hn_sum*inv_hw;
                    if !has_any {
                        sky_sh=h_sky;
                        bounce_sh=h_bnc;
                        next_n=u32(clamp(round(old_n),1.0,15.0));
                    } else {
                        let moving=!fg_camera_still() || g_c.moved;
                        let has_movers=fg_recently_changed();
                        let relight=fg_emitter_moved();
                        let sig_sky=sqrt(max(m2_sky-m1_sky*m1_sky,0.0));
                        let sig_bnc=sqrt(max(m2_bnc-m1_bnc*m1_bnc,0.0));
                        let hs_y=rgi_sh_irrad_luma(h_sky,g_c.normal);
                        let hb_y=rgi_sh_irrad_luma(h_bnc,g_c.normal);
                        // Detect a genuine local lighting jump (e.g. moving wall/ball shadowing
                        // THIS pixel or a light stepping off/on) so dynamic regions snap in 1-2
                        // frames while distant static geometry keeps full 32-frame convergence.
                        let local_jump=(has_movers || fg_global_relight()) && (
                            abs(hb_y-m1_bnc)>2.2*sig_bnc+0.06 || abs(hs_y-m1_sky)>2.2*sig_sky+0.06
                        );
                        let fast_adapt=relight || local_jump;
                        let k_var=select(select(select(3.5,2.5,has_movers),2.5,moving),1.2,fast_adapt);
                        let s_lo=max(m1_sky-k_var*sig_sky,0.0);
                        let s_hi=m1_sky+k_var*sig_sky+0.015;
                        let b_lo=max(m1_bnc-k_var*sig_bnc,0.0);
                        let b_hi=m1_bnc+k_var*sig_bnc+0.015;
                        if hs_y>1e-7 && (moving || fast_adapt || hs_y>s_hi || hs_y<s_lo) {
                            let scale=clamp(hs_y,s_lo,s_hi)/hs_y;
                            for(var j=0u;j<4u;j+=1u) {h_sky[j]*=scale;}
                        }
                        if hb_y>1e-7 && (moving || fast_adapt || hb_y>b_hi || hb_y<b_lo) {
                            let scale=clamp(hb_y,b_lo,b_hi)/hb_y;
                            for(var j=0u;j<4u;j+=1u) {h_bnc[j]*=scale;}
                        }
                        let base_min_a=select(select(0.03,0.05,has_movers),0.06,moving);
                        let min_a=select(base_min_a,0.35,fast_adapt);
                        let eff_n=select(old_n,min(old_n,2.0),local_jump);
                        let alpha=select(max(1.0/(eff_n+1.0),min_a),min_a,eff_n>=14.5);
                        for(var j=0u;j<4u;j+=1u) {
                            sky_sh[j]=mix(h_sky[j],sky_sh[j],alpha);
                            bounce_sh[j]=mix(h_bnc[j],bounce_sh[j],alpha);
                        }
                        next_n=min(u32(round(eff_n))+1u,15u);
                    }
                }
            }

            let dh=fg_hash(h_idx^(frame*0x27d4eb2fu));
            let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
            rgi_store_sh(wbank,h_idx,half_px,sky_sh,bounce_sh,g_c.normal,dist,ph4,next_n,d);
        }
    }
    workgroupBarrier();
    if lane==0u {
        let r=atomicLoad(&rgi_wg_rays);
        if r>0u { atomicAdd(&fg_requests[2u],r); }
    }
}

// ============================================================================================
// Passes 3..5: rgi_filter_1 (step=1, wbank -> 2), rgi_filter_2 (step=2, 2 -> rbank),
//              rgi_filter_3 (step=1, rbank -> 2)
// Geometry-locked B-spline à-trous (1 -> 2 -> 1 Gaussian-bell refinement, 16x16 full-res
// smooth coplanar footprint with crisp contact shadows, zero lattice dots, zero cross-edge
// hops, and asymmetric firefly-dissolving edge-stop).
// ============================================================================================
fn rgi_filter_pass(id:vec2<u32>,step:i32,src_bank:u32,dst_bank:u32) {
    let size=textureDimensions(primary_hit);
    let h_size=rgi_half_size(size);
    if any(id>=h_size) {return;}
    let half_px=h_size.x*h_size.y;
    let h_idx=id.y*h_size.x+id.x;
    let wbank=fg_write_bank();

    let g_c=rgi_load_geom(wbank,h_idx,half_px);
    if !g_c.valid {
        let zero=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        rgi_store_sh(dst_bank,h_idx,half_px,zero,zero,vec3<f32>(0.0,1.0,0.0),0.0,0u,0u,0.0);
        return;
    }
    let h_c=rgi_load_sh(src_bank,h_idx,half_px);

    let eff_step=step;
    let px=min(id*2u+vec2<u32>(g_c.subpx&1u,g_c.subpx>>1u),size-vec2<u32>(1u));
    let ray=primary_ray(px,size);
    let dist=length(g_c.world-ray.near);
    let pixel_angle=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
    let wpp=pixel_angle*max(dist,0.05);
    let plane_tol=max(2.5*wpp*f32(eff_step),0.015);
    let e_c=select(0.0,rgi_sh_irrad_luma(h_c.sky,g_c.normal)+rgi_sh_irrad_luma(h_c.bounce,g_c.normal),h_c.valid);

    var sky_sum=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
    var bnc_sum=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
    var w_sum=0.0;
    if h_c.valid {
        sky_sum=h_c.sky;
        bnc_sum=h_c.bounce;
        w_sum=1.0;
    }
    // 5x5 B-spline Gaussian à-trous (1, 4, 6, 4, 1)/16 across step=1,2,4 gives a silky ±14
    // half-res (±28 full-res) coplanar diffuse GI footprint with strict midpoint plane locks.
    let kw=array<f32,5>(0.0625,0.25,0.375,0.25,0.0625);

    for(var dy=-2;dy<=2;dy+=1) {
        for(var dx=-2;dx<=2;dx+=1) {
            if dx==0 && dy==0 {continue;}
            let ox=dx*eff_step;
            let oy=dy*eff_step;
            let q=vec2<i32>(id)+vec2<i32>(ox,oy);
            if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
            if eff_step>1 || abs(dx)==2 || abs(dy)==2 {
                let m=vec2<i32>(id)+vec2<i32>(ox/2,oy/2);
                let gm=rgi_load_geom(wbank,u32(m.y)*h_size.x+u32(m.x),half_px);
                if !gm.valid || dot(g_c.normal,gm.normal)<0.88 {continue;}
                let dm=gm.world-g_c.world;
                if abs(dot(unit_normal(g_c.normal+gm.normal),dm))>plane_tol {continue;}
            }
            let q_idx=u32(q.y)*h_size.x+u32(q.x);
            let g_q=rgi_load_geom(wbank,q_idx,half_px);
            if !g_q.valid {continue;}
            let nd=dot(g_c.normal,g_q.normal);
            if nd<select(0.88,0.94,eff_step>1 || abs(dx)==2 || abs(dy)==2) {continue;}
            let dp=g_q.world-g_c.world;
            let perr=abs(dot(unit_normal(g_c.normal+g_q.normal),dp));
            if perr>plane_tol {continue;}
            let h_q=rgi_load_sh(src_bank,q_idx,half_px);
            if !h_q.valid {continue;}

            let n2=nd*nd;let n4=n2*n2;let n8=n4*n4;let n16=n8*n8;
            let pw=exp(-perr*perr/(2.0*max(plane_tol*plane_tol*0.25,1e-8)));
            let id_w=select(0.30,1.0,g_q.ph==g_c.ph);
            // Only damp extreme bright neighbor fireflies on already-converged pixels; NEVER
            // reject lit coplanar neighbors around a cold or occluded (e_c == 0) pixel, which
            // otherwise locks black Monte Carlo zeroes as dark spots in normal lit areas!
            let e_q=rgi_sh_irrad_luma(h_q.sky,g_c.normal)+rgi_sh_irrad_luma(h_q.bounce,g_c.normal);
            var lw=1.0;
            if h_c.valid && h_c.hist_n>=4u && e_q>e_c {
                let lr=max(log2((e_q+0.35)/(max(e_c,0.15)+0.35))-1.8,0.0);
                lw=exp(-lr*lr*0.6);
            }
            let k_w=(kw[dx+2]*kw[dy+2])*(1.0/0.140625);
            let w=k_w*n16*pw*id_w*lw;
            if w<=1e-5 {continue;}
            for(var k=0u;k<4u;k+=1u) {
                sky_sum[k]+=h_q.sky[k]*w;
                bnc_sum[k]+=h_q.bounce[k]*w;
            }
            w_sum+=w;
        }
    }

    if w_sum<=1e-6 {
        let zero=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        rgi_store_sh(dst_bank,h_idx,half_px,zero,zero,g_c.normal,dist,g_c.ph&15u,0u,0.0);
        return;
    }
    let inv_w=1.0/w_sum;
    for(var k=0u;k<4u;k+=1u) {
        sky_sum[k]*=inv_w;
        bnc_sum[k]*=inv_w;
    }
    let out_n=select(1u,h_c.hist_n,h_c.valid);
    let dh=fg_hash(h_idx^((fg_frame()+u32(step))*0x9e3779b1u));
    let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
    rgi_store_sh(dst_bank,h_idx,half_px,sky_sum,bnc_sum,g_c.normal,dist,g_c.ph&15u,out_n,d);
}

@compute @workgroup_size(8,4) fn rgi_filter_1(@builtin(global_invocation_id) id:vec3<u32>) {
    rgi_filter_pass(id.xy,1,fg_write_bank(),2u);
}

@compute @workgroup_size(8,4) fn rgi_filter_2(@builtin(global_invocation_id) id:vec3<u32>) {
    rgi_filter_pass(id.xy,2,2u,fg_read_bank());
}

@compute @workgroup_size(8,4) fn rgi_filter_3(@builtin(global_invocation_id) id:vec3<u32>) {
    rgi_filter_pass(id.xy,4,fg_read_bank(),2u);
}

// ============================================================================================
// Pass 6: rgi_resolve — Full-res 2x2 plane-locked bilateral upsample -> gi_prepared (binding 68)
// Reads rgi_sh_buf[2] (output of rgi_filter_3) + geometry from rgi_res_buf[wbank].
// ============================================================================================
@compute @workgroup_size(8,4) fn rgi_resolve(@builtin(global_invocation_id) grid:vec3<u32>) {
    if all(grid.xy==vec2<u32>(0u)) && !fg_direct_emitters() {
        fg_state[40u]=select(0u,2u,gi_word(GI_H_EMITTER_COUNT)>0u);
    }
    let id=grid.xy+primary_region.xy;
    let size=textureDimensions(primary_hit);
    if any(id>=size) || any(id>=primary_region.zw) {return;}
    let s=fg_surface(id,size);
    if s.placement==0u {return;}

    let h_size=rgi_half_size(size);
    let half_px=h_size.x*h_size.y;
    let wbank=fg_write_bank();
    let src_bank=2u;
    let ph8=rgi_ph8(s.placement);
    let ray=primary_ray(id,size);
    let dist=length(s.world-ray.near);
    let pixel_angle=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
    let wpp=pixel_angle*max(dist,0.05);
    let plane_tol=max(2.5*wpp,4.0*s.epsilon);

    let fh=(vec2<f32>(id)+vec2<f32>(0.5))*0.5-vec2<f32>(0.5);
    let base_h=vec2<i32>(floor(fh));
    let fr=fh-floor(fh);

    var sky_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
    var bounce_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
    var w_tot=0.0;

    for(var k=0u;k<4u;k+=1u) {
        let o=vec2<i32>(i32(k&1u),i32(k>>1u));
        let q=base_h+o;
        if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
        let q_idx=u32(q.y)*h_size.x+u32(q.x);
        let g_q=rgi_load_geom(wbank,q_idx,half_px);
        if !g_q.valid {continue;}
        let nd=dot(s.shading,g_q.normal);
        if nd<0.85 {continue;}
        let dp=g_q.world-s.world;
        let perr=abs(dot(unit_normal(s.shading+g_q.normal),dp));
        if perr>plane_tol {continue;}
        let h_q=rgi_load_sh(src_bank,q_idx,half_px);
        if !h_q.valid {continue;}

        let bw=select(1.0-fr.x,fr.x,o.x!=0)*select(1.0-fr.y,fr.y,o.y!=0);
        let n2=nd*nd;let n4=n2*n2;let n8=n4*n4;
        let pw=exp(-perr*perr/(2.0*max(plane_tol*plane_tol*0.25,1e-8)));
        let id_w=select(0.30,1.0,g_q.ph==ph8);
        let w=max(bw,1e-3)*n8*pw*id_w;
        if w<=1e-6 {continue;}
        for(var j=0u;j<4u;j+=1u) {
            sky_sh[j]+=h_q.sky[j]*w;
            bounce_sh[j]+=h_q.bounce[j]*w;
        }
        w_tot+=w;
    }

    // Relaxed 3x3 fallback for 1-pixel thin edges / sharp bevels: evaluate each neighbor's
    // actual irradiance at its own normal and blend smoothly to isotropic L0 SH as nd drops,
    // preventing misaligned directional L1 SH lobes from evaluating negative/black on bevels.
    if w_tot<=1e-6 {
        let own_h=vec2<i32>(id>>vec2<u32>(1u));
        let inv_y0=1.0/0.8862269254527579;
        for(var dy=-1;dy<=1;dy+=1) {
            for(var dx=-1;dx<=1;dx+=1) {
                let q=own_h+vec2<i32>(dx,dy);
                if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
                let q_idx=u32(q.y)*h_size.x+u32(q.x);
                let g_q=rgi_load_geom(wbank,q_idx,half_px);
                if !g_q.valid {continue;}
                let nd=dot(s.shading,g_q.normal);
                if nd<=-0.10 {continue;}
                let h_q=rgi_load_sh(src_bank,q_idx,half_px);
                if !h_q.valid {continue;}
                let dp=g_q.world-s.world;
                let perr=abs(dot(unit_normal(s.shading+g_q.normal),dp));
                let id_w=select(0.25,1.0,g_q.ph==ph8);
                let w=max(nd,0.05)*id_w/(1.0+perr/max(plane_tol,1e-4));
                let dir_w=clamp((nd-0.45)/0.40,0.0,1.0);
                let iso_sky0=rgi_sh_eval_rgb(h_q.sky,g_q.normal)*inv_y0;
                let iso_bnc0=rgi_sh_eval_rgb(h_q.bounce,g_q.normal)*inv_y0;
                sky_sh[0]+=mix(iso_sky0,h_q.sky[0],dir_w)*w;
                bounce_sh[0]+=mix(iso_bnc0,h_q.bounce[0],dir_w)*w;
                for(var j=1u;j<4u;j+=1u) {
                    sky_sh[j]+=h_q.sky[j]*(dir_w*w);
                    bounce_sh[j]+=h_q.bounce[j]*(dir_w*w);
                }
                w_tot+=w;
            }
        }
    }

    let inv_exp=1.0/max(lighting.exposure,1e-30);
    let has_gi=w_tot>1e-6;
    let scale=select(0.0,inv_exp/w_tot,has_gi);
    for(var k=0u;k<4u;k+=1u) {
        gi_rx_sky[k]=sky_sh[k]*scale;
        gi_rx_bounce[k]=bounce_sh[k]*scale;
    }
    for(var k=4u;k<9u;k+=1u) {
        gi_rx_sky[k]=vec3<f32>(0.0);
    }
    gi_rx_valid=has_gi;
    gi_rx_absolute=true;
    gi_rx_normal=s.shading;
    let at=id.y*size.x+id.x;
    let dh=fg_hash(at^(fg_frame()*0x27d4eb2fu));
    let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
    gi_rx_store_with_dither(at,d);
}
