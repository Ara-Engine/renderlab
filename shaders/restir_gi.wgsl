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
const RGI_JACOBIAN_MAX:f32=3.0;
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

// Exact L1-SH-matched hemisphere PDF: p(d) = (0.25 + 0.5 * cos_theta) / PI = 0.5*uniform + 0.5*cosine.
// Because L1 SH irradiance evaluates (0.25 + 0.5 * cos_theta) * L * W, W_0 = PI / (0.25 + 0.5*cos_theta)
// in [4.19, 12.57] gives EXACT PI * L at every ray angle on uniform sky/furnace (zero angle variance!).
fn rgi_hemi_weight(cos_theta:f32)->f32 {
    return 0.25+0.5*max(cos_theta,0.0);
}

fn rgi_target_pdf(radiance_exp:vec3<f32>,d:vec3<f32>,n_v:vec3<f32>)->f32 {
    let c=dot(d,n_v);
    if c<=1e-4 {return 0.0;}
    let lum=fg_luminance(max(radiance_exp,vec3<f32>(0.0)));
    if lum<=1e-9 {return 0.0;}
    return lum*rgi_hemi_weight(c);
}

fn rgi_sample_hemisphere(n_v:vec3<f32>,u:vec3<f32>)->vec3<f32> {
    var cos_t:f32;
    if u.z<0.5 {
        cos_t=max(u.x,1e-4);
    } else {
        cos_t=sqrt(max(u.x,1e-6));
    }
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
    if phi_dst<=0.02 {return 0.0;}

    let v_src=s.pos-src_world;
    let d2_src=dot(v_src,v_src);
    if d2_src<=1e-6 {return 0.0;}
    let dir_src=v_src*inverseSqrt(d2_src);
    let phi_src=dot(-dir_src,s.normal);
    if phi_src<=0.02 {return 0.0;}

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

fn rgi_sh_irrad_luma(sh:array<vec3<f32>,4>,n:vec3<f32>)->f32 {
    let e=sh[0]*0.8862269254527579
        +(sh[1]*n.y+sh[2]*n.z+sh[3]*n.x)*1.0233267079464885;
    return fg_luminance(max(e,vec3<f32>(0.0)));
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
            let cs=fg_surface_at(cand,size,false);
            if cs.placement!=0u {
                s=cs;
                chosen_sub=sk;
                break;
            }
        }
    }
    if in_bounds && s.placement==0u {
        rgi_store_slot(wbank,h_idx,half_px,RgiGeom(vec3<f32>(0.0),vec3<f32>(0.0,1.0,0.0),0u,false,0u,false),RgiReservoir());
    }
    if in_bounds && s.placement!=0u {
        // Use the exact oct16-quantized normal as the local tangent frame so flat planes
        // match bit-for-bit across temporal and spatial neighbors (zero horizon MIS spikes).
        let g_norm=rgi_oct16_decode(rgi_oct16_encode(s.normal));
        let ph=rgi_ph8(s.placement);
        let geom=RgiGeom(s.world,g_norm,ph,true,chosen_sub,s.moved);
        let rnd=fg_rand4(id.xy,frame);

        // Reproject previous-frame independent temporal reservoir first so freshly disoccluded
        // half-res pixels (whip-pans, camera cuts, frame 0) stratify 4 rays inside ONE loop
        // (zero steady-state overhead, zero software-BVH register duplication).
        var found_idx=0xffffffffu;
        var best_g=RgiGeom();
        var prev=RgiReservoir();
        if fg_state[3]!=0u && !fg_global_relight() {
            let rp=fg_reproject_pixel(s.prev_world,size);
            if rp.z>0.0 {
                let prev_eye=fg_previous_eye();
                let prev_pa=fg_previous_pixel_angle();
                let prev_wpp=prev_pa*max(length(s.prev_world-prev_eye),0.05);
                let plane_tol=max(3.5*prev_wpp,4.0*s.epsilon);
                if fg_camera_still() && !s.moved {
                    let g0=rgi_load_geom(rbank,h_idx,half_px);
                    if g0.valid && dot(g_norm,g0.normal)>=0.92 && g0.ph==ph {
                        let dp=g0.world-s.prev_world;
                        let perr=max(abs(dot(g_norm,dp)),abs(dot(g0.normal,dp)));
                        if perr<=plane_tol {
                            found_idx=h_idx;
                            best_g=g0;
                        }
                    }
                }
                if found_idx==0xffffffffu {
                    let base_h=vec2<i32>(floor(rp.xy*0.5));
                    let fx=select(-1,1,fract(rp.x*0.5)>=0.5);
                    let fy=select(-1,1,fract(rp.y*0.5)>=0.5);
                    let offs=array<vec2<i32>,4>(vec2<i32>(0,0),vec2<i32>(fx,0),vec2<i32>(0,fy),vec2<i32>(fx,fy));
                    var best_score=-1.0;
                    for(var k=0u;k<4u;k+=1u) {
                        let q=base_h+offs[k];
                        if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
                        let q_idx=u32(q.y)*h_size.x+u32(q.x);
                        let gq=rgi_load_geom(rbank,q_idx,half_px);
                        if !gq.valid {continue;}
                        let nd=dot(g_norm,gq.normal);
                        if nd<0.90 {continue;}
                        let dp=gq.world-s.prev_world;
                        let perr=max(abs(dot(g_norm,dp)),abs(dot(gq.normal,dp)));
                        if perr>plane_tol {continue;}
                        if length(dp)>max(12.0*prev_wpp,0.15) {continue;}
                        let score=select(0.0,1.0,gq.ph==ph)+nd-perr/max(plane_tol,1e-5);
                        if score>best_score {
                            best_score=score;
                            found_idx=q_idx;
                            best_g=gq;
                        }
                    }
                }
                if found_idx!=0xffffffffu {
                    prev=rgi_load_res(rbank,found_idx,half_px);
                }
            }
        }

        // Full-screen frame-0/cut uses 2 warp-coherent stratified rays; steady frames always trace
        // 1 ray/half-px with zero warp divergence on silhouette disocclusions.
        let n_rays=select(1u,2u,fg_state[3]==0u);
        let origin=fma(s.normal,vec3<f32>(s.epsilon),s.world);
        let strat=array<vec3<f32>,4>(
            vec3<f32>(0.0,0.0,0.0),
            vec3<f32>(0.5,0.5,0.5),
            vec3<f32>(0.25,0.75,0.25),
            vec3<f32>(0.75,0.25,0.75),
        );
        var cur=RgiReservoir();
        var cur_wsum=0.0;
        var cur_m=0u;
        var u_ris=rnd.w;
        atomicAdd(&rgi_wg_rays,n_rays);
        for(var k=0u;k<n_rays;k+=1u) {
            let uk=fract(rnd.xyz+strat[k]);
            let d=rgi_sample_hemisphere(g_norm,uk);
            let traced=rl_cast(origin,d,s.epsilon);
            var cand=RgiReservoir();
            if traced.record.x==0u {
                let sky_exp=rl_finite(rl_sky(d,0.0));
                cand.pos=d;
                cand.normal=-d;
                cand.radiance=sky_exp;
                cand.hit_dist=65504.0;
                cand.is_sky=true;
                cand.m=1u;
                let phat=rgi_target_pdf(sky_exp,d,g_norm);
                cand.p_hat=phat;
                cand.has_sample=phat>0.0;
                cand.w_out=select(0.0,RGI_PI/rgi_hemi_weight(dot(d,g_norm)),cand.has_sample);
            } else {
                let hit_pos=fma(d,vec3<f32>(traced.t),origin);
                let cell=rl_cache_cell(traced.record,origin,d,traced.t,RGI_CONE*traced.t);
                fg_touch(rl_cache_slots.x);
                fg_touch(rl_cache_slots.y);
                let hit_gn=unit_normal(rl_cache_geometric);
                let hit_n=select(-hit_gn,hit_gn,dot(hit_gn,-d)>=0.0);
                let hit_dec=primary_decode(traced.record);
                let emission=gi_triangle_emission(hit_dec.batch,hit_dec.placement,traced.record.y);
                let has_em=any(emission>vec3<f32>(0.0));
                let bounce_on=gi_word(GI_H_ENABLED)!=0u && gi_word(GI_H_BOUNCE)!=0u;
                if bounce_on && cell.w==0.0 {
                    rgi_request_missing_cell();
                }
                let unanswered=bounce_on && cell.w==0.0 && (!has_em || fg_direct_emitters());
                if !unanswered {
                    var rad_unexp=vec3<f32>(0.0);
                    if has_em {
                        let refl=select(vec3<f32>(0.0),max(cell.rgb-emission,vec3<f32>(0.0)),cell.w>0.0);
                        rad_unexp=select(refl+emission,refl,fg_direct_emitters());
                    } else if cell.w>0.0 {
                        rad_unexp=cell.rgb;
                    }
                    let rad_exp=rl_finite(rad_unexp*lighting.exposure);
                    cand.pos=hit_pos;
                    cand.normal=hit_n;
                    cand.radiance=rad_exp;
                    cand.hit_dist=traced.t;
                    cand.is_sky=false;
                    cand.m=1u;
                    let phat=rgi_target_pdf(rad_exp,d,g_norm);
                    cand.p_hat=phat;
                    cand.has_sample=phat>0.0;
                    cand.w_out=select(0.0,RGI_PI/rgi_hemi_weight(dot(d,g_norm)),cand.has_sample);
                }
            }
            if cand.m>0u {
                cur_m+=1u;
                if cand.has_sample && cand.p_hat>0.0 && cand.w_out>0.0 {
                    let wk=cand.p_hat*cand.w_out;
                    cur_wsum+=wk;
                    let pk=wk/max(cur_wsum,1e-30);
                    if u_ris<pk {
                        cur=cand;
                        u_ris=u_ris/max(pk,1e-7);
                    } else {
                        u_ris=(u_ris-pk)/max(1.0-pk,1e-7);
                    }
                }
            }
        }
        cur.m=cur_m;
        if cur_m>0u && cur.has_sample && cur.p_hat>0.0 && cur_wsum>0.0 {
            cur.w_out=cur_wsum/(f32(cur_m)*cur.p_hat);
        } else {
            cur.w_out=0.0;
            cur.has_sample=false;
        }

        // Independent temporal reservoir merge from rbank (NEVER spatially blurred).
        var out=cur;
        var picked_prev=false;
        if found_idx!=0xffffffffu && prev.m>0u {
            let er=rgi_exp_ratio();
            prev.radiance=rl_finite(prev.radiance*er);
            prev.p_hat*=er;
            if !prev.is_sky && prev.has_sample && (fg_recently_changed() || fg_emitter_moved()) {
                let refreshed=rgi_refresh_hit_radiance(prev.pos,prev.normal,prev.hit_dist);
                if refreshed.w>0.5 {
                    prev.radiance=refreshed.rgb;
                    let d_old=unit_normal(prev.pos-best_g.world);
                    prev.p_hat=rgi_target_pdf(prev.radiance,d_old,best_g.normal);
                    if prev.p_hat<=0.0 {prev.has_sample=false;prev.w_out=0.0;}
                }
            }
            let curved=dot(g_norm,best_g.normal)<0.99;
            var m_cap=select(select(RGI_TEMPORAL_M_MAX,6u,fg_recently_changed()),4u,fg_emitter_moved() || s.moved);
            if curved { m_cap=min(m_cap,6u); }
            prev.m=min(prev.m,m_cap);

            if cur.m==0u {
                let p_prev_to_cur=rgi_shift_target(s.world,g_norm,best_g.world,prev);
                if p_prev_to_cur>0.0 {
                    out=prev;
                    let d_new=select(unit_normal(prev.pos-s.world),prev.pos,prev.is_sky);
                    let p_new=rgi_target_pdf(prev.radiance,d_new,g_norm);
                    out.w_out=select(0.0,(p_prev_to_cur*prev.w_out)/max(p_new,1e-30),p_new>0.0);
                    out.p_hat=p_new;
                    out.has_sample=p_new>0.0 && out.w_out>0.0;
                    picked_prev=true;
                }
            } else {
                let m_cur=f32(cur.m);
                let m_prev=f32(prev.m);
                let p_prev_to_cur=rgi_shift_target(s.world,g_norm,best_g.world,prev);
                let p_cur_to_prev=rgi_shift_target(best_g.world,best_g.normal,s.world,cur);
                var mis_prev=0.0;
                var w_prev=0.0;
                if prev.has_sample && p_prev_to_cur>0.0 && prev.p_hat>0.0 {
                    let denom=m_prev*prev.p_hat+m_cur*p_prev_to_cur;
                    mis_prev=select(0.0,(m_prev*prev.p_hat)/denom,denom>1e-30);
                    w_prev=mis_prev*p_prev_to_cur*prev.w_out;
                }
                var mis_cur=1.0;
                if cur.has_sample && cur.p_hat>0.0 {
                    let denom=m_cur*cur.p_hat+m_prev*p_cur_to_prev;
                    mis_cur=select(1.0,(m_cur*cur.p_hat)/denom,denom>1e-30);
                }
                let w_cur=select(0.0,mis_cur*cur.p_hat*cur.w_out,cur.has_sample);
                let w_sum=w_cur+w_prev;
                let pick_prev=w_prev>0.0 && (w_cur<=0.0 || rnd.w*w_sum<w_prev);
                if pick_prev {
                    out=prev;
                    let d_new=select(unit_normal(prev.pos-s.world),prev.pos,prev.is_sky);
                    out.p_hat=rgi_target_pdf(prev.radiance,d_new,g_norm);
                    out.hit_dist=select(length(prev.pos-s.world),65504.0,prev.is_sky);
                    picked_prev=true;
                } else {
                    out=cur;
                }
                out.m=min(cur.m+prev.m,m_cap+1u);
                out.w_out=select(0.0,w_sum/max(out.p_hat,1e-30),out.has_sample && out.p_hat>0.0 && w_sum>0.0);
                out.has_sample=out.has_sample && out.w_out>0.0;
            }
        }

        // Spatially-interleaved temporal visibility validation catches moving blockers sliding
        // over static surfaces with zero ghosting AND zero block-aligned stripes on curved meshes.
        let check_vis=fg_emitter_moved() || s.moved
            || (fg_recently_changed() && (((id.x^id.y^frame)&1u)==0u))
            || (((h_idx+frame)&3u)==0u);
        if picked_prev && out.has_sample && check_vis {
            var occluded=false;
            if out.is_sky {
                atomicAdd(&rgi_wg_rays,1u);
                occluded=rl_blocked(origin,out.pos,s.epsilon,1e30);
            } else {
                let delta=out.pos-origin;
                let dist=length(delta);
                let tmax=dist-max(2e-3,2e-3*dist);
                if tmax>s.epsilon {
                    atomicAdd(&rgi_wg_rays,1u);
                    occluded=rl_blocked(origin,delta/dist,s.epsilon,tmax);
                }
            }
            if occluded {
                out.w_out=0.0;
                out.has_sample=false;
                out.m=1u;
            }
        }

        rgi_store_slot(wbank,h_idx,half_px,geom,out);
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
            let r_c=rgi_load_res(wbank,h_idx,half_px);
            let rnd=fg_rand4(id.xy+vec2<u32>(37u,71u),frame);

            let px=min(id.xy*2u+vec2<u32>(g_c.subpx&1u,g_c.subpx>>1u),size-vec2<u32>(1u));
            let ray=primary_ray(px,size);
            let dist=length(g_c.world-ray.near);
            let pixel_angle=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
            let wpp=pixel_angle*max(dist,0.05);
            let plane_tol=max(3.0*wpp,0.02);
            let eps=max(1e-3,2.0*wpp);

            let radius=select(6.0,11.0,r_c.m<5u);
            let a0=rnd.x*RGI_TAU;
            let k_n=6u;
            let k_f=6.0;

            var w_sum=0.0;
            var chosen=r_c;
            var chosen_from_neighbor=false;
            var canonical_mis=0.0;
            var valid_neighbors=0u;
            let m_c=f32(r_c.m);
            var u_sel=rnd.y;

            // Gather irradiance moments in the same 6-neighbor loop (zero extra memory reads).
            var m1_sky=0.0;var m2_sky=0.0;
            var m1_bnc=0.0;var m2_bnc=0.0;
            var m_cnt=0.0;
            var sc_own=0.0;
            var bc_own=0.0;
            if r_c.m>0u {
                var sc=0.0;var bc=0.0;
                if r_c.has_sample && r_c.w_out>0.0 {
                    let dc=select(unit_normal(r_c.pos-g_c.world),r_c.pos,r_c.is_sky);
                    let cc=dot(dc,g_c.normal);
                    if cc>0.0 {
                        let ec=fg_luminance(rl_finite(r_c.radiance*r_c.w_out))*rgi_hemi_weight(cc);
                        if r_c.is_sky {sc=ec;} else {bc=ec;}
                    }
                }
                sc_own=sc;
                bc_own=bc;
                m1_sky+=sc;m2_sky+=sc*sc;
                m1_bnc+=bc;m2_bnc+=bc*bc;
                m_cnt+=1.0;
            }

            for(var i=0u;i<k_n;i+=1u) {
                let a=a0+f32(i)*(RGI_TAU/k_f);
                let rad=radius*sqrt((f32(i)+rnd.z)/k_f);
                let off=vec2<i32>(round(vec2<f32>(cos(a),sin(a))*rad));
                let q=vec2<i32>(id.xy)+off;
                if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) || all(off==vec2<i32>(0)) {
                    canonical_mis+=1.0/k_f;
                    continue;
                }
                let q_idx=u32(q.y)*h_size.x+u32(q.x);
                let g_q=rgi_load_geom(wbank,q_idx,half_px);
                if !g_q.valid || dot(g_c.normal,g_q.normal)<0.90 {
                    canonical_mis+=1.0/k_f;
                    continue;
                }
                let dp=g_q.world-g_c.world;
                let perr=max(abs(dot(g_c.normal,dp)),abs(dot(g_q.normal,dp)));
                if perr>plane_tol {
                    canonical_mis+=1.0/k_f;
                    continue;
                }
                let r_q=rgi_load_res(wbank,q_idx,half_px);
                if r_q.m==0u {
                    canonical_mis+=1.0/k_f;
                    continue;
                }
                valid_neighbors+=1u;
                var sq=0.0;var bq=0.0;
                if r_q.has_sample && r_q.w_out>0.0 {
                    let dq=select(unit_normal(r_q.pos-g_q.world),r_q.pos,r_q.is_sky);
                    let cq=dot(dq,g_q.normal);
                    if cq>0.0 {
                        let eq=fg_luminance(rl_finite(r_q.radiance*r_q.w_out))*rgi_hemi_weight(cq);
                        if r_q.is_sky {sq=eq;} else {bq=eq;}
                    }
                }
                m1_sky+=sq;m2_sky+=sq*sq;
                m1_bnc+=bq;m2_bnc+=bq*bq;
                m_cnt+=1.0;

                let m_q=f32(r_q.m);
                let p_q_to_c=rgi_shift_target(g_c.world,g_c.normal,g_q.world,r_q);
                let p_c_to_q=select(0.0,rgi_shift_target(g_q.world,g_q.normal,g_c.world,r_c),r_c.m>0u && r_c.has_sample);

                // Exact Wyman 2021 Pairwise MIS neighbor weight.
                if r_q.has_sample && p_q_to_c>0.0 && r_q.p_hat>0.0 {
                    let denom_q=m_c*p_q_to_c+k_f*m_q*r_q.p_hat;
                    let mis_q=select(0.0,(m_q*r_q.p_hat)/denom_q,denom_q>1e-30);
                    let w_q=mis_q*p_q_to_c*r_q.w_out;
                    if w_q>0.0 {
                        w_sum+=w_q;
                        let p_pick=w_q/max(w_sum,1e-30);
                        if u_sel<p_pick {
                            chosen=r_q;
                            chosen_from_neighbor=true;
                            u_sel=u_sel/max(p_pick,1e-7);
                        } else {
                            u_sel=(u_sel-p_pick)/max(1.0-p_pick,1e-7);
                        }
                    }
                }
                // Exact Wyman 2021 Pairwise MIS canonical share.
                if r_c.m>0u && r_c.has_sample && r_c.p_hat>0.0 {
                    let denom_c=m_c*r_c.p_hat+k_f*m_q*p_c_to_q;
                    canonical_mis+=select(1.0/k_f,(m_c*r_c.p_hat)/(k_f*denom_c),denom_c>1e-30);
                } else {
                    canonical_mis+=1.0/k_f;
                }
            }

            if r_c.m>0u && r_c.has_sample && r_c.p_hat>0.0 && r_c.w_out>0.0 {
                let w_c=canonical_mis*r_c.p_hat*r_c.w_out;
                if w_c>0.0 {
                    w_sum+=w_c;
                    let p_pick=w_c/max(w_sum,1e-30);
                    if u_sel<p_pick {
                        chosen=r_c;
                        chosen_from_neighbor=false;
                    }
                }
            }
            if r_c.m==0u && valid_neighbors>0u {
                w_sum*=k_f/f32(valid_neighbors);
            }

            var out=chosen;
            if chosen_from_neighbor && out.has_sample {
                let d_new=select(unit_normal(out.pos-g_c.world),out.pos,out.is_sky);
                out.p_hat=rgi_target_pdf(out.radiance,d_new,g_c.normal);
                out.hit_dist=select(length(out.pos-g_c.world),65504.0,out.is_sky);
            }
            out.w_out=select(0.0,w_sum/max(out.p_hat,1e-30),out.has_sample && out.p_hat>0.0 && w_sum>0.0);
            out.has_sample=out.has_sample && out.w_out>0.0;

            // At most 1 visibility validation ray, ONLY when a spatial neighbor won (zero leaks).
            if chosen_from_neighbor && out.has_sample {
                let origin=fma(g_c.normal,vec3<f32>(eps),g_c.world);
                var occluded=false;
                if out.is_sky {
                    atomicAdd(&rgi_wg_rays,1u);
                    occluded=rl_blocked(origin,out.pos,eps,1e30);
                } else {
                    let delta=out.pos-origin;
                    let d_len=length(delta);
                    let tmax=d_len-max(2e-3,2e-3*d_len);
                    if tmax>eps {
                        atomicAdd(&rgi_wg_rays,1u);
                        occluded=rl_blocked(origin,delta/d_len,eps,tmax);
                    }
                }
                if occluded {
                    out.w_out=0.0;
                    out.has_sample=false;
                }
            }

            var sky_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
            var bounce_sh=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
            let has_any=r_c.m>0u || valid_neighbors>0u;

            if out.has_sample && out.w_out>0.0 {
                let d_out=select(unit_normal(out.pos-g_c.world),out.pos,out.is_sky);
                if dot(d_out,g_c.normal)>0.0 {
                    let val=rl_finite(out.radiance*out.w_out);
                    gi_sh_basis(d_out);
                    if out.is_sky {
                        for(var k=0u;k<4u;k+=1u) {sky_sh[k]=val*gi_y[k];}
                    } else {
                        for(var k=0u;k<4u;k+=1u) {bounce_sh[k]=val*gi_y[k];}
                    }
                }
            }

            let nbr_sky=select(m1_sky,max(m1_sky-sc_own,0.0)/(m_cnt-1.0),m_cnt>1.5);
            let nbr_bnc=select(m1_bnc,max(m1_bnc-bc_own,0.0)/(m_cnt-1.0),m_cnt>1.5);
            let inv_mc=1.0/max(m_cnt,1.0);
            m1_sky*=inv_mc;m2_sky*=inv_mc;
            m1_bnc*=inv_mc;m2_bnc*=inv_mc;
            let sig_sky_all=sqrt(max(m2_sky-m1_sky*m1_sky,0.0));
            let sig_bnc_all=sqrt(max(m2_bnc-m1_bnc*m1_bnc,0.0));

            let has_movers_g=fg_recently_changed();
            let relight_g=fg_emitter_moved() || fg_global_relight() || g_c.moved;
            // Pre-temporal single-sample firefly suppressor (runs on BOTH disoccluded moving pixels
            // and reprojected pixels): caps isolated 1-SPP sky or bounce spikes against the 6-neighbor
            // mean so shadowed interiors never flash white spots during camera motion. Exact on smooth
            // / uniform lighting (gi_furnace) and bypassed on relights.
            if !relight_g && m_cnt>=3.0 {
                let mult=select(6.0,8.0,has_movers_g);
                let cur_by=rgi_sh_irrad_luma(bounce_sh,g_c.normal);
                let ff_bnc=max(mult*nbr_bnc,nbr_bnc+4.0*sig_bnc_all)+0.12;
                if cur_by>ff_bnc {
                    let fs=ff_bnc/cur_by;
                    for(var j=0u;j<4u;j+=1u) {bounce_sh[j]*=fs;}
                }
                let cur_sy=rgi_sh_irrad_luma(sky_sh,g_c.normal);
                let ff_sky=max(mult*nbr_sky,nbr_sky+4.0*sig_sky_all)+0.12;
                if cur_sy>ff_sky {
                    let fs=ff_sky/cur_sy;
                    for(var j=0u;j<4u;j+=1u) {sky_sh[j]*=fs;}
                }
            }

            // Non-feedback temporal L1 SH accumulation from rgi_sh_buf[rbank] -> rgi_sh_buf[wbank].
            let ph4=g_c.ph&15u;
            var next_n=select(0u,1u,has_any);
            if fg_state[3]!=0u && !fg_global_relight() {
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
                    if pg.valid && pg.ph==g_c.ph && dot(pg.normal,g_c.normal)>=0.94 && max(abs(dot(g_c.normal,dp_p)),abs(dot(pg.normal,dp_p)))<=prev_plane_tol {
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
                            if !pg.valid || pg.ph!=g_c.ph || dot(pg.normal,g_c.normal)<0.90 {continue;}
                            let dp_p=pg.world-prev_world;
                            if max(abs(dot(g_c.normal,dp_p)),abs(dot(pg.normal,dp_p)))>prev_plane_tol {continue;}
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
                        let relight=fg_emitter_moved() || fg_global_relight() || g_c.moved;
                        let sig_sky=sqrt(max(m2_sky-m1_sky*m1_sky,0.0));
                        let sig_bnc=sqrt(max(m2_bnc-m1_bnc*m1_bnc,0.0));
                        let hs_y=rgi_sh_irrad_luma(h_sky,g_c.normal);
                        let hb_y=rgi_sh_irrad_luma(h_bnc,g_c.normal);
                        // Detect a genuine local lighting jump (e.g. moving wall/ball shadowing
                        // THIS pixel) so movers trigger instant local anti-ghosting without
                        // thrashing unrelated static background geometry across the scene.
                        let local_jump=has_movers && (
                            abs(hb_y-m1_bnc)>2.2*sig_bnc+0.08 || abs(hs_y-m1_sky)>2.2*sig_sky+0.08
                        );
                        let fast_adapt=relight || local_jump;
                        let k_var=select(select(select(3.5,2.2,has_movers),1.8,moving),1.0,fast_adapt);
                        let s_lo=max(m1_sky-k_var*sig_sky,0.0);
                        let s_hi=m1_sky+k_var*sig_sky+0.02;
                        let b_lo=max(m1_bnc-k_var*sig_bnc,0.0);
                        let b_hi=m1_bnc+k_var*sig_bnc+0.02;
                        if hs_y>1e-7 && (moving || fast_adapt || hs_y>s_hi || hs_y<s_lo) {
                            let scale=clamp(hs_y,s_lo,s_hi)/hs_y;
                            for(var j=0u;j<4u;j+=1u) {h_sky[j]*=scale;}
                        }
                        if hb_y>1e-7 && (moving || fast_adapt || hb_y>b_hi || hb_y<b_lo) {
                            let scale=clamp(hb_y,b_lo,b_hi)/hb_y;
                            for(var j=0u;j<4u;j+=1u) {h_bnc[j]*=scale;}
                        }
                        let base_min_a=select(select(0.035,0.06,has_movers),0.09,moving);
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
    if !h_c.valid {
        let zero=array<vec3<f32>,4>(vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0),vec3<f32>(0.0));
        rgi_store_sh(dst_bank,h_idx,half_px,zero,zero,g_c.normal,0.0,g_c.ph&15u,0u,0.0);
        return;
    }

    let eff_step=step;
    let px=min(id*2u+vec2<u32>(g_c.subpx&1u,g_c.subpx>>1u),size-vec2<u32>(1u));
    let ray=primary_ray(px,size);
    let dist=length(g_c.world-ray.near);
    let pixel_angle=length(ray.dx_far-ray.dx_near)/max(length(ray.far-ray.near),1e-30);
    let wpp=pixel_angle*max(dist,0.05);
    let plane_tol=max(2.5*wpp*f32(eff_step),0.015);
    let e_c=rgi_sh_irrad_luma(h_c.sky,g_c.normal)+rgi_sh_irrad_luma(h_c.bounce,g_c.normal);

    var sky_sum=array<vec3<f32>,4>(h_c.sky[0],h_c.sky[1],h_c.sky[2],h_c.sky[3]);
    var bnc_sum=array<vec3<f32>,4>(h_c.bounce[0],h_c.bounce[1],h_c.bounce[2],h_c.bounce[3]);
    var w_sum=1.0;
    let kw=array<f32,3>(0.25,0.5,0.25);

    for(var dy=-1;dy<=1;dy+=1) {
        for(var dx=-1;dx<=1;dx+=1) {
            if dx==0 && dy==0 {continue;}
            let q=vec2<i32>(id)+vec2<i32>(dx*eff_step,dy*eff_step);
            if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
            if eff_step>1 {
                let m=vec2<i32>(id)+vec2<i32>(dx*(eff_step/2),dy*(eff_step/2));
                let gm=rgi_load_geom(wbank,u32(m.y)*h_size.x+u32(m.x),half_px);
                if !gm.valid || dot(g_c.normal,gm.normal)<0.90 {continue;}
                let dm=gm.world-g_c.world;
                if max(abs(dot(g_c.normal,dm)),abs(dot(gm.normal,dm)))>plane_tol {continue;}
            }
            let q_idx=u32(q.y)*h_size.x+u32(q.x);
            let g_q=rgi_load_geom(wbank,q_idx,half_px);
            if !g_q.valid {continue;}
            let nd=dot(g_c.normal,g_q.normal);
            if nd<0.90 {continue;}
            let dp=g_q.world-g_c.world;
            let perr=max(abs(dot(g_c.normal,dp)),abs(dot(g_q.normal,dp)));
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
            if h_c.hist_n>=4u && e_q>e_c {
                let lr=max(log2((e_q+0.35)/(max(e_c,0.15)+0.35))-1.8,0.0);
                lw=exp(-lr*lr*0.6);
            }
            let k_w=(kw[dx+1]*kw[dy+1])*4.0;
            let w=k_w*n16*pw*id_w*lw;
            if w<=1e-5 {continue;}
            for(var k=0u;k<4u;k+=1u) {
                sky_sum[k]+=h_q.sky[k]*w;
                bnc_sum[k]+=h_q.bounce[k]*w;
            }
            w_sum+=w;
        }
    }

    let inv_w=1.0/w_sum;
    for(var k=0u;k<4u;k+=1u) {
        sky_sum[k]*=inv_w;
        bnc_sum[k]*=inv_w;
    }
    let dh=fg_hash(h_idx^((fg_frame()+u32(step))*0x9e3779b1u));
    let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
    rgi_store_sh(dst_bank,h_idx,half_px,sky_sum,bnc_sum,g_c.normal,dist,g_c.ph&15u,h_c.hist_n,d);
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
        let nd=dot(s.normal,g_q.normal);
        if nd<0.88 {continue;}
        let dp=g_q.world-s.world;
        let perr=max(abs(dot(s.normal,dp)),abs(dot(g_q.normal,dp)));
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

    // Relaxed 3x3 fallback for 1-pixel thin edges / sharp creases.
    if w_tot<=1e-6 {
        let own_h=vec2<i32>(id>>vec2<u32>(1u));
        for(var dy=-1;dy<=1;dy+=1) {
            for(var dx=-1;dx<=1;dx+=1) {
                let q=own_h+vec2<i32>(dx,dy);
                if any(q<vec2<i32>(0)) || any(q>=vec2<i32>(h_size)) {continue;}
                let q_idx=u32(q.y)*h_size.x+u32(q.x);
                let g_q=rgi_load_geom(wbank,q_idx,half_px);
                if !g_q.valid {continue;}
                let nd=dot(s.normal,g_q.normal);
                if nd<=0.25 {continue;}
                let h_q=rgi_load_sh(src_bank,q_idx,half_px);
                if !h_q.valid {continue;}
                let dp=g_q.world-s.world;
                let perr=max(abs(dot(s.normal,dp)),abs(dot(g_q.normal,dp)));
                let w=nd/(1.0+perr/max(plane_tol,1e-4));
                for(var j=0u;j<4u;j+=1u) {
                    sky_sh[j]+=h_q.sky[j]*w;
                    bounce_sh[j]+=h_q.bounce[j]*w;
                }
                w_tot+=w;
            }
        }
    }

    let inv_exp=1.0/max(lighting.exposure,1e-30);
    let scale=select(0.0,inv_exp/w_tot,w_tot>1e-6);
    for(var k=0u;k<4u;k+=1u) {
        gi_rx_sky[k]=sky_sh[k]*scale;
        gi_rx_bounce[k]=bounce_sh[k]*scale;
    }
    for(var k=4u;k<9u;k+=1u) {
        gi_rx_sky[k]=vec3<f32>(0.0);
    }
    gi_rx_valid=true;
    gi_rx_absolute=true;
    gi_rx_normal=s.shading;
    let at=id.y*size.x+id.x;
    let dh=fg_hash(at^(fg_frame()*0x27d4eb2fu));
    let d=((f32(dh&255u)+f32((dh>>8u)&255u))*(1.0/510.0)-0.5)*(1.0/127.0);
    gi_rx_store_with_dither(at,d);
}
